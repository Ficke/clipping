# CloudFront flat-rate plan: $0 a month for the distribution, its web ACL, and
# the hosted zone, with no overage charges. Destroying this resource cancels the
# plan immediately and returns all three to pay-as-you-go, about $9.50 a month.
#
# Any tier other than FREE costs money. See docs/infrastructure.md#cloudfront-plan.

resource "aws_pricingplanmanager_subscription" "cloudfront" {
  plan_family = "CloudFront"
  plan_tier   = "FREE"

  resource_arns = [
    aws_cloudfront_distribution.site.arn,
    aws_wafv2_web_acl.site.arn,
    aws_route53_zone.site[var.domain_name].arn,
  ]
}
