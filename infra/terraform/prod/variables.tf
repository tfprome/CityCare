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

variable "vpc_cidr" {
  description = "CIDR of the PROD VPC."
  type        = string
  default     = "10.30.0.0/16"
}

variable "subnet_cidr" {
  description = "CIDR of the one public subnet."
  type        = string
  default     = "10.30.1.0/24"
}

variable "allowed_ingress_cidrs" {
  description = "Who may reach HTTP/HTTPS. Set the office IP in terraform.tfvars while building; open to 0.0.0.0/0 for demos."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition     = alltrue([for c in var.allowed_ingress_cidrs : can(cidrhost(c, 0))])
    error_message = "Every allowed_ingress_cidrs item must be a valid CIDR, for example \"203.0.113.10/32\" (no spaces)."
  }
}

variable "root_volume_size" {
  description = "Root gp3 volume in GB (OS, k3s, images). Root + data volume must stay <= 30 GB."
  type        = number
  default     = 20
}

variable "swap_size_gb" {
  description = "Swapfile size in GB: a safety net for the 4 GB node."
  type        = number
  default     = 2
}

variable "k3s_channel" {
  description = "k3s release channel, the same as DEV (vagrant/provision/30-k3s.sh)."
  type        = string
  default     = "stable"
}

variable "k3s_version" {
  description = "Exact k3s version to pin, for example v1.33.5+k3s1. Empty means the latest of k3s_channel."
  type        = string
  default     = ""
}

variable "ecr_credential_provider_version" {
  description = "Version of the kubelet ecr-credential-provider. artifacts.k8s.io publishes only some versions (v1.33.0 is a 404): check with curl -I https://artifacts.k8s.io/binaries/cloud-provider-aws/<v>/linux/amd64/ecr-credential-provider-linux-amd64. It need not match k3s: the credential-provider API v1 is stable."
  type        = string
  default     = "v1.37.1"
}

variable "schedule_timezone" {
  description = "Timezone of the stop/start schedules."
  type        = string
  default     = "Asia/Dhaka"
}

variable "start_cron" {
  description = "EventBridge Scheduler cron for starting the server."
  type        = string
  default     = "cron(0 9 ? * MON-FRI *)"
}

variable "stop_cron" {
  description = "EventBridge Scheduler cron for stopping the server."
  type        = string
  default     = "cron(0 19 ? * MON-FRI *)"
}

variable "holiday_dates" {
  description = "Holidays (YYYY-MM-DD, Asia/Dhaka): the weekday start skips these dates, so the server stays off from the evening before until 09:00 on the next working day. Past dates are ignored."
  type        = list(string)
  default     = ["2026-12-16", "2026-12-25"]
}
