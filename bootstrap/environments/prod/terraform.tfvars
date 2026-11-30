# Bootstrap — PROD. project_id is NOT committed; pass it at apply time:
#   terraform -chdir=bootstrap apply -var-file=environments/prod/terraform.tfvars \
#     -var="project_id=<your-prod-project-id>"
environment = "prod"
# gulinux86/gcp-gke-platform-terraform — gh api repos/gulinux86/gcp-gke-platform-terraform --jq .id
github_repository_id = "1209498104"
