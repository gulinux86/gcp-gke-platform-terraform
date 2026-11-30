# The Terraform state bucket is NOT managed by this layer. bootstrap/state.tf
# creates it (versioned, CMEK, public access prevented) and keeps it in the
# bootstrap's local state.
#
# Never import it here: if foundation managed it, `terraform destroy` would
# delete the bucket while the state lock is still held, causing a 404 error.
