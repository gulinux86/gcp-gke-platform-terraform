# GCP Platform — Private GKE + Argo CD (Terraform)

Terraform for a two-tier web application platform (frontend + backend API + managed PostgreSQL) on **GKE Standard**: a private, VPC-native cluster with Workload Identity and Dataplane V2, handed over to **Argo CD** so every Kubernetes workload is delivered by GitOps. Terraform provisions the platform; Argo CD delivers what runs on it.

- Three Terraform roots: `bootstrap` (run once by the owner), `foundation` and `workload`, with per-environment state (`hml` / `prod`).
- GitHub Actions pipelines with keyless auth (Workload Identity Federation), a read-only plan identity for pull requests and a deployer identity gated by GitHub Environments.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the diagram, the design decisions and the teardown.

---

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| Terraform | 1.17.2 in CI (`>= 1.7.0` in code) | module tests use `mock_provider` |
| gcloud CLI + `gke-gcloud-auth-plugin`, `kubectl` | recent | `gcloud components install gke-gcloud-auth-plugin kubectl` |
| Google provider | `>= 6.14.0` (lockfile: 8.12.0) | DNS-based control-plane endpoint |
| Helm provider | `~> 2.17` (lockfile: 2.17.0) | `set {}` block syntax |

```bash
gcloud auth application-default login
gcloud config set project <project-id>
```

---

## Project structure

```
.
├── .github/
│   ├── actions/gcp-terraform-setup/  # WIF auth (plan | deploy identity) + Terraform (+ kubectl)
│   └── workflows/                    # plan, deploy, destroy, test, security-scan, lint, docs
│                                     # + reusable _terraform-test / _terraform-validate / _security-scan
├── bootstrap/                  # Owner-run, local state: state bucket (CMEK), APIs, WIF, plan + deployer SAs
├── foundation/                 # Layer 1: VPC-native network, firewall, NAT, PSA, private GKE cluster, node pool
├── workload/                   # Layer 2: Cloud SQL, secrets, WI identities, edge (IP/WAF/cert), alerts, Argo CD
├── scripts/check-layer-contract.sh  # foundation outputs ⇄ workload references, credential-free
├── .trivyignore                # accepted Trivy findings, each with its reason
└── modules/
    ├── foundation/
    │   ├── vpc/                # VPC, node subnet + pod/service secondary ranges, flow logs, PSA
    │   ├── cloud_firewall/     # Internal allow rule (+ optional deny-all)
    │   ├── cloud_nat/          # Router + NAT scoped to the node subnet
    │   ├── gke_cluster/        # Private GKE Standard (DNS endpoint, WI, Dataplane V2, Gateway API)
    │   └── gke_node_pool/      # Hardened node pool (dedicated SA, GKE_METADATA, shielded, surge upgrades)
    └── workload/
        ├── iam_service_account/# SA + project roles + Workload Identity bindings
        ├── cloud_sql/          # PostgreSQL, private IP only, TLS enforced
        ├── cloud_armor/        # WAF policy (OWASP rules, rate limit, Adaptive Protection)
        ├── argocd/             # Argo CD Helm release (CRDs + controllers only)
        ├── argocd_bootstrap/   # AppProjects + root Application (local Helm chart)
        └── secret_manager/ · cloud_storage/ · artifact_registry/
```

Every environment has its config in `<layer>/environments/<env>/` (`terraform.tfvars` and, for foundation/workload, `backend.hcl`). Secrets are never committed: they come from `TF_VAR_*`.

---

## Architecture in one screen

```
bootstrap/   ── local state ──  state bucket gs://serverless-<env> (CMEK, versioned)
                                APIs · WIF pool/provider · tf-plan-<env> · tf-deployer-<env>
foundation/  ── apply ──▶ gs://serverless-<env>/<env>/foundation
  VPC (nodes /22, pods /16, services /20) · firewall · Cloud NAT · PSA
  GKE Standard: private nodes + private IP endpoint + IAM-authorised DNS endpoint
  node pool (dedicated SA, Workload Identity metadata)
                                │ terraform_remote_state
workload/    ── apply ──▶ gs://serverless-<env>/<env>/workload
  Cloud SQL (PSA) · Secret Manager · Artifact Registry · GCS · audit sink · alerts
  GSAs ⇄ KSAs (Workload Identity) · static IP + Cloud Armor + managed cert
  Argo CD ──▶ AppProjects + root Application
```

