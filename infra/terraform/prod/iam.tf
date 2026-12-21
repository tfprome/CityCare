# One role per job, each with only the access it needs. Every role carries the trainee
# permissions boundary (AWS guideline §4); AWS refuses to create a role without it.
#
#   role-node       the EC2 instance: SSM agent, ECR pulls, SSM parameters, assume backup/export,
#                   and the PROD deploy that Jenkins runs on it through SSM Run Command (k3s/prod/node-run.sh)
#   role-backup     backup CronJob (assumed from the node role; k3s has no IRSA): read, write and list
#                   db/ in the backup bucket only (the bucket also holds the kubeconfig and CI files)
#   role-export     extract CronJob (assumed from the node role): write raw files, read the Databricks token
#   role-alert      health-alert CronJob (assumed from the node role): publish to the SNS alert topic
#   role-scheduler  EventBridge Scheduler: start/stop the instance

# ---------------------------------------------------------------- node
data "aws_iam_policy_document" "trust_ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name                 = "${local.prefix}-role-node"
  assume_role_policy   = data.aws_iam_policy_document.trust_ec2.json
  permissions_boundary = local.boundary

  tags = { Name = "${local.prefix}-role-node" }
}

# Session Manager (shell and port-forwarding) instead of SSH.
resource "aws_iam_role_policy_attachment" "node_ssm" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "node" {
  # Image pulls by the kubelet ecr-credential-provider. GetAuthorizationToken has no resource scope.
  statement {
    sid       = "EcrToken"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  # DescribeImages: k3s/prod/deploy.sh, run on the node, turns the commit SHA tag into a digest.
  statement {
    sid = "EcrPull"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
    ]
    resources = local.persistent.ecr_repository_arns
  }

  # deploy.sh reads the PROD secrets at deploy time. Values are SecureStrings with the aws/ssm key.
  statement {
    sid = "ReadParameters"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]
    resources = [
      "arn:aws:ssm:${var.region}:${local.account_id}:parameter${local.param_path}",
      "arn:aws:ssm:${var.region}:${local.account_id}:parameter${local.param_path}/*",
    ]
  }

  # The CronJobs get their own, narrower roles through the node role.
  statement {
    sid       = "AssumeJobRoles"
    actions   = ["sts:AssumeRole"]
    resources = [aws_iam_role.backup.arn, aws_iam_role.export.arn, aws_iam_role.alert.arn]
  }

  # On every boot the node uploads its k3s kubeconfig here; deploy.sh and Jenkins download it.
  # (The trainee user may not use SSM Run Command, and the boundary gives roles no ssm:PutParameter.)
  statement {
    sid       = "PublishKubeconfig"
    actions   = ["s3:PutObject"]
    resources = ["${local.persistent.backup_bucket_arn}/${local.kubeconfig_key}"]
  }

  # The PROD deploy through SSM Run Command (ci/scripts/lib.sh prod_on_node): the node downloads the
  # deploy bundle that Jenkins uploaded, and the SSM agent (with this role) writes the command output.
  # node-run.sh uploads the list of images it can roll back to.
  statement {
    sid       = "CiBundles"
    actions   = ["s3:GetObject"]
    resources = ["${local.persistent.backup_bucket_arn}/ci/bundles/*"]
  }
  statement {
    sid     = "CiResults"
    actions = ["s3:PutObject"]
    resources = [
      "${local.persistent.backup_bucket_arn}/ci/output/*",
      "${local.persistent.backup_bucket_arn}/ci/runs/*",
    ]
  }
}

resource "aws_iam_role_policy" "node" {
  name   = "${local.prefix}-policy-node"
  role   = aws_iam_role.node.id
  policy = data.aws_iam_policy_document.node.json
}

resource "aws_iam_instance_profile" "node" {
  name = "${local.prefix}-profile-node"
  role = aws_iam_role.node.name

  tags = { Name = "${local.prefix}-profile-node" }
}

# ---------------------------------------------------------------- CronJob roles (trusted by the node role)
data "aws_iam_policy_document" "trust_node" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.node.arn]
    }
  }
}

resource "aws_iam_role" "backup" {
  name                 = "${local.prefix}-role-backup"
  assume_role_policy   = data.aws_iam_policy_document.trust_node.json
  permissions_boundary = local.boundary

  tags = { Name = "${local.prefix}-role-backup" }
}

# Only under db/: the same bucket holds k3s/kubeconfig.yaml and ci/, which the backup must not touch.
# GetObject is for the restore (#661116), which runs as this role too.
data "aws_iam_policy_document" "backup" {
  statement {
    sid       = "ReadWriteBackups"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${local.persistent.backup_bucket_arn}/db/*"]
  }
  statement {
    sid       = "ListBackups"
    actions   = ["s3:ListBucket"]
    resources = [local.persistent.backup_bucket_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["db/", "db/*"]
    }
  }
}

resource "aws_iam_role_policy" "backup" {
  name   = "${local.prefix}-policy-backup"
  role   = aws_iam_role.backup.id
  policy = data.aws_iam_policy_document.backup.json
}

resource "aws_iam_role" "export" {
  name                 = "${local.prefix}-role-export"
  assume_role_policy   = data.aws_iam_policy_document.trust_node.json
  permissions_boundary = local.boundary

  tags = { Name = "${local.prefix}-role-export" }
}

# Raw files are write-once: PutObject only, no delete, no overwrite (the job uses --if-none-match).
data "aws_iam_policy_document" "export" {
  statement {
    sid       = "WriteRaw"
    actions   = ["s3:PutObject"]
    resources = ["${local.persistent.raw_bucket_arn}/*"]
  }
  statement {
    sid       = "ReadRawForChecks"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [local.persistent.raw_bucket_arn, "${local.persistent.raw_bucket_arn}/*"]
  }
  statement {
    sid       = "DatabricksToken"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:${var.region}:${local.account_id}:parameter${local.param_path}/databricks-token"]
  }
}

resource "aws_iam_role_policy" "export" {
  name   = "${local.prefix}-policy-export"
  role   = aws_iam_role.export.id
  policy = data.aws_iam_policy_document.export.json
}

# Only this role can publish alerts, so no other pod on the node can send email through SNS.
resource "aws_iam_role" "alert" {
  name                 = "${local.prefix}-role-alert"
  assume_role_policy   = data.aws_iam_policy_document.trust_node.json
  permissions_boundary = local.boundary

  tags = { Name = "${local.prefix}-role-alert" }
}

data "aws_iam_policy_document" "alert" {
  statement {
    sid       = "PublishAlerts"
    actions   = ["sns:Publish"]
    resources = [local.persistent.sns_topic_arn]
  }
}

resource "aws_iam_role_policy" "alert" {
  name   = "${local.prefix}-policy-alert"
  role   = aws_iam_role.alert.id
  policy = data.aws_iam_policy_document.alert.json
}

# ---------------------------------------------------------------- scheduler
data "aws_iam_policy_document" "trust_scheduler" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name                 = "${local.prefix}-role-scheduler"
  assume_role_policy   = data.aws_iam_policy_document.trust_scheduler.json
  permissions_boundary = local.boundary

  tags = { Name = "${local.prefix}-role-scheduler" }
}

data "aws_iam_policy_document" "scheduler" {
  statement {
    sid       = "StartStopServer"
    actions   = ["ec2:StartInstances", "ec2:StopInstances"]
    resources = [aws_instance.app.arn]
  }
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "${local.prefix}-policy-scheduler"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.scheduler.json
}
