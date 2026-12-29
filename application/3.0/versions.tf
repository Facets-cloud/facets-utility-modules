terraform {
  required_version = ">= 1.4"

  required_providers {
    # set_sensitive is written as a list attribute, which only helm provider 3.x accepts (2.x: use application/2.1).
    helm = {
      source  = "hashicorp/helm"
      version = ">= 3.0.0, < 4.0.0"
    }
  }
}
