# Edge rate limiting for the distribution. CloudFront-scoped web ACLs must live
# in us-east-1, which is this stack's only region.
#
# Limits are per client IP over WAF's 5-minute window and are set well above
# what a real visitor generates, so shared NAT addresses are not penalized:
#   - a gallery visit is tens of image requests, so 3000 site-wide is generous;
#   - one purchase is a checkout POST, a few fulfill polls, and a download, so
#     300 on /api/* allows dozens of purchases from one address;
#   - 20 Checkout Sessions per address per 5 minutes is far more than a buyer
#     needs, and caps how fast one host can mint Sessions for card testing.
# API Gateway method throttles and Lambda reserved concurrency still cap the
# aggregate across all addresses; these rules stop one address taking it all.
#
# Cost: about $5/month for the ACL, $1/month per rule, $0.60 per million
# requests (https://aws.amazon.com/waf/pricing/).

locals {
  waf_rate_limits = {
    checkout = 20
    api      = 300
    site     = 3000
  }
}

resource "aws_wafv2_web_acl" "site" {
  name        = "${var.name}-edge"
  description = "Per-IP rate limits and IP reputation for the site distribution"
  scope       = "CLOUDFRONT"
  tags        = local.tags

  default_action {
    allow {}
  }

  custom_response_body {
    key          = "rate-limited"
    content_type = "APPLICATION_JSON"
    content      = jsonencode({ error = "Too many requests. Please wait a few minutes and try again." })
  }

  # Known-bad sources (botnets, scanners) from Amazon threat intelligence.
  rule {
    name     = "aws-ip-reputation"
    priority = 0

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesAmazonIpReputationList"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-ip-reputation"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "rate-checkout"
    priority = 10

    action {
      block {
        custom_response {
          response_code            = 429
          custom_response_body_key = "rate-limited"
          response_header {
            name  = "retry-after"
            value = "300"
          }
        }
      }
    }

    statement {
      rate_based_statement {
        limit                 = local.waf_rate_limits.checkout
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"

        scope_down_statement {
          and_statement {
            statement {
              byte_match_statement {
                search_string         = "/api/checkout"
                positional_constraint = "STARTS_WITH"
                field_to_match {
                  uri_path {}
                }
                text_transformation {
                  priority = 0
                  type     = "URL_DECODE"
                }
                text_transformation {
                  priority = 1
                  type     = "LOWERCASE"
                }
              }
            }
            statement {
              byte_match_statement {
                search_string         = "POST"
                positional_constraint = "EXACTLY"
                field_to_match {
                  method {}
                }
                text_transformation {
                  priority = 0
                  type     = "NONE"
                }
              }
            }
          }
        }
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-rate-checkout"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "rate-api"
    priority = 20

    action {
      block {
        custom_response {
          response_code            = 429
          custom_response_body_key = "rate-limited"
          response_header {
            name  = "retry-after"
            value = "300"
          }
        }
      }
    }

    statement {
      rate_based_statement {
        limit                 = local.waf_rate_limits.api
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"

        scope_down_statement {
          byte_match_statement {
            search_string         = "/api/"
            positional_constraint = "STARTS_WITH"
            field_to_match {
              uri_path {}
            }
            text_transformation {
              priority = 0
              type     = "URL_DECODE"
            }
            text_transformation {
              priority = 1
              type     = "LOWERCASE"
            }
          }
        }
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-rate-api"
      sampled_requests_enabled   = true
    }
  }

  # Bounds CloudFront egress one address can generate by scraping media.
  rule {
    name     = "rate-site"
    priority = 30

    action {
      block {
        custom_response {
          response_code            = 429
          custom_response_body_key = "rate-limited"
          response_header {
            name  = "retry-after"
            value = "300"
          }
        }
      }
    }

    statement {
      rate_based_statement {
        limit                 = local.waf_rate_limits.site
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-rate-site"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${var.name}-edge"
    sampled_requests_enabled   = true
  }
}

output "waf_web_acl_arn" {
  value = aws_wafv2_web_acl.site.arn
}
