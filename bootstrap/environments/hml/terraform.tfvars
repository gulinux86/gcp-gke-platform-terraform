# Bootstrap — HML. project_id is NOT committed; pass it at apply time:
#   terraform -chdir=bootstrap apply -var-file=environments/hml/terraform.tfvars \
#     -var="project_id=<your-hml-project-id>"
# (state bucket is serverless-<environment>, e.g. serverless-hml)
environment = "hml"
# gulinux86/gcp-gke-platform-terraform — gh api repos/gulinux86/gcp-gke-platform-terraform --jq .id
github_repository_id = "1209498104"
