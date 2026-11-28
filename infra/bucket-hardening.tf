# Versioning and S3 server access logging for every bucket, plus explicit
# denies that keep the photo masters unreachable even if another policy or
# CloudFront origin is misconfigured later.

locals {
  # Buckets whose own lifecycle rules live here. The originals and tfstate
  # buckets are versioned in their own files; the access-logs and builds
  # buckets carry their noncurrent-version rules beside their existing rules.
  versioned_buckets = {
    site        = aws_s3_bucket.site.id
    media       = aws_s3_bucket.media.id
    access_logs = aws_s3_bucket.access_logs.id
    builds      = aws_s3_bucket.builds.id
  }

  # The access-logs bucket does not log to itself.
  logged_buckets = {
    site      = aws_s3_bucket.site.id
    media     = aws_s3_bucket.media.id
    originals = aws_s3_bucket.originals.id
    builds    = aws_s3_bucket.builds.id
    tfstate   = aws_s3_bucket.tfstate.id
  }

  # Site deploys and media cleanup replace objects routinely; keep a month of
  # history for recovery without paying for it forever.
  noncurrent_version_days = 30
}

resource "aws_s3_bucket_versioning" "hardened" {
  for_each = local.versioned_buckets

  bucket = each.value
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "site" {
  bucket = aws_s3_bucket.site.id

  rule {
    id     = "expire-noncurrent"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = local.noncurrent_version_days
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.hardened]
}

resource "aws_s3_bucket_lifecycle_configuration" "media" {
  bucket = aws_s3_bucket.media.id

  rule {
    id     = "expire-noncurrent"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = local.noncurrent_version_days
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.hardened]
}

resource "aws_s3_bucket_logging" "hardened" {
  for_each = local.logged_buckets

  bucket        = each.value
  target_bucket = aws_s3_bucket.access_logs.id
  target_prefix = "s3/${each.key}/"

  depends_on = [aws_s3_bucket_policy.access_logs]
}

# Replaces the TLS-only policy bucket-tls.tf would otherwise attach to the
# originals bucket, which can carry only one policy.
data "aws_iam_policy_document" "originals_bucket" {
  source_policy_documents = [data.aws_iam_policy_document.tls_only["originals"].json]

  # No CloudFront distribution may ever read masters, OAC or not. Buyers reach
  # them only through presigned URLs minted by the Buyer Lambda's role.
  statement {
    sid       = "DenyCloudFront"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.originals.arn, "${aws_s3_bucket.originals.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
  }

  # Anonymous and cross-account requests are refused regardless of any grant.
  statement {
    sid       = "DenyOutsideAccount"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.originals.arn, "${aws_s3_bucket.originals.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "aws:PrincipalAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}