| Decision | Choice | Rationale |
|---|---|---|
| Compute | GKE **Standard** | Node pools, DaemonSets and taints under our control |
| Cluster exposure | Private nodes **and** private IP endpoint | Nothing in the cluster has a public IP |
| Control-plane access from CI | **DNS-based endpoint**, IAM-authorised | GitHub runners have no stable IP and no path into the VPC; no bastion, no `0.0.0.0/0` allowlist |
| Delivery | **Argo CD** app-of-apps | Terraform stops at one root Application; Git is the only way to change the cluster |
| Edge | GKE **Gateway API** (in Git) + Terraform-owned IP/WAF/cert | Routing has a release lifecycle (Git); IP, WAF and certificate have an infrastructure lifecycle (Terraform) |
| Workload identity | **Workload Identity** KSA → GSA | No SA keys in pods; per-workload least privilege |
| Secrets | Secret Manager → **External Secrets Operator** | Source of truth stays in Secret Manager; ESO's GSA reads only the listed secrets |
| Egress | **Cloud NAT** scoped to the node subnet | Private nodes still pull public images and reach Git |
| Environments | hml: zonal cluster, `e2-standard-2`; prod: regional, `e2-standard-4`; both on-demand | Free-tier control plane where a zone outage is acceptable |
| CI identities | read-only **plan** SA vs **deployer** SA bound to the GitHub `environment` claim | A pull request can plan but never mint a token that writes |

---

## Usage

### First-time setup

**1. Bootstrap** (once per environment, owner credentials). Run by a human with **local state** (`bootstrap/terraform.tfstate`, git-ignored — keep it safe), never in CI. It creates what the other layers and the pipelines depend on:

- the **state bucket** `serverless-<env>` (`bootstrap/state.tf`): versioned, CMEK-encrypted with a KMS key rotated every 90 days, public access prevented, never force-destroyed;
- the project APIs (`project_services` in `bootstrap/variables.tf`);
- the WIF pool/provider, the read-only plan SA and the deployer SA, each with access to the state bucket only.

The WIF provider trusts this repository by its **numeric ID** (`github_repository_id` in `bootstrap/environments/<env>/terraform.tfvars`), not by `owner/name`, so renaming or transferring the repository does not break CI auth. For a fork or another repository:
```bash
gh api repos/<owner>/<repo> --jq .id
```

```bash
terraform -chdir=bootstrap init
terraform -chdir=bootstrap apply \
  -var-file=environments/hml/terraform.tfvars \
  -var="project_id=<your-hml-project-id>"
```

> **Bucket already exists?** Import it before the first apply, or the create fails with `409 ... already own it`:
> `terraform -chdir=bootstrap import -var-file=environments/hml/terraform.tfvars -var="project_id=<id>" google_storage_bucket.state serverless-hml`.
> The apply then turns on CMEK and the lifecycle rule in place; existing objects keep their old key until rewritten.
>
> Bucket names are global. If `serverless-<env>` is taken, change `local.state_bucket` in `bootstrap/main.tf`, `bucket` in `foundation|workload/environments/<env>/backend.hcl` and `state_bucket` in `workload/environments/<env>/terraform.tfvars` together.

**2. GitHub configuration** (per environment — nothing project-identifying is committed):

| Secret | Value |
|---|---|
| `HML_PROJECT_ID` / `PROD_PROJECT_ID` | GCP project id → `TF_VAR_project_id` |
| `HML_WIF_PROVIDER` / `PROD_WIF_PROVIDER` | bootstrap output `workload_identity_provider` |
| `HML_PLAN_SA` / `PROD_PLAN_SA` | bootstrap output `plan_service_account` (read-only) |
| `HML_WIF_SA` / `PROD_WIF_SA` | bootstrap output `deployer_service_account` |
| `HML_DB_PASSWORD` / `PROD_DB_PASSWORD` | `TF_VAR_db_password` |
| `HML_API_SECRET_KEY` / `PROD_API_SECRET_KEY` | `TF_VAR_api_secret_key` |

Create the GitHub Environments **`hml`** and **`prod`** — the deployer SA only accepts tokens from jobs that declare one of them. Put a required reviewer and a deployment-branch policy on `prod`.

**3. Point Argo CD at Git.** `workload/environments/<env>/terraform.tfvars` sets the repository the root Application watches (`platform_repo_url`, `platform_repo_revision`, `platform_repo_path`), the repositories each AppProject may pull from (`platform_source_repos`, `apps_source_repos`), the namespaces applications may deploy to (`apps_namespaces`) and the Kubernetes service accounts Workload Identity trusts (`backend_ksas`, `frontend_ksas`, `external_secrets_ksas`). The repository must exist before the workload apply, or the root Application cannot sync.

