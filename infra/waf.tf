# Edge rate limiting for the distribution. CloudFront-scoped web ACLs must live
# in us-east-1, which is this stack's only region.
#
# The Free CloudFront plan allows five rules and rejects path, method, header, and
# regular expression matches, so checkout and /api/* cannot have their own per-IP
# limits. API Gateway method throttles and Lambda reserved concurrency cap those
# routes across all addresses instead. It also rejects custom block responses, so
# a blocked request gets CloudFront's plain 403.
# See docs/infrastructure.md#cloudfront-plan.

resource "aws_wafv2_web_acl" "site" {
  name        = "${var.name}-edge"
  description = "Per-IP rate limits and IP reputation for the site distribution"
  scope       = "CLOUDFRONT"
  tags        = local.tags

  default_action {
    allow {}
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

  # Bounds what one address can take from the media egress and the shared API
  # throttles. A gallery visit is tens of requests, so shared NAT addresses fit.
  rule {
    name     = "rate-site"
    priority = 30

    action {
      block {}
    }

    statement {
      rate_based_statement {
        limit                 = 1000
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
