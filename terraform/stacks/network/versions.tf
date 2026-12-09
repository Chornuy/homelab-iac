terraform {
  required_version = ">= 1.6.0"

  backend "s3" {}

  required_providers {
    # routeros = {
    #   source  = "terraform-routeros/routeros"
    #   version = "1.99.1"
    # }
    routeros = {
      source  = "TohaUA/routeros"
      version = ">= 1.101.16"
    }
  }
}
