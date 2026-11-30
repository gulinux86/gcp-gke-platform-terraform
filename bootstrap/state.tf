# ============================================
# Remote state bucket for the foundation/workload layers
# ============================================
#
# Created here, in the bootstrap (local state), because a backend bucket cannot
# store the state that manages itself — the same arrangement as eks-terraform's
# bootstrap/s3-state.tf. foundation/ and workload/ only point at it through
# environments/<env>/backend.hcl and must never manage it.
#
# Locking is native to the gcs backend (a .tflock object), so nothing else is needed.

# Customer-managed key for the state bucket. State holds sensitive values
# (TF_VAR_db_password, TF_VAR_api_secret_key end up in it), so it is encrypted
# with a rotated CMEK instead of the Google-managed default: key-level IAM and
# an audit trail of every use in Cloud Audit Logs.
#
# Key rings and keys cannot be deleted in GCP. A destroy schedules the key
# version for destruction and leaves the ring; recreating needs new names.
resource "google_kms_key_ring" "state" {
  name     = "${local.state_bucket}-state"
  location = lower(var.region)

  depends_on = [google_project_service.this]
}

resource "google_kms_crypto_key" "state" {
  name            = "${local.state_bucket}-state"
  key_ring        = google_kms_key_ring.state.id
  rotation_period = "7776000s" # 90 days
  purpose         = "ENCRYPT_DECRYPT"
}

# Unlike S3 + KMS, the principals running Terraform need no key permission: GCS
# encrypts and decrypts through its own service agent, which is what gets the grant.
data "google_storage_project_service_account" "gcs" {
  depends_on = [google_project_service.this]
}

resource "google_kms_crypto_key_iam_member" "gcs_state" {
  crypto_key_id = google_kms_crypto_key.state.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${data.google_storage_project_service_account.gcs.email_address}"
}

resource "google_storage_bucket" "state" {
  name     = local.state_bucket
  location = upper(var.region)

  uniform_bucket_level_access = true
  # State must never be public.
  public_access_prevention = "enforced"

  # Never deleted while it holds state: destroy fails on a non-empty bucket.
  force_destroy = false

  # Versioning lets you recover a previous state if an apply goes wrong.
  versioning {
    enabled = true
  }

  # Keep noncurrent versions for a while, not forever: every apply writes one.
  lifecycle_rule {
    condition {
      num_newer_versions = 10
      with_state         = "ARCHIVED"
    }
    action {
      type = "Delete"
    }
  }

  encryption {
    default_kms_key_name = google_kms_crypto_key.state.id
  }

  # The bucket refuses a CMEK its service agent cannot use.
  depends_on = [google_kms_crypto_key_iam_member.gcs_state]
}
