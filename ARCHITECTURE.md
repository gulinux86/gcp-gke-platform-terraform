# Architecture

A private GKE Standard platform for a two-tier web application (frontend + backend API + PostgreSQL). **Terraform provisions the platform; Argo CD delivers the workloads.** The boundary is deliberate: what has an infrastructure lifecycle (network, cluster, database, identities, IP/WAF/certificate) is Terraform; what has a release lifecycle (Deployments, Services, Gateway routes, add-ons) is Git, reconciled by Argo CD.

---

## Diagram

```
                              Internet
                                 │
                     ┌───────────▼────────────┐
                     │  Static global IP (TF) │◀── networking.gke.io/addresses
                     └───────────┬────────────┘
                     ┌───────────▼────────────┐
                     │ Cloud Armor policy (TF)│◀── GCPBackendPolicy (Git)
                     └───────────┬────────────┘
                     ┌───────────▼────────────────────────┐
                     │ Global External Application LB     │  built by the GKE Gateway
                     │ Gateway + HTTPRoute (Git)          │  controller from Git
                     └───────────┬────────────────────────┘
                                 │ container-native NEGs (pod IPs)
 ┌───────────────────────────────▼─────────────────────────────────────────────┐
 │ VPC  app-<env>-vpc                                                          │
 │  node subnet 10.0.0.0/22 ── pods 10.4.0.0/16 ── services 10.8.0.0/20        │
 │                                                                             │
 │  ┌───────────────────────────────────────────────────────────────────────┐  │
 │  │ GKE Standard  app-<env>-gke   (private nodes, private IP endpoint)    │  │
 │  │                                                                       │  │
 │  │  argocd ── AppProjects + root Application                             │  │
 │  │  external-secrets ──WI──▶ external-secrets-sa ──▶ Secret Manager      │  │
 │  │  backend-<env>  ──WI──▶ backend-sa ──▶ Cloud SQL (Auth Proxy) / GCS   │  │
 │  │  frontend-<env> ──WI──▶ frontend-sa                                   │  │
 │  │  Dataplane V2 (NetworkPolicy) · Managed Prometheus · shielded nodes   │  │
 │  └──────────────┬─────────────────────────────────────┬──────────────────┘  │
 │                 │ egress                               │ PSA peering         │
 │       ┌─────────▼─────────┐               ┌────────────▼────────────┐        │
 │       │ Cloud Router + NAT│               │ Cloud SQL (private IP)  │        │
 │       └───────────────────┘               └─────────────────────────┘        │
 └─────────────────────────────────────────────────────────────────────────────┘

  Control plane access from outside the VPC:
    GitHub Actions / operator ──(Google OAuth token, IAM: container.clusters.connect)──▶
    DNS endpoint  gke-<hash>.<region>.gke.goog   (IP endpoint stays internal)
```

Everything marked **(TF)** is created by this repository. Everything marked **(Git)** is declared in the Kubernetes manifests Argo CD syncs, outside this repository.

---

## Layers

Three independent root modules, per-environment state, no orchestrator.

```
bootstrap/   local state, owner-run once per env: state bucket (CMEK), APIs,
             WIF pool/provider, tf-plan-<env> (read-only) and
             tf-deployer-<env> service accounts
foundation/  gs://serverless-<env>/<env>/foundation
             VPC + secondary ranges, firewall, Cloud NAT, PSA, node SA,
             GKE cluster, node pool
workload/    gs://serverless-<env>/<env>/workload
             Cloud SQL, Secret Manager, Artifact Registry, GCS, audit sink,
             alert policies, Workload Identity GSAs, static IP, Cloud Armor,
             managed cert, Argo CD, Argo CD bootstrap (AppProjects + root app)
```

**Why the cluster is in `foundation` and Argo CD in `workload`.** The Helm provider can only be configured from values that exist before the plan starts. Putting the cluster and the Helm releases in one root makes the provider depend on a resource in the same plan — the chicken-and-egg. Reading the cluster's DNS endpoint from foundation's remote state removes it.

### State

- **The bootstrap owns the state bucket** (`bootstrap/state.tf`). A backend bucket cannot hold the state that manages it, and if `foundation` owned it, a destroy would delete the bucket while holding the lock. `foundation/` and `workload/` only reference it through `backend.hcl`.
- **Versioned**, with noncurrent versions kept until ten newer ones exist — enough to roll back a bad apply without growing forever.
- **Rotated CMEK** (90 days) instead of Google-managed encryption, for key-level IAM and an audit trail. The identities running Terraform need no key grant: the GCS service agent encrypts and decrypts, and only it holds `cryptoKeyEncrypterDecrypter`. KMS rings and keys cannot be deleted, so recreating the bootstrap in the same project needs new key names.
- **Public access prevention enforced**, uniform bucket-level access, no `force_destroy`.
- **Native locking** — the gcs backend writes a `.tflock` object; no extra resource.
- **`bootstrap` keeps local state.** A durability risk (the file lives with whoever applies it), and also why a broken WIF provider is always recoverable: fixing it needs only owner credentials, never CI.

