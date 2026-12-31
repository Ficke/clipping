terraform {
  # 1.10: S3-native state locking (backend.tf). Also covers `removed` blocks.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # 6.69 added aws_pricingplanmanager_subscription.
      version = ">= 6.69"
    }

    # Zips the bundled commerce Lambda.
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.4"
    }

    # Owns the origin-verification secrets, so no operator ever handles them.
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5"
    }
  }
}

# us-east-1: required region for CloudFront-attached ACM certs; the site has no
# regional footprint beyond the bucket, so everything lives here.
provider "aws" {
  region = "us-east-1"
}
