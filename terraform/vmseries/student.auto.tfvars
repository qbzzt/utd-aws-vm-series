############################################################
# Make sure to fill in the values for access-key, secret-key
# and region before running the terraform.
############################################################
access-key      = ""
secret-key      = ""
region          = ""
ssh-key-name    = "cs-key"

global_tags         = {
  # The tags added below are specific to Palo Alto Networks. You can modify the tags as applicable for your use-case.
  prefix-name-tag     = "AWS-"      # Feel free to modify this if required. This prefix is just meant to make the lab resources identifiable
  managedBy   = "Terraform"
  application = "PANW VM-Series"
  owner       = "Palo Alto Networks - Software NGFW"
}
