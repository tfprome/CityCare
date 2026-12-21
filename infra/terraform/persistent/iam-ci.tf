# Jenkins' AWS access: a CI user that can do one thing (assume the CI role), and the CI role that can
# do only what the pipeline needs. Both carry the trainee permissions boundary and the five tags.
# They live here, not in ../prod, so Jenkins can still push to ECR while PROD is destroyed.
#
#   user-ci   its access key is the Jenkins credential aws-citycare (vagrant/.env). The key is created
#             by hand (infra/terraform/README.md), so the secret never enters the Terraform state.
#   role-ci   assumed by ci/scripts/lib.sh (aws_ci_role) for every AWS call of the pipeline:
#               - ECR: push and pull the 7 CityCare repositories
#               - SSM Run Command (AWS-RunShellScript) on our own instances: the PROD deploy runs ON the
#                 node (k3s/prod/node-run.sh). The boundary gives roles no ssm:StartSession, so the
#                 pipeline cannot open a tunnel to the k3s API.
#               - S3: only the ci/ prefix of the backup bucket (deploy bundle, command output, rollback list)
#               - ec2:DescribeInstances, to find the PROD node and its public IP
#             No SSM parameters (the node reads the secrets with its own role), no other bucket, no IAM.

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  boundary   = "arn:aws:iam::${local.account_id}:policy/BJIT-ACADEMY-YSD6-DEVOPS-CLOUD-TRAINEES-BOUNDARY"
  ci_prefix  = "ci"
}

# ---------------------------------------------------------------- CI user (Jenkins)
resource "aws_iam_user" "ci" {
  name                 = "${local.prefix}-user-ci"
  permissions_boundary = local.boundary

  tags = { Name = "${local.prefix}-user-ci" }
}

data "aws_iam_policy_document" "user_ci" {
  statement {
    sid       = "AssumeCiRoleOnly"
    actions   = ["sts:AssumeRole"]
    resources = [aws_iam_role.ci.arn]
  }
}

resource "aws_iam_user_policy" "ci" {
  name   = "${local.prefix}-policy-user-ci"
  user   = aws_iam_user.ci.name
  policy = data.aws_iam_policy_document.user_ci.json
}

# ---------------------------------------------------------------- CI role
# Trusted by the CI user only: Jenkins is the one caller. The engineer's own user cannot assume it, so
# the role (and CloudTrail's AssumeRole events) always means "Jenkins with its own key". By hand,
# ci/scripts/*.sh warn and go on with your own credentials.
data "aws_iam_policy_document" "trust_ci" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_user.ci.arn]
    }
  }
}

resource "aws_iam_role" "ci" {
  name                 = "${local.prefix}-role-ci"
  assume_role_policy   = data.aws_iam_policy_document.trust_ci.json
  permissions_boundary = local.boundary
  max_session_duration = 3600

  tags = { Name = "${local.prefix}-role-ci" }
}

data "aws_iam_policy_document" "ci" {
  # Docker login. GetAuthorizationToken has no resource scope.
  statement {
    sid       = "EcrToken"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid = "EcrPushPull"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:PutImage",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
    ]
    resources = [for repo in aws_ecr_repository.app : repo.arn]
  }

  # Run Command only on instances tagged as ours. The document is in its own statement: it has no
  # tags, so the tag condition would never match it.
  statement {
    sid       = "RunCommandOnOwnInstances"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:aws:ec2:${var.region}:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Owner"
      values   = ["trainee-${var.trainee_id}"]
    }
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Project"
      values   = ["citycare"]
    }
  }
  statement {
    sid       = "RunShellScriptDocument"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:aws:ssm:${var.region}::document/AWS-RunShellScript"]
  }
  # Command status. These actions have no resource scope.
  statement {
    sid       = "CommandStatus"
    actions   = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
    resources = ["*"]
  }

  # Find the PROD node (by its Name tag), its state and its public IP. Read-only, no resource scope.
  statement {
    sid       = "FindInstance"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }

  # The deploy bundle, the Run Command output and the rollback list, under ci/ only.
  statement {
    sid       = "CiObjects"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${aws_s3_bucket.backup.arn}/${local.ci_prefix}/*"]
  }
  statement {
    sid       = "ListCiObjects"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.backup.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.ci_prefix}/*"]
    }
  }
}

resource "aws_iam_role_policy" "ci" {
  name   = "${local.prefix}-policy-ci"
  role   = aws_iam_role.ci.id
  policy = data.aws_iam_policy_document.ci.json
}