### Layer contract

The workload reads five foundation outputs through `terraform_remote_state`: `vpc_network_id`, `psa_connection_id`, `cluster_name`, `cluster_dns_endpoint`, `workload_identity_pool`. That link exists only at run time — a renamed output passes fmt, validate, every module suite and Trivy, and fails during a workload apply. `scripts/check-layer-contract.sh` compares the referenced names with `foundation/outputs.tf`, credential-free, in `terraform-test` and in the deploy gate. `terraform-plan` derives the same list to decide whether foundation's state is complete enough to plan the workload.

---

## Control plane access

The cluster is private on both sides: nodes have no external IP, and the control plane's IP endpoint is internal (`enable_private_endpoint = true`, no GCP-public CIDRs authorised). Something still has to install Argo CD from a GitHub-hosted runner, which has no stable IP and no route into the VPC.

| Option | Why not / why |
|---|---|
| Public IP endpoint + authorised networks | Runner IPs are unpredictable; the allowlist degenerates to `0.0.0.0/0` |
| Bastion / IAP tunnel | Works, but adds a VM, its patching, and tunnel plumbing in every pipeline step |
| Self-hosted runner inside the VPC | Another fleet to operate and secure |
| **DNS-based endpoint** | **Chosen.** Reachable from anywhere, authorised per request by IAM (`container.clusters.connect`) with the caller's Google token. No IP allowlist, no extra infrastructure; served with a publicly trusted certificate |

Consequences:

- The Helm provider is configured with `host = https://<dns endpoint>` and an OAuth token from `google_client_config` — no CA certificate.
- Operators use `gcloud container clusters get-credentials … --dns-endpoint` (foundation output `get_credentials_command`).
- Revoking an identity's IAM role revokes its cluster access; there is no network-level credential to rotate.

---

## Cluster

| Setting | Value | Why |
|---|---|---|
| Networking | VPC-native (alias IP), pods `/16`, Services `/20` | Pod IPs are VPC addresses: PSA, NetworkPolicy and container-native NEGs see them directly |
| Datapath | Dataplane V2 (`ADVANCED_DATAPATH`) | Native NetworkPolicy enforcement; the legacy Calico block is absent on purpose |
| Gateway API | `CHANNEL_STANDARD` | GKE installs and upgrades the Gateway API CRDs and runs the controller |
| Workload Identity | `<project>.svc.id.goog` | Pods assume Google SAs without keys |
| Security posture | `BASIC`, vulnerability scanning `BASIC` | Built-in workload configuration and image vulnerability reports |
| Binary Authorization | `DISABLED` (variable) | Turned on once the image pipeline attests images |
| Observability | system + workload logs, system metrics, Managed Prometheus | |
| Maintenance | weekends, 03:00–09:00 UTC | Upgrades outside business hours |
| Node pool | COS containerd, `pd-balanced` 50 GB, autoscaling `BALANCED`, auto-repair/upgrade, surge 1 / unavailable 0 | Upgrades never remove capacity |
| Node security | dedicated SA, `GKE_METADATA`, secure boot + integrity monitoring, legacy endpoints off | Pods cannot read node credentials |

---

## GitOps handover

```
terraform (workload)                         Argo CD (from Git)
────────────────────                         ──────────────────
helm_release.argocd        CRDs + controllers (ClusterIP, no HA by default)
helm_release.bootstrap ─┬─ AppProject platform   (cluster-scoped allowed, enumerated sourceRepos)
                        ├─ AppProject apps       (apps_namespaces only, no cluster resources,
                        │                         no ClusterRole/ClusterRoleBinding)
                        └─ Application root ───▶ platform_repo_url / platform_repo_path
                                                 (Applications and ApplicationSets only,
                                                  automated prune + selfHeal)
```

