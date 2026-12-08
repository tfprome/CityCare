# One VPC with one public subnet in the AZ of the data volume. No NAT gateway, Elastic IP or
# load balancer (AWS guideline rule 4): the instance uses the default public IP.

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${local.prefix}-vpc-main" }
}

resource "aws_subnet" "public_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = var.subnet_cidr
  availability_zone       = local.persistent.az # same AZ as the data volume
  map_public_ip_on_launch = true

  tags = { Name = "${local.prefix}-subnet-public-a" }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${local.prefix}-igw-main" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "${local.prefix}-rtb-public" }
}

resource "aws_route_table_association" "public_a" {
  subnet_id      = aws_subnet.public_a.id
  route_table_id = aws_route_table.public.id
}

# Free gateway endpoint: backup and export traffic to S3 stays off the internet.
# SSM and ECR go through the internet gateway (interface endpoints cost about $7 a month each).
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public.id]

  tags = { Name = "${local.prefix}-vpce-s3" }
}

# Only HTTP and HTTPS come in, and only from var.allowed_ingress_cidrs (the office IP while building,
# set in terraform.tfvars; 0.0.0.0/0 again for the checkpoint and final demo).
# No SSH (22) and no Kubernetes API (6443): admin access is SSM only.
#
# The rules are INLINE on purpose. Separate aws_vpc_security_group_*_rule resources are taggable,
# so default_tags sends tags for a new security-group-rule, and the trainee isolation policy
# (statement EC2NotMineEC2) denies ec2:Authorize* on a rule that has no Owner tag yet.
# Inline rules are sent without tags and are allowed. Do not split them out again.
resource "aws_security_group" "app" {
  name        = "${local.prefix}-sg-app"
  description = "CityCare PROD: HTTP and HTTPS in, everything out"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "HTTP to Traefik"
    protocol    = "tcp"
    from_port   = 80
    to_port     = 80
    cidr_blocks = var.allowed_ingress_cidrs
  }

  ingress {
    description = "HTTPS to Traefik"
    protocol    = "tcp"
    from_port   = 443
    to_port     = 443
    cidr_blocks = var.allowed_ingress_cidrs
  }

  # Outbound: SSM, ECR, S3, k3s install, Databricks Files API.
  egress {
    description = "All outbound"
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.prefix}-sg-app" }
}
