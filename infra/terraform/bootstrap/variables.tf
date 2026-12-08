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
