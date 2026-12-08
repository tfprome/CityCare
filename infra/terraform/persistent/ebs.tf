# Data volume of MongoDB, MySQL and RabbitMQ. ../prod attaches it to the instance, and
# user_data mounts it at /var/lib/citycare-data. It lives here so a PROD destroy keeps the data.
# The DB passwords on it come from SSM (infra/scripts/prod-secrets.sh), which also outlives PROD.
#
# Root (20 GB, in ../prod) + data (var.data_volume_size) must stay within gp3 30 GB (AWS guideline rule 4).
resource "aws_ebs_volume" "data" {
  availability_zone = var.az
  type              = "gp3"
  size              = var.data_volume_size
  encrypted         = true

  tags = { Name = "${local.prefix}-ebs-data-01" }
}
