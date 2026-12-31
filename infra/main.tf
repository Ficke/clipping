locals {
  tags = {
    Project   = var.name
    ManagedBy = "terraform"
  }

  # gtag.js loads only from www.googletagmanager.com; GA4 beacons
  # go to regional hosts, which is why connect-src and img-src keep wildcards.
  content_security_policy = join("; ", [
    "default-src 'none'",
    "script-src 'self' https://www.googletagmanager.com",
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' https://*.google-analytics.com https://*.googletagmanager.com",
    "font-src 'self'",
    "connect-src 'self' https://*.google-analytics.com https://*.analytics.google.com https://*.googletagmanager.com",
    "frame-ancestors 'none'",
    "base-uri 'none'",
    # The storefront posts to Stripe Checkout; 'none' would block the buy form.
    "form-action 'self' https://checkout.stripe.com",
  ])

  # AWS-managed SecurityHeadersPolicy: the baseline for origin errors.
  managed_security_headers_policy_id = "67f7725c-6f97-4210-82d7-5512b31e9d03"

  permissions_policy = "camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()"

  # Defines securityHeaders(uri) for every edge function. The Free CloudFront
  # plan does not allow custom response headers policies, so functions set these.
  # Two paths differ: the purchase page hides its Checkout Session ID from
  # referrers, and media refuses cross-site embedding.
  security_headers_js = <<-EOT
    function securityHeaders(uri) {
      var headers = {
        'strict-transport-security': { value: 'max-age=31536000; includeSubDomains; preload' },
        'x-content-type-options': { value: 'nosniff' },
        'x-frame-options': { value: 'DENY' },
        'referrer-policy': { value: 'strict-origin-when-cross-origin' },
        'content-security-policy': { value: ${jsonencode(local.content_security_policy)} },
        'permissions-policy': { value: ${jsonencode(local.permissions_policy)} },
        // Checkout is a top-level navigation, not a popup, so isolating the
        // browsing context costs the purchase flow nothing.
        'cross-origin-opener-policy': { value: 'same-origin' }
      };
      if (uri.startsWith('/purchase/')) headers['referrer-policy'] = { value: 'no-referrer' };
      if (uri.startsWith('/media/')) headers['cross-origin-resource-policy'] = { value: 'same-site' };
      return headers;
    }
  EOT

  # Origin implementation details that no browser needs. CloudFront hides
  # x-amzn-requestid and x-amzn-errortype from functions, so those two still
  # reach the browser.
  removed_response_headers = [
    "x-amz-apigw-id",
    "x-amz-server-side-encryption",
    "x-amz-version-id",
    "x-amzn-remapped-connection",
    "x-amzn-remapped-content-length",
    "x-amzn-remapped-date",
    "x-amzn-trace-id",
  ]
}

# ---------- S3 (private; CloudFront-only access) ----------

resource "aws_s3_bucket" "site" {
  bucket = var.bucket_name
  tags   = local.tags
}