**4. Deploy** via `terraform-deploy` (`environment`, `layer: both`). Locally:
```bash
ENV=hml
export TF_VAR_project_id=<project-id> TF_VAR_db_password=... TF_VAR_api_secret_key=...

terraform -chdir=foundation init -backend-config=environments/$ENV/backend.hcl
terraform -chdir=foundation apply -var-file=environments/$ENV/terraform.tfvars

terraform -chdir=workload init -backend-config=environments/$ENV/backend.hcl
terraform -chdir=workload apply -var-file=environments/$ENV/terraform.tfvars
```

**5. Reach the cluster and Argo CD**
```bash
$(terraform -chdir=foundation output -raw get_credentials_command)   # --dns-endpoint
$(terraform -chdir=workload output -raw argocd_port_forward_command) # https://localhost:8080
$(terraform -chdir=workload output -raw argocd_initial_password_command)
```

### Outputs the Kubernetes manifests reference

The Gateway, the GCPBackendPolicy and the service accounts in the cluster point at Terraform-owned objects by name:

| Kubernetes field | Terraform output |
|---|---|
| Gateway annotation `networking.gke.io/addresses` | workload `gateway_address_name` |
| Gateway option `networking.gke.io/pre-shared-certs` | workload `gateway_certificate_name` (only with `domain_name`) |
| GCPBackendPolicy `spec.default.securityPolicy` | workload `cloud_armor_policy_name` |
| KSA annotation `iam.gke.io/gcp-service-account` | workload `backend_sa_email`, `frontend_sa_email`, `external_secrets_sa_email` |
| ClusterSecretStore `clusterName` / `clusterLocation` | foundation `cluster_name` / `cluster_location` |
| Cloud SQL Auth Proxy instance | workload `database_connection_name` |

### Destroy

`terraform-destroy` with `layer: both` handles the ordering GKE needs (ARCHITECTURE.md §Teardown):

1. **Drain** — freeze Argo CD automation, delete ApplicationSets and Applications (the cascade removes the Gateway), delete leftover Gateways/Ingresses/LoadBalancer Services, wait until no forwarding rule holds the static IP.
2. **Destroy workload** — Argo CD, data, identities, static IP.
3. **Preflight** — fail fast if a GKE-built backend service or URL map is still around.
4. **Destroy foundation** — node pool + cluster first, sweep NEGs and GKE firewall rules left in the VPC, then the rest (the PSA buffer waits ~10 min).
5. **Report** unattached PVC disks (not deleted).

`prod` has `deletion_protection = true` on the cluster: its destroy stops at step 4 until that is turned off in a reviewed change. The prod audit-log bucket is not force-destroyed either. `bootstrap` is never destroyed by the pipeline.

---

## CI/CD

| Workflow | Trigger | What it does |
|---|---|---|
| `terraform-test` | PR | Every module with a `tests/` dir (discovered, not listed) + layer-contract check |
| `security-scan` | PR | Trivy IaC scan (Terraform + Helm), fails on HIGH/CRITICAL, uploads SARIF |
| `lint` | PR | actionlint + shellcheck (pinned with checksums) |
| `terraform-docs` | PR | Module READMEs must match their variables/outputs |
| `terraform-plan` | PR + dispatch | Credential-free validate, then plan per layer with the **read-only plan SA** (`-lock=false`, workload `-refresh=false`), posted as a PR comment. PRs to `main` plan `prod`, other PRs plan `hml` |
| `terraform-deploy` | manual | Gates (tests, validate, Trivy) → **deployer SA** → saved plan → apply |
| `terraform-destroy` | manual | Typed confirmation → drain → workload → preflight → foundation in passes |

PR workflows run on pull requests to `main` and `develop`. The reusable `_terraform-test`, `_terraform-validate` and `_security-scan` are called by both the PR checks and the deploy gate, so they cannot drift apart. Credential selection lives once, in `.github/actions/gcp-terraform-setup`. All actions are pinned to commit SHAs.

Credential-free checks, the same ones CI runs:
```bash
terraform fmt -check -recursive
bash scripts/check-layer-contract.sh
terraform -chdir=modules/foundation/gke_cluster init -backend=false && terraform -chdir=modules/foundation/gke_cluster test
```

---

## Security model

