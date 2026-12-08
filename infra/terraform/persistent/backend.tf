# State in the bucket created by ../bootstrap, with S3-native locking (no DynamoDB).
# Backend blocks cannot use variables, so the real name is written here.
# First time after bootstrap exists: terraform init -migrate-state
terraform {
  backend "s3" {
    bucket       = "trainee-30256-citycare-s3-iac-state"
    key          = "persistent/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