resource "aws_s3_bucket_public_access_block" "site" {
  bucket                  = aws_s3_bucket.site.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "site_bucket" {
  statement {
    sid       = "CloudFrontRead"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }

  # ListBucket lets S3 answer 404 (not 403) for missing keys, so CloudFront's
  # 404 -> /404.html mapping stays truthful.
  statement {
    sid       = "CloudFrontList"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.site.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }

  # The commerce catalog is read by the Buyer Lambda with IAM. The rewrite
  # function also 404s its path, but string matching can be sidestepped by URL
  # encoding; this deny holds whatever path reaches S3.
  statement {
    sid       = "DenyCloudFrontPrivateCatalog"
    effect    = "Deny"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/downloads-catalog.json"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.site.arn, "${aws_s3_bucket.site.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "site" {
  bucket = aws_s3_bucket.site.id
  policy = data.aws_iam_policy_document.site_bucket.json
}

# ---------- CloudFront ----------

resource "aws_cloudfront_origin_access_control" "site" {
  name                              = var.name
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# Rewrites pretty URLs to the S3 object Astro actually emits
# (/about/ -> /about/index.html) and 301s every other served host
# (www., any redirect_domains, the cloudfront.net name) to the canonical apex.
resource "aws_cloudfront_function" "rewrite" {
  name    = "${var.name}-rewrite"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-EOT
    ${indent(4, local.security_headers_js)}
    function handler(event) {
      var request = event.request;
      var host = request.headers.host ? request.headers.host.value : '';

      // Commerce reads this object directly from private S3 with IAM. It must
      // never be served through the public site distribution.
      if (request.uri === '/downloads-catalog.json') {
        return {
          statusCode: 404,
          statusDescription: 'Not Found',
          headers: Object.assign(securityHeaders(request.uri), { 'cache-control': { value: 'no-store' } })
        };
      }

      // Preserve album URLs from the old Squarespace site.
      var legacy = {
        '/photography/salt-point-state-park': '/photography/salt-point/',
        '/photography/grand-canyon-of-the-tuolumne': '/photography/tuolumne/',
        '/photography/yosemite-april-25': '/photography/yosemite/',
        '/photography/desolation-wilderness-july-4th-24': '/photography/desolation-wilderness/',
        '/photography/great-highway-amp-dolores-june-24': '/photography/great-highway-dolores/',
        '/photography/yj638n83sg6fcdguko5uqv6ih70ngf': '/photography/crissy-field/'
      };
      var path = request.uri.endsWith('/') ? request.uri.slice(0, -1) : request.uri;
      if (legacy[path]) {
        return {
          statusCode: 301,
          statusDescription: 'Moved Permanently',
          headers: Object.assign(securityHeaders(request.uri), { location: { value: legacy[path] } })
        };
      }

      var canonical = '${var.domain_name}';
      if (host && host !== canonical) {
        return {
          statusCode: 301,
          statusDescription: 'Moved Permanently',
          headers: Object.assign(securityHeaders(request.uri), {
            location: { value: 'https://' + canonical + request.uri }
          })
        };
      }

      if (request.uri.endsWith('/')) {
        request.uri += 'index.html';
      } else if (!request.uri.includes('.')) {
        request.uri += '/index.html';
      }
      return request;
    }
  EOT
}

# CloudFront skips viewer-response functions when the origin answers 400 or
# higher, and responses generated by a viewer-request function set their own
# headers. Origin errors therefore carry only the managed policy below.
resource "aws_cloudfront_function" "security_headers" {
  name    = "${var.name}-security-headers"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-EOT
    ${indent(4, local.security_headers_js)}
    var REMOVED = ${jsonencode(local.removed_response_headers)};

    function handler(event) {
      var response = event.response;
      REMOVED.forEach(function (name) { delete response.headers[name]; });
      Object.assign(response.headers, securityHeaders(event.request.uri));
      return response;
    }
  EOT
}

# Answers every method and path the commerce API does not route at the edge,
# with a clean 404 or 405, so no request reaches API Gateway for a resource or
# method it lacks. API Gateway would otherwise render its MissingAuthentication
# gateway response, which fails binary conversion and surfaces as a 500. HEAD is
# refused on GET routes because API Gateway has no HEAD methods either.
resource "aws_cloudfront_function" "api_guard" {
  name    = "${var.name}-api-guard"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-EOT
    ${indent(4, local.security_headers_js)}
    var ROUTES = {
      '/api/checkout': 'POST',
      '/api/fulfill': 'GET',
      '/api/download': 'GET',
      '/api/stripe-webhook': 'POST'
    };

    function reply(uri, statusCode, statusDescription, message, allow) {
      var headers = Object.assign(securityHeaders(uri), {
        'content-type': { value: 'application/json' },
        'cache-control': { value: 'no-store, private' }
      });
      if (allow) headers.allow = { value: allow };
      return {
        statusCode: statusCode,
        statusDescription: statusDescription,
        headers: headers,
        body: { encoding: 'text', data: JSON.stringify({ error: message }) }
      };
    }

    function handler(event) {
      var request = event.request;
      var uri = request.uri.length > 1 && request.uri.endsWith('/')
        ? request.uri.slice(0, -1)
        : request.uri;
      if (!Object.prototype.hasOwnProperty.call(ROUTES, uri)) {
        return reply(uri, 404, 'Not Found', 'Not found.');
      }
      var allowed = ROUTES[uri];
      if (request.method !== allowed) {
        return reply(uri, 405, 'Method Not Allowed', 'Method not allowed.', allowed);
      }
      return request;
    }
  EOT
}

resource "aws_cloudfront_distribution" "site" {
  enabled             = true
  is_ipv6_enabled     = true
  http_version        = "http2and3"
  comment             = var.name
  default_root_object = "index.html"
  price_class         = "PriceClass_All" # The Free plan rejects any other class.
  aliases             = keys(local.served_hosts)
  web_acl_id          = aws_wafv2_web_acl.site.arn
  tags                = local.tags

  origin {
    origin_id                = "s3"
    domain_name              = aws_s3_bucket.site.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.site.id
  }

  origin {
    origin_id                = "media"
    domain_name              = aws_s3_bucket.media.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.site.id
  }

  origin {
    origin_id   = "commerce"
    domain_name = "${aws_api_gateway_rest_api.commerce_rest.id}.execute-api.us-east-1.amazonaws.com"
    origin_path = "/${aws_api_gateway_stage.commerce_rest.stage_name}"

    custom_origin_config {
      origin_protocol_policy = "https-only"
      http_port              = 80
      https_port             = 443
      origin_ssl_protocols   = ["TLSv1.2"]
    }

    # One header, checked by both the gateway authorizer and the handlers.
    # A second derived from the first would have added a rotation coupling
    # without adding isolation: whoever learns this value can compute it.
    custom_header {
      name  = var.commerce_origin_verify_header_name
      value = local.commerce_origin_verify_active
    }
  }

  # Checkout, webhook, fulfillment, and download responses. No caching, and all
  # viewer headers forwarded. The pretty-URL rewrite must not run here (it would
  # turn /api/checkout into /api/checkout/index.html); the API guard answers
  # unrouted methods and paths instead.
  ordered_cache_behavior {
    path_pattern               = "api/*"
    target_origin_id           = "commerce"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad" # AWS-managed CachingDisabled policy.
    origin_request_policy_id   = "b689b0a8-53d0-40ab-baf2-68738e2966ac" # AWS-managed AllViewerExceptHostHeader policy.
    response_headers_policy_id = local.managed_security_headers_policy_id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.api_guard.arn
    }

    function_association {
      event_type   = "viewer-response"
      function_arn = aws_cloudfront_function.security_headers.arn
    }
  }

  ordered_cache_behavior {
    path_pattern               = "purchase/*"
    target_origin_id           = "s3"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = "658327ea-f89d-4fab-a63d-7e88639e58f6" # managed CachingOptimized
    response_headers_policy_id = local.managed_security_headers_policy_id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.rewrite.arn
    }

    function_association {
      event_type   = "viewer-response"
      function_arn = aws_cloudfront_function.security_headers.arn
    }
  }

  ordered_cache_behavior {
    path_pattern               = "media/*"
    target_origin_id           = "media"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = "658327ea-f89d-4fab-a63d-7e88639e58f6" # managed CachingOptimized
    response_headers_policy_id = local.managed_security_headers_policy_id

    function_association {
      event_type   = "viewer-response"
      function_arn = aws_cloudfront_function.security_headers.arn
    }
  }

  default_cache_behavior {
    target_origin_id           = "s3"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = "658327ea-f89d-4fab-a63d-7e88639e58f6" # managed CachingOptimized
    response_headers_policy_id = local.managed_security_headers_policy_id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.rewrite.arn
    }

    function_association {
      event_type   = "viewer-response"
      function_arn = aws_cloudfront_function.security_headers.arn
    }
  }

  custom_error_response {
    error_code            = 404
    response_code         = 404
    response_page_path    = "/404.html"
    error_caching_min_ttl = 60
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = var.enable_custom_domain ? null : true
    acm_certificate_arn            = var.enable_custom_domain ? aws_acm_certificate_validation.site[0].certificate_arn : null
    ssl_support_method             = var.enable_custom_domain ? "sni-only" : null
    minimum_protocol_version       = var.enable_custom_domain ? "TLSv1.2_2021" : "TLSv1"
  }
}
