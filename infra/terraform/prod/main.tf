# PROD layer: everything that can be destroyed and rebuilt from zero (BR-02.3).
#   network.tf     VPC, public subnet, internet gateway, S3 gateway endpoint, security group
#   iam.tf         node, backup, export, alert and scheduler roles (all with the permissions boundary)
#   ec2.tf         the one t3a.medium, its user_data (k3s) and the data volume attachment
#   schedule.tf    daily stop and start
#   monitoring.tf  EC2 status-check alarm (the app health alert is a CronJob: k3s/prod/60-health-alert.yaml)
# Data, images, buckets and alerts live in ../persistent and are read from its state.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Backend blocks cannot use variables, so the real name is written here.
  backend "s3" {
    bucket       = "trainee-30256-citycare-s3-iac-state"
    key          = "prod/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

locals {
  prefix     = "trainee-${var.trainee_id}-citycare"
  param_path = "/trainee-${var.trainee_id}/citycare"
  account_id = data.aws_caller_identity.current.account_id
  boundary   = "arn:aws:iam::${local.account_id}:policy/BJIT-ACADEMY-YSD6-DEVOPS-CLOUD-TRAINEES-BOUNDARY"
  persistent = data.terraform_remote_state.persistent.outputs

  # Where the node publishes its k3s kubeconfig (backup bucket, see user_data and k3s/prod/lib/access.sh).
  kubeconfig_key = "k3s/kubeconfig.yaml"

  # The five required tags, for the few places default_tags does not reach (root volume).
  tags = {
    Owner       = "trainee-${var.trainee_id}"
    Project     = "citycare"
    Environment = "prod"
    CostCenter  = "bjit-academy-ysd6-devops-cloud-final-project"
  }
}

provider "aws" {
  region = var.region

  # The five required tags (AWS guideline §3). Name is set per resource.
  default_tags {
    tags = local.tags
  }
}

data "aws_caller_identity" "current" {}

data "terraform_remote_state" "persistent" {
  backend = "s3"
  config = {
    bucket = "${local.prefix}-s3-iac-state"
    key    = "persistent/terraform.tfstate"
    region = var.region
  }
}
