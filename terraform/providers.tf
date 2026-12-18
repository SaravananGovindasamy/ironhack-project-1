# DONE FOR YOU: the providers, your handle and the tags. Do not remove the tags: verify-teardown.sh finds your resources by them.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws      = { source = "hashicorp/aws", version = "~> 6.0" }
    tls      = { source = "hashicorp/tls", version = "~> 4.0" }
    local    = { source = "hashicorp/local", version = "~> 2.5" }
    external = { source = "hashicorp/external", version = "~> 2.3" }
  }

  # Optional (stretch goal): remote state in S3, with use_lockfile and versioning on the bucket.
  # The bucket is named votingapp-tfstate-<handle>-<account id> (create it once by hand: Terraform cannot use a
  # bucket that does not exist yet) and the backend goes here.
}

# Your handle (your IAM user name, shortened). The whole class shares one AWS account.
data "external" "me" {
  program = ["bash", "${path.module}/../.lab/handle.sh", "--json"]
}

locals {
  student = data.external.me.result.student
  project_name = "votingapp"
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = local.project_name, student = local.student } # verify-teardown.sh finds YOUR resources by these two tags
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}
