terraform {
  required_version = ">= 1.7.0"

  # Local state on purpose, as in eks-terraform: bootstrap solves the
  # chicken-and-egg problem. It creates the state bucket the other layers use
  # (state.tf) and the keyless-auth plumbing CI depends on, so it can neither
  # store its state in that bucket nor run in CI. Apply it once per environment
  # with owner credentials. Keeping it local is also why a broken WIF provider is
  # always recoverable: nothing here needs CI to work.

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.14.0"
    }
  }
}
