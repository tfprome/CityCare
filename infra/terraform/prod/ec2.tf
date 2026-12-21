# The one server: t3a.medium, gp3 root, IMDSv2, unlimited CPU credits, k3s from user_data.
# The data volume comes from ../persistent and is only attached here.

# Latest Ubuntu 24.04 LTS AMI from Canonical (owner 099720109477).
# Looked up with ec2:DescribeImages: the trainee user may not read Canonical's public SSM parameter.
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

resource "aws_instance" "app" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = "t3a.medium" # the only type allowed (AWS guideline rule 4)
  subnet_id              = aws_subnet.public_a.id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.node.name

  # Unlimited: the steady load (k3s, 3 databases, 7 services, the monitoring stack) is above the 20 %
  # baseline of a t3a.medium. In standard mode the credits ran out (21 Dec 2026) and AWS held the node at
  # 20 % CPU: deploys crawled, SSM sessions timed out, health checks failed. Unlimited lets it burst; CPU
  # above the baseline is billed (about $0.05 per vCPU-hour for t3a, a few dollars a month with the daily
  # stop). Changing this is in place: no restart, no new instance.
  credit_specification {
    cpu_credits = "unlimited"
  }

  # IMDSv2 only. Hop limit 2 so pods (one network hop away) can use the node role.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  # OS, k3s and container images. Database data is NOT here: it is on the data volume.
  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    encrypted             = true
    delete_on_termination = true
    tags                  = merge(local.tags, { Name = "${local.prefix}-ebs-root-01" })
  }

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    data_volume_id                  = local.persistent.data_volume_id
    swap_size_gb                    = var.swap_size_gb
    k3s_channel                     = var.k3s_channel
    k3s_version                     = var.k3s_version
    ecr_credential_provider_version = var.ecr_credential_provider_version
    region                          = var.region
    kubeconfig_s3_uri               = "s3://${local.persistent.backup_bucket}/${local.kubeconfig_key}"
  })
  # user_data runs only at first boot, so a change to it means a new instance (the rebuild drill).
  user_data_replace_on_change = true

  lifecycle {
    # A newer Ubuntu AMI must not replace the server on a routine apply. Rebuild to pick it up.
    ignore_changes = [ami]

    precondition {
      condition     = var.root_volume_size + local.persistent.data_volume_size <= 30
      error_message = "Root volume + data volume must stay within 30 GB of gp3 (AWS guideline rule 4)."
    }
  }

  tags = { Name = "${local.prefix}-ec2-app-01" }
}

# The data volume lives in ../persistent. A rebuild detaches it from the old instance and
# attaches it to the new one, so MongoDB, MySQL and RabbitMQ keep their data.
resource "aws_volume_attachment" "data" {
  device_name = "/dev/sdf" # shows up as an NVMe device; user_data finds it by volume ID
  volume_id   = local.persistent.data_volume_id
  instance_id = aws_instance.app.id

  # Stop the instance first, so the databases are shut down cleanly before the disk goes.
  stop_instance_before_detaching = true
}