- **Why a local Helm chart for the bootstrap.** `kubernetes_manifest` needs the CRD schema at *plan* time; on a first apply Argo CD's CRDs do not exist yet. Helm hands manifests over at apply time.
- **Why Terraform keeps the AppProjects.** They are the privilege boundary. A boundary stored in the repository it governs can be widened by anyone who can commit to it.
- **The root Application cascades.** Its `resources-finalizer` deletes every child Application and what they own — including the Gateway, which makes the Gateway controller remove the load balancer. That only works while Argo CD and the controller are alive, which is why the teardown drains before destroying.
- **Gateway API CRDs are GKE's.** `gateway_api_config` makes GKE install and upgrade them; `github.com/kubernetes-sigs/gateway-api` is deliberately not in `platform_source_repos`, so an Application trying to install them is refused instead of fighting GKE.
- **The boundary only binds Applications that use it.** Argo CD always has a permissive `default` project. Child Applications must declare `project: platform` or `project: apps`; one that says `project: default` bypasses both lists above.
- **Argo CD is not exposed.** `server.service.type = ClusterIP`; the UI is reached with `kubectl port-forward` (workload output `argocd_port_forward_command`). CRDs are kept on uninstall (`crds.keep`), so removing the release never cascade-deletes Applications.

---

## Edge

The load balancer is built by the GKE Gateway controller from a Gateway + HTTPRoute declared in Git. Terraform keeps the pieces that are security policy or must survive a re-sync, and exports their **names**:

| Terraform | Referenced from Git by |
|---|---|
| `google_compute_global_address.gateway` | `networking.gke.io/addresses` annotation |
| `module.cloud_armor` | `GCPBackendPolicy.spec.default.securityPolicy` |
| `google_compute_managed_ssl_certificate.gateway` (only with `domain_name`) | `networking.gke.io/pre-shared-certs` |

Cloud Armor policy: OWASP XSS and SQLi preconfigured rules, a per-IP throttle (100 req/min, `deny(429)` above it), Adaptive Protection (L7 DDoS), default allow.

Trade-off: the LB is outside Terraform state, so `terraform destroy` does not know it exists. The teardown handles that explicitly (below). The Gateway controller is managed by Google in the control plane and cannot be uninstalled before the Gateway is gone, so draining while the cluster is alive is reliable.

---

## Identity

