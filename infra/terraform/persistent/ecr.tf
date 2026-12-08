# One repository per service. Tags are immutable, so a commit SHA always means the same digest.
resource "aws_ecr_repository" "app" {
  for_each = toset(var.apps)

  name                 = "${local.prefix}-ecr-${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true # only so the handover destroy leaves nothing behind

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = { Name = "${local.prefix}-ecr-${each.key}" }
}

# Keep the last var.ecr_keep_images images per repository (rollback depth), delete older ones.
resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last ${var.ecr_keep_images} images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = var.ecr_keep_images
      }
      action = { type = "expire" }
    }]
  })
}
