name                = "platformcore-prod-mi"
resource_group_name = "rg-mi-prod-infra-platformcore"
location            = "Central India"

tags = {
  Environment = "prod"
  Application = "platform"
  ManagedBy   = "terraform"
  Owner       = "platform-team"
  CostCenter  = "engineering"
}
