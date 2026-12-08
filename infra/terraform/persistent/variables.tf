variable "trainee_id" {
  description = "Your BJIT trainee ID, used in the Owner tag and every resource name (trainee-<id>-...)."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-z]+$", var.trainee_id))
    error_message = "trainee_id must be lowercase letters and digits only."
  }
}

variable "region" {
  description = "The one AWS region assigned to you. Everything lives here (AWS guideline rule 1)."
  type        = string
}

variable "az" {
  description = "The one availability zone of PROD. The data volume and the PROD subnet must be in the same AZ."
  type        = string
  default     = "us-east-1a"
}

variable "apps" {
  description = "Services that get an ECR repository."
  type        = list(string)
  default = [
    "auth-service",
    "patient-service",
    "appointment-service",
    "billing-service",
    "notification-service",
    "api-gateway",
    "frontend",
  ]
}

variable "ecr_keep_images" {
  description = "Images kept per ECR repository."
  type        = number
  default     = 10
}

variable "backup_retention_days" {
  description = "Days a backup file is kept in the backup bucket."
  type        = number
  default     = 14
}

variable "data_volume_size" {
  description = "Size in GB of the data volume. Root (20 GB) + this must stay <= 30 GB."
  type        = number
  default     = 10

  validation {
    condition     = var.data_volume_size >= 1 && var.data_volume_size <= 10
    error_message = "data_volume_size must be 1-10 GB, so root (20 GB) + data stays within the 30 GB gp3 limit."
  }
}

variable "alert_email" {
  description = "Email address that receives the SNS alerts. Keep it in terraform.tfvars (gitignored)."
  type        = string
}