1. **Edge** — Cloud Armor (OWASP XSS/SQLi rules, 100 req/min per IP rate limit, Adaptive Protection) attached to the Gateway's backend services through `GCPBackendPolicy`.
2. **Network** — private nodes, private IP endpoint, no GCP-public CIDRs authorised; egress only through NAT scoped to the node subnet; NetworkPolicy enforced by Dataplane V2.
3. **Control plane** — external access only through the DNS endpoint, authorised by IAM per request; no client certificates.
4. **Nodes** — dedicated node SA (`container.defaultNodeServiceAccount` + Artifact Registry reader), shielded VMs with secure boot, `GKE_METADATA` hides node credentials from pods, legacy metadata endpoints disabled.
5. **Identity** — pods use Workload Identity, bound per `namespace/ksa`.
6. **Database** — Cloud SQL private IP only (PSA), TLS enforced (`ENCRYPTED_ONLY`), automatic backups; `backend-sa` holds `cloudsql.client`.
7. **Secrets** — Secret Manager; ESO's GSA has accessor on the listed secrets only. Initial values come from `TF_VAR_*` and **are** in Terraform state — the state bucket is CMEK-encrypted, versioned and readable only by the plan/deployer SAs and the owner.
8. **GitOps boundary** — the `apps` AppProject cannot create cluster-scoped resources, ClusterRoles or ClusterRoleBindings, and only deploys to `apps_namespaces` (`frontend-*` / `backend-*`).
9. **Audit** — `cloudaudit.googleapis.com` logs exported to GCS; objects are deleted after 365 days (lifecycle rule, no retention lock).
10. **CI** — keyless WIF. The provider accepts only tokens whose `repository_id` matches this repository; the deployer SA additionally requires the GitHub `environment` claim.

| Service account | Grants | Scope |
|---|---|---|
| `<name>-gke-nodes` | `container.defaultNodeServiceAccount`, `artifactregistry.reader` | Project |
| `backend-sa` | `cloudsql.client`; `storage.objectUser`; `secretAccessor` | Project; app bucket; `app-api-key` |
| `frontend-sa` | — (identity only) | — |
| `external-secrets-sa` | `secretAccessor` | `app-api-key`, `db-password` |
| `tf-plan-<env>` | `viewer`, `iam.securityReviewer`, state `objectViewer` | Project; state bucket |
| `tf-deployer-<env>` | `deployer_roles` in `bootstrap/variables.tf`, state `objectAdmin` | Project; state bucket |

---

## Troubleshooting

**Workload plan skipped: "foundation layer does not currently publish everything".** Foundation is not applied (or half destroyed) for that env. Apply `layer: foundation` first.

**Every workflow fails at auth with `The given credential is rejected by the attribute condition`.** The token's `repository_id` does not match `github_repository_id` in the bootstrap tfvars (a fork, a recreated repository, or a bootstrap not re-applied). Fix the value and re-apply `bootstrap/` for that env.

**`terraform-deploy` fails at auth with `Permission 'iam.serviceAccounts.getAccessToken' denied`.** The job's token has no matching `environment` claim. Check that the GitHub Environment exists with the exact name (`hml`/`prod`) and that `bootstrap/` has been applied with the current code.

**Helm provider: `Unauthorized` / `forbidden` reaching the cluster.** The identity needs `container.clusters.connect` (in `roles/container.admin` for the deployer) and the DNS endpoint must allow external traffic (`gke_cluster` default).

**Root Application stuck in `Unknown` / `repository not found`.** The repository in `platform_repo_url` does not exist or is private without credentials in Argo CD.

**Foundation destroy: `subnetwork ... is already being used by .../networkEndpointGroups/...`.** A NEG survived the cluster. Re-run `terraform-destroy` with `layer: foundation` — the sweep deletes NEGs in the VPC before the subnet.

**State lock: `Error acquiring the state lock`.** Make sure nothing is running, then `terraform force-unlock -force <lock-id>`.

---

## Known gaps

Open items, also listed in [ARCHITECTURE.md §Known gaps](ARCHITECTURE.md#known-gaps):

- **Cloud SQL is not deletion-protected in any env.** `workload/main.tf` hard-codes `deletion_protection = false` (and `db-f1-micro`, `REGIONAL`) for hml and prod alike.
- **App bucket deletes objects after 30 days.** `cloud_storage` defaults to a `Delete` lifecycle at 30 days with versioning off, and `workload/` does not override them.
- **No secret rotation.** Secrets change only through a `TF_VAR_*` update and an apply.
- **Binary Authorization is off** (`binary_authorization_mode = "DISABLED"`) until the image pipeline signs images.
- **`remove_default_node_pool` is deprecated** in the Google provider (8.x). `terraform validate` warns; the replacement (`initial_node_count = 0`) needs GKE 1.36.4-gke.1469000+.