| Identity | How it is reached | Can do |
|---|---|---|
| `<name>-gke-nodes` | node VM | write logs/metrics, pull from Artifact Registry |
| `backend-sa` | KSA `backend-<env>/backend-<env>` (WI) | Cloud SQL client, app bucket objects, `app-api-key` |
| `frontend-sa` | KSA `frontend-<env>/frontend-<env>` (WI) | nothing (own identity, not the node's) |
| `external-secrets-sa` | KSA `external-secrets/external-secrets` (WI) | read `app-api-key`, `db-password` |
| `tf-plan-<env>` | any workflow of this repo (WIF, `attribute.repository_id`) | read project + state |
| `tf-deployer-<env>` | jobs with `environment: <env>` only (WIF, `attribute.environment`) | apply/destroy |

The KSA names come from `backend_ksas`, `frontend_ksas` and `external_secrets_ksas` in `workload/environments/<env>/terraform.tfvars`. A mismatch with the manifests fails closed: the pod gets no Google credentials.

`terraform-plan` runs on pull requests with the workflow file from the PR's branch, so it must not be able to reach a writing identity. GitHub only adds the `environment` claim to jobs that declare an Environment, and the Environment's protection rules gate those jobs; the WIF provider maps the missing claim to `none`, which matches no binding.

**The repository is identified by its numeric ID.** The WIF provider maps `attribute.repository_id` and its `attribute_condition` compares `assertion.repository_id` with `github_repository_id` (bootstrap tfvars). The ID survives a rename or a transfer, and a repository later created under an old name gets a different ID, so it cannot inherit the trust. The `owner/name` claim is not mapped at all.

The plan SA has no Kubernetes access worth the name, so the workload plan runs with `-refresh=false` (Helm releases are planned from stored state; drift shows at deploy time) and every plan runs with `-lock=false` (the GCS lock would need write access).

---

## Secrets

Secret Manager is the source of truth. Two secrets are created from `TF_VAR_*`: `app-api-key` and `db-password`. External Secrets Operator (through `external-secrets-sa`) can read both and materialise them as Kubernetes Secrets; `backend-sa` can also read `app-api-key` directly.

Automatic rotation is not wired: a secret changes through a `TF_VAR_*` update and an apply. A rotation job would add a new version and let ESO's `refreshInterval` pick it up.

---

## Observability

- **Cluster** — system and workload logs to Cloud Logging, system metrics and Managed Prometheus to Cloud Monitoring.
- **Alerts** (`workload/main.tf`) — edge 5xx ratio > 1%, edge p99 latency > 2 s (both on every `https_lb_rule` in the project, since the Gateway-built LB has generated names), container restart loop (> 5 restarts in 10 min) in this cluster, Cloud SQL disk utilisation > 80%.
- **Audit** — a log sink exports `cloudaudit.googleapis.com` to a GCS bucket; objects are deleted after 365 days.
- **Network** — VPC flow logs on the node subnet (50% sampling), NAT logging (errors only).

---

## Environments

| | hml | prod |
|---|---|---|
| Cluster location | `us-central1-a` (zonal, free-tier control plane) | `us-central1` (regional) |
| Release channel | REGULAR | STABLE |
| Nodes | `e2-standard-2`, on-demand, 1–3 | `e2-standard-4`, on-demand, 1–3 per zone |
| Cluster `deletion_protection` | false | true |
| Audit bucket `force_destroy` | true | false |
| Cloud SQL | `db-f1-micro`, `REGIONAL`, `deletion_protection = false` | same (hard-coded in `workload/main.tf`) |
| WIF pool / SAs | `github-hml`, `tf-plan-hml`, `tf-deployer-hml` | `github-prod`, `tf-plan-prod`, `tf-deployer-prod` |
| State bucket | `serverless-hml` | `serverless-prod` |

Each environment runs in its own GCP project (`TF_VAR_project_id`).

---

## Teardown

GKE creates cloud resources that Terraform does not know about:

| Resource | Created by | Blocks | Handled by |
|---|---|---|---|
| Global LB (forwarding rule, proxy, URL map, backend services) | Gateway controller | static IP delete (workload) | Drain: delete Applications/Gateways, wait for the forwarding rule on the IP to go |
| Zonal NEGs | NEG controller | node subnet delete | Sweep after the cluster is destroyed |
| `gke-*` / `k8s-*` / `gkegw1-*` firewall rules | GKE | VPC delete | Mostly removed with the cluster; sweep the rest by prefix, never a rule in state |
| PVC persistent disks | PD CSI driver | nothing (cost only) | Reported, never deleted |

Order in `terraform-destroy` (`layer: both`):

1. **Drain** (cluster alive): freeze Argo CD automation parents-first; delete ApplicationSets, then Applications; strip stuck finalizers; delete leftover Gateways, Ingresses and `LoadBalancer` Services; wait for no forwarding rule on the static IP.
2. **Destroy workload** — uninstalls Argo CD through the still-running cluster, then data, identities, IP.
3. **Preflight** — any `gkegw1-*`/`k8s1-*`/`k8s2-*` backend service or URL map left fails the run in seconds.
4. **Destroy foundation in passes** — `-target` node pool + cluster; sweep NEGs and GKE firewall rules in the VPC (VPC and Terraform-owned rule names read from state, not outputs); destroy the rest, including the 10-minute PSA buffer.
5. **Report** unattached PVC disks.

Freezing uses `syncPolicy.automated = null`, not scaling the application controller to zero: the controller is what processes the finalizers the deletion waits on.

---

## Module inventory

| Module | Purpose | Tests |
|---|---|---|
| `foundation/vpc` | VPC, node subnet + secondary ranges, flow logs, PSA | ✓ |
| `foundation/cloud_firewall` | Internal allow rule (+ optional deny-all) | ✓ |
| `foundation/cloud_nat` | Router + NAT, node subnet only | ✓ |
| `foundation/gke_cluster` | Private GKE Standard | ✓ |
| `foundation/gke_node_pool` | Hardened node pool | ✓ |
| `workload/iam_service_account` | SA, project roles, Workload Identity bindings | ✓ |
| `workload/argocd` | Argo CD Helm release | ✓ |
| `workload/argocd_bootstrap` | AppProjects + root Application | ✓ |
| `workload/cloud_sql` | PostgreSQL 15, private IP, TLS, backups | ✓ |
| `workload/cloud_armor` | WAF policy | ✓ |
| `workload/secret_manager` | Secret + version | — |
| `workload/cloud_storage` | Bucket (default: delete objects after 30 days) | — |
| `workload/artifact_registry` | Docker repository | — |

Every suite runs against `mock_provider` (no credentials); `terraform-test` discovers them by the presence of a `tests/` directory.

---

## Known gaps

| Gap | Where | Impact |
|---|---|---|
| Cloud SQL `deletion_protection = false` in every env | `workload/main.tf` (`module.database`) | A destroy or a replacing change deletes the prod database; only backups remain |
| App bucket lifecycle deletes objects after 30 days, versioning off | `modules/workload/cloud_storage` defaults, not overridden | Application data in the bucket expires silently |
| No secret rotation | §Secrets | Secrets change only through a `TF_VAR_*` update and apply |
| Binary Authorization disabled | `modules/foundation/gke_cluster` (`binary_authorization_mode`) | Any image the nodes can pull is admitted |
| `remove_default_node_pool` deprecated | `modules/foundation/gke_cluster` | Validate warning today; the replacement needs GKE 1.36.4-gke.1469000+ |
