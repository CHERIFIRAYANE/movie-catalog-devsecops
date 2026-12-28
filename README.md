# Movie Catalog on Kubernetes (DevSecOps practice)

[![CI](https://github.com/CHERIFIRAYANE/movie-catalog-devsecops/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/CHERIFIRAYANE/movie-catalog-devsecops/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/tag/CHERIFIRAYANE/movie-catalog-devsecops?label=release)](https://github.com/CHERIFIRAYANE/movie-catalog-devsecops/tags)
![Kubernetes](https://img.shields.io/badge/Kubernetes-1.34-326CE5?logo=kubernetes&logoColor=white)
![OpenBao](https://img.shields.io/badge/secrets-OpenBao-1f6feb)
![Argo CD](https://img.shields.io/badge/GitOps-Argo%20CD-EF7B4D?logo=argo&logoColor=white)
![Cosign](https://img.shields.io/badge/images-signed%20with%20Cosign-2a9d8f)
![Kyverno](https://img.shields.io/badge/admission-Kyverno-6f42c1)

A movie catalog web app (React, Django REST, PostgreSQL) deployed on a local Kubernetes cluster, used to practice Kubernetes, security and DevSecOps step by step.

> Originally a school project. I rebuilt its containerization and Kubernetes deployment from scratch to practice DevSecOps.

## Highlights

| Area | What is in place |
| --- | --- |
| **Supply chain** | the CI builds, scans, publishes and signs every image (Cosign, keyless); Kyverno refuses any image that isn't signed by this repo's CI or on a list pinned by digest |
| **GitOps** | Argo CD deploys from `main`, runs the database migrations first, and undoes manual changes in the cluster |
| **Secrets** | OpenBao with Kubernetes auth and the Agent injector: the backend's key is never in Git, in etcd or in an environment variable |
| **Database access** | each backend pod gets its own temporary PostgreSQL user, created by OpenBao; migrations use a separate one, valid for 15 minutes |
| **Workloads** | Pod Security Admission `restricted`: every container non-root, no privilege escalation, no capabilities, seccomp `RuntimeDefault` |
| **Network** | Calico, default-deny ingress **and** egress, one NetworkPolicy per allowed flow, no pod of the app can reach the Internet |
| **Identity** | one ServiceAccount per app, no API token mounted, least-privilege RBAC |
| **CI** | 11 required checks on every PR: tests, SAST, secret scanning, image scanning, manifest validation, workflow audit |
| **Next** | SBOM, database backups, then observability ([roadmap](#roadmap)) |

## From a commit to the cluster

```mermaid
flowchart LR
  PR([Pull request]) -->|"11 required checks"| M([merge to main])
  subgraph ci["GitHub Actions"]
    P["build + push<br/>tag = commit ID"] --> S["sign the digest<br/>Cosign, keyless"]
  end
  M --> P
  S --> G[("GHCR<br/>image + signature")]
  M2([PR that changes<br/>the image tag]) --> A["Argo CD<br/>syncs from Git"]
  G -.-> M2
  A --> K{"Kyverno<br/>signed by this CI,<br/>or on the allow list?"}
  K -->|yes| R["Pod created"]
  K -->|no| X["Refused"]
```

Publishing and deploying are two separate actions: every merge publishes a new image, but the cluster only changes when a pull request changes the tag in `k8s/app/`.

## Architecture

```mermaid
flowchart LR
  browser(["Browser"]) -->|"localhost:80"| traefik

  subgraph kind["kind cluster: 1 control plane + 2 workers, Calico CNI"]
    subgraph ns_traefik["ns traefik"]
      traefik["Traefik<br/>Ingress controller"]
    end
    subgraph ns_app["ns devsecops: PSA restricted, default-deny"]
      frontend["frontend<br/>React on nginx :8080"]
      backend["backend<br/>Django + Gunicorn :8000"]
      migrate["migrate Job<br/>before each deployment"]
      postgres[("PostgreSQL<br/>StatefulSet + PVC")]
    end
    subgraph ns_bao["ns openbao"]
      openbao["OpenBao<br/>standalone, audit log"]
    end
    subgraph ns_kube["ns kube-system"]
      dns["CoreDNS"]
    end
  end

  traefik -->|"/ to :8080"| frontend
  traefik -->|"/api to :8000"| backend
  backend -->|":5432"| postgres
  backend -->|":8200"| openbao
  backend -->|":53 UDP + TCP"| dns
  migrate -->|":5432"| postgres
  migrate -->|":8200"| openbao
  migrate -->|":53 UDP + TCP"| dns
  openbao -->|":5432, creates the<br/>temporary users"| postgres
```

Every arrow is an allowed network flow. In the `devsecops` namespace, everything else is denied, in both directions: the frontend and PostgreSQL have no egress at all.

### How the backend gets its secret

The backend's signing key (`SECRET_KEY`) comes from **OpenBao**, not from a Kubernetes Secret:

```mermaid
sequenceDiagram
  autonumber
  participant K as kubelet
  participant A as OpenBao Agent<br/>(in the backend pod)
  participant B as OpenBao
  participant API as API server
  participant D as Django

  K->>A: projected JWT (audience openbao, 10 min)
  A->>B: login on auth/kubernetes, role backend, with the JWT
  B->>API: TokenReview of the JWT
  API-->>B: valid, ServiceAccount devsecops/backend
  B-->>A: OpenBao token (1h, policy backend-read)
  A->>B: read secret/data/devsecops/backend
  B-->>A: SECRET_KEY
  A->>D: file /vault/secrets/secret-key (in memory)
  Note over D: reads it through SECRET_KEY_FILE,<br/>never talks to OpenBao
  Note over A,B: the Agent sidecar keeps renewing the token
```

### How the backend gets its database user

The backend has no fixed database user. The Agent asks OpenBao for one, and OpenBao creates it in PostgreSQL:

| | Backend | Migration Job |
| --- | --- | --- |
| ServiceAccount and OpenBao role | `backend` | `migrator` |
| PostgreSQL group | `app_rw`: reads and writes rows | `movie_owner`: owns the tables, can change them |
| Lifetime of the user | 1 hour, renewed by the Agent, 24 hours at most | 15 minutes |

So a leaked database password stops working on its own, and the running application can't change the structure of the tables. The full explanation is in [docs/dynamic-database-passwords.md](docs/dynamic-database-passwords.md).

## What is implemented

**Cluster**

- kind cluster: 1 control plane and 2 workers, with Calico as the CNI (needed to enforce NetworkPolicies).
- Traefik installed with Helm as the Ingress controller, exposed through a NodePort mapped to `localhost:80`.

**Workloads**

- Frontend and backend Deployments with liveness and readiness probes, plus CPU and memory requests and limits.
- The backend's readiness probe checks the database (`/api/ready/`), its liveness probe doesn't (`/api/health/`). Tested by stopping PostgreSQL: the pod stops receiving traffic, isn't restarted, and comes back on its own.
- Database migrations in their own Job, with their own database user.
- PostgreSQL as a StatefulSet with a persistent volume, configured through a ConfigMap and a Secret.
- OpenBao (open-source fork of Vault) installed with Helm in its own namespace, in standalone mode with persistent storage and an audit log.

**GitOps (Argo CD)**

- Three Applications follow the `main` branch: `network`, `movie-app` and `postgres-app`.
- `network` and `movie-app` sync automatically and undo manual changes (`selfHeal`). `postgres-app` is synced by hand on purpose: a change there restarts the database.
- The migration Job is a `PreSync` hook: if a migration fails, the new version isn't deployed.
- Nothing is deleted automatically (`prune: false`).

**Admission control (Kyverno, `Deny` mode, namespace `devsecops`)**

- `require-signed-images`: an image of this repo must be signed by its `ci.yml`, running on `main`.
- `allowed-images`: any other image must be on a list pinned by digest (PostgreSQL and OpenBao today). Init containers are checked too.

| Image | Result |
| --- | --- |
| signed by this CI | accepted |
| from this repo, published before signing | refused: no signature |
| `nginx` | refused: not on the allow list |

**Security**

- No secrets in Git: real Secrets are ignored, and only templates with placeholder values are committed.
- **Secrets manager (OpenBao)** for the backend's signing key and the database users:
  - stored encrypted on disk, never in etcd (Kubernetes Secrets are only base64-encoded there);
  - the backend authenticates with its own ServiceAccount: a projected JWT whose audience is `openbao`, so the API server refuses it and OpenBao accepts it only for the `backend` role;
  - the role gives a 1-hour token with a policy that can only read the backend's key and ask for its database user (least privilege, tested: other paths, writes and policy changes are refused);
  - the OpenBao Agent, added by the injector, writes the key to an in-memory file; Django reads it through `SECRET_KEY_FILE` and never talks to OpenBao;
  - every request is written to an audit log, declared in the server's config (OpenBao 2.3.2+ refuses to create audit devices through the API);
  - the configuration is code (`k8s/openbao/configure.sh`), and can be replayed on a new OpenBao.
- The backend refuses to start without a real `SECRET_KEY` and database password (fail closed), and the image is built without secrets.
- Dedicated namespace `devsecops`, with Pod Security Admission set to `enforce: restricted`: any pod running as root, without a seccomp profile or with capabilities is refused.
- Every container runs as non-root, with no privilege escalation, all Linux capabilities dropped and the `RuntimeDefault` seccomp profile:
  - backend: UID 10001, read-only root filesystem;
  - frontend: `nginx-unprivileged` (UID 101) listening on 8080 instead of 80;
  - PostgreSQL: starts directly as UID 999, with `fsGroup` for its volume.
- One ServiceAccount per app, with `automountServiceAccountToken: false`: no pod gets an API token, since none of them calls the API server.
- Default-deny NetworkPolicies for ingress **and** egress, plus one policy per allowed flow: Traefik → frontend/backend, backend and migration Job → PostgreSQL, CoreDNS and OpenBao, OpenBao → PostgreSQL. No pod of the app can reach the Internet.
- RBAC: example Roles and a RoleBinding for a ServiceAccount, following least privilege.

## CI pipeline

Every pull request runs two workflows: [`ci.yml`](.github/workflows/ci.yml) and [`codeql.yml`](.github/workflows/codeql.yml). The `main` branch is protected by a ruleset: no direct push, no force push, and a PR can only be merged (squash) when the 11 required checks pass.

```mermaid
flowchart LR
  PR([Pull request]) --> T["Tests<br/>backend, frontend"]
  PR --> C["Code<br/>CodeQL, gitleaks"]
  PR --> I["Images<br/>Trivy"]
  PR --> K["Manifests<br/>kubeconform, kind"]
  PR --> Z["Workflows<br/>zizmor"]
  T & C & I & K & Z --> M([merge to main])
  M --> P["publish<br/>build, push to GHCR, sign"]
```

| Job | Checks |
| --- | --- |
| backend | flake8, Django tests against a PostgreSQL 16 service container |
| frontend | ESLint, Vitest, production build |
| CodeQL (3 checks) | static analysis (SAST) of the Python, the JavaScript and the workflows, also every week |
| gitleaks | no secret in the whole Git history |
| Trivy (2 checks) | builds both images, fails on a high or critical vulnerability that has a fix |
| manifests (kubeconform) | every manifest is valid against the Kubernetes 1.34 schemas and the Argo CD and Kyverno ones, strict mode |
| manifests (kind + server dry-run) | a throwaway kind cluster accepts the application's manifests, including Pod Security Admission `restricted` |
| zizmor | security audit of the workflows themselves (pedantic), results in Code scanning |
| **publish** | only after a merge, once the other jobs of `ci.yml` have passed: builds both images, tags them with the commit ID, pushes them to GHCR and signs them |

Pipeline hardening:

- every action pinned by commit SHA, the PostgreSQL and tool images by digest, the kind binary checked by SHA-256
- `GITHUB_TOKEN` read-only by default, `persist-credentials: false` on checkout; only `publish` can write packages and ask for an identity token
- repository settings: SHA pinning required, actions allowlist, approval for fork PRs
- concurrency group: a new push cancels the previous run of the same PR
- Dependabot opens weekly update PRs for actions, npm, pip and base images, with a 7-day cooldown

### Checking a signature

The images are signed without a long-lived key: GitHub proves the identity of the workflow, and Sigstore turns it into a 10-minute certificate. Anyone can check that an image comes from this repo's CI:

```powershell
docker run --rm ghcr.io/sigstore/cosign/cosign:v3.1.5 verify `
  ghcr.io/cherifirayane/movie-catalog-devsecops/backend:1cb80ffac4b904bd9fb20b72d5bc4ff0c1f3300d `
  --certificate-identity https://github.com/CHERIFIRAYANE/movie-catalog-devsecops/.github/workflows/ci.yml@refs/heads/main `
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## Repository structure

```text
backend/          Django REST API and its Dockerfile
frontend/         React (Vite) app served by nginx, and its Dockerfile
kind/             kind cluster config and Calico custom resources
k8s/
  namespace.yaml  the devsecops namespace, with its Pod Security labels
  app/            backend and frontend Deployments and Services, migration Job
  database/       PostgreSQL StatefulSet, Service and ConfigMap
  network/        Ingress, default-deny and allow NetworkPolicies
  rbac/           ServiceAccounts, Roles and RoleBindings
  traefik/        Helm values for Traefik
  argocd/         Helm values for Argo CD, and its three Applications
  kyverno/        the two image rules: signature and allow list
  openbao/        OpenBao namespace, Helm values, configure.sh (policies, auth, roles, database engine) and unseal.ps1
  examples/       Secret templates with placeholder values (never apply them as they are)
  tests/          netpol-test: a restricted test pod to check what the NetworkPolicies block
docs/
  learning-log.md my learning log: commands, problems met and how I fixed them
  dynamic-database-passwords.md   temporary database users with OpenBao, step by step
```

## Quick start

This is the chain I followed on my machine (Windows, PowerShell). Run every command from the repository root. Click a step to open it.

> [!NOTE]
> I added Kyverno and Argo CD (steps 8 and 9) to a cluster that was already running. I haven't replayed the whole chain on a fresh cluster since then.

**Requirements:** Docker Desktop (with its built-in Kubernetes disabled, since it takes port 80), kind, kubectl and Helm.

<details>
<summary><b>1. Cluster and network</b> (folder <code>kind/</code>)</summary>

```powershell
# Cluster: 1 control plane + 2 workers, default CNI disabled, host port 80 -> node port 30080
kind create cluster --name cka --config kind/kind-config.yaml

# Calico v3.31.4 with the Tigera operator (pod CIDR 10.1.0.0/16, same as kind-config.yaml)
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.31.4/manifests/operator-crds.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.31.4/manifests/tigera-operator.yaml
kubectl create -f kind/custom-resources.yaml
kubectl get tigerastatus   # wait until every line is AVAILABLE True
kubectl get nodes          # all nodes Ready
```

</details>

<details>
<summary><b>2. Ingress controller</b> (folder <code>k8s/traefik/</code>)</summary>

```powershell
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm install traefik traefik/traefik --namespace traefik --create-namespace -f k8s/traefik/values.yaml
```

</details>

<details>
<summary><b>3. Namespace and ServiceAccounts</b> (<code>k8s/namespace.yaml</code>, <code>k8s/rbac/</code>)</summary>

```powershell
kubectl apply -f k8s/namespace.yaml                # devsecops, Pod Security "restricted" enforced
kubectl apply -f k8s/rbac -n devsecops             # one ServiceAccount per app (no token), example Roles
```

Every following command uses `-n devsecops`.

</details>

<details>
<summary><b>4. Database password</b> (never committed)</summary>

The real Secret is not in this repository. `k8s/examples/` only shows its shape with `change-me` values, and the backend refuses to start with `change-me`. **Generate your own value** and create the Secret directly in the cluster:

```powershell
# A random value: 48 random bytes from a cryptographic generator
$bytes = New-Object byte[] 48; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$dbPassword = [Convert]::ToBase64String($bytes)
kubectl create secret generic postgres-secret -n devsecops --from-literal=POSTGRES_PASSWORD=$dbPassword
Remove-Variable bytes, dbPassword   # remove the value from the shell session
```

Things to know:

- `POSTGRES_PASSWORD` is only used when the database volume is created for the first time. To change it later, you also need `ALTER USER postgres PASSWORD '...'` inside PostgreSQL.
- This is the password of the `postgres` superuser, needed to create the database. The backend and the migrations connect with temporary users from OpenBao instead (step 6), and the backend's key is created by OpenBao itself.

</details>

<details>
<summary><b>5. Database</b> (folder <code>k8s/database/</code>)</summary>

```powershell
kubectl apply -f k8s/database -n devsecops
kubectl rollout status statefulset/postgres-deployment -n devsecops
```

</details>

<details>
<summary><b>6. OpenBao</b> (folder <code>k8s/openbao/</code>)</summary>

```powershell
kubectl apply -f k8s/openbao/namespace.yaml        # namespace openbao, Pod Security "restricted"
helm repo add openbao https://openbao.github.io/openbao-helm
helm repo update
helm install openbao openbao/openbao -n openbao -f k8s/openbao/values.yaml
kubectl get pods,pvc -n openbao                    # openbao-0 stays 0/1 until it's unsealed: that's expected
```

**Initialize, once in OpenBao's life.** The output holds the 3 unseal keys and the root token: it goes straight into a file **outside the repository**, never on screen.

```powershell
New-Item -ItemType Directory -Force "$HOME\Desktop\openbao-lab" | Out-Null
kubectl exec -n openbao openbao-0 -- bao operator init -key-shares=3 -key-threshold=2 -format=json > "$HOME\Desktop\openbao-lab\init.json"
```

**Unseal** (2 of the 3 keys), then **configure** (KV engine, policies, Kubernetes auth, roles, a random `SECRET_KEY` generated inside OpenBao, and the database engine that creates the temporary users):

```powershell
powershell -ExecutionPolicy Bypass -File k8s\openbao\unseal.ps1     # -InitFile <path> if init.json is elsewhere

$env:BAO_TOKEN = (Get-Content "$HOME\Desktop\openbao-lab\init.json" -Raw | ConvertFrom-Json).root_token
& "C:\Program Files\Git\bin\bash.exe" k8s/openbao/configure.sh
Remove-Item Env:BAO_TOKEN
```

Things to know:

- OpenBao starts **sealed** after every restart (PC, Docker Desktop, pod): run `unseal.ps1` again. It does nothing if OpenBao is already unsealed, and restarts the backend if it was waiting for its key.
- The Helm 4 + injector combination: `helm upgrade` on this release fails with a conflict on the webhook's `caBundle` (the injector writes its own CA there). Use `--force-conflicts`, then `kubectl rollout restart deployment/openbao-agent-injector -n openbao`.
- If new backend pods start without their Agent container, check the injector's certificate (`kubectl logs -n openbao deployment/openbao-agent-injector`). It can expire when the PC sleeps: `kubectl rollout restart deployment/openbao-agent-injector -n openbao` creates a new one.
- The StatefulSet uses `OnDelete`: after an upgrade, delete `openbao-0` yourself, then unseal.

</details>

<details>
<summary><b>7. Network</b> (folder <code>k8s/network/</code>)</summary>

```powershell
kubectl apply -f k8s/network -n devsecops   # Ingress + default-deny + allowed flows
```

Optional: check what is blocked, from a test pod. Do it now, because Kyverno refuses this pod after step 8 (its image isn't on the allow list).

```powershell
kubectl apply -f k8s/tests/netpol-test.yaml -n devsecops
kubectl exec -n devsecops netpol-test -- nc -zv -w 2 postgres-service 5432   # bad address: no DNS for this pod
kubectl exec -n devsecops netpol-test -- wget -qO- -T 3 http://example.com    # bad address: no egress
kubectl delete pod netpol-test -n devsecops
```

</details>

<details>
<summary><b>8. Kyverno</b> (folder <code>k8s/kyverno/</code>)</summary>

```powershell
helm repo add kyverno https://kyverno.github.io/kyverno/
helm repo update
helm install kyverno kyverno/kyverno --version 3.10.0 -n kyverno --create-namespace --wait --timeout 10m
kubectl apply -f k8s/kyverno
kubectl get policyreports -n devsecops   # after a minute or two: FAIL 0 on every pod
```

Check that an unknown image is refused. The dry-run goes through every check, but creates nothing:

```powershell
kubectl create deployment attack --image=nginx -n devsecops --dry-run=server   # denied: not on the allow list
```

</details>

<details>
<summary><b>9. Argo CD and the application</b> (folder <code>k8s/argocd/</code>)</summary>

There is no image to build: the manifests use the public, signed images published by the CI.

```powershell
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update
helm install argocd argo/argo-cd --version 10.20.13 -n argocd --create-namespace -f k8s/argocd/values.yaml --wait --timeout 10m

# The three Applications. movie-app deploys on its own: the migrate Job first, then the backend and the frontend
kubectl apply -f k8s/argocd/network-app.yaml -f k8s/argocd/postgres-app.yaml -f k8s/argocd/app-app.yaml
kubectl get applications -n argocd
kubectl get pods -n devsecops -w   # wait until the backend is 2/2 (backend + OpenBao Agent)
```

To open the Argo CD page, https://localhost:8081 (user `admin`):

```powershell
kubectl port-forward svc/argocd-server -n argocd 8081:443
```

Things to know:

- The first password is in the Secret `argocd-initial-admin-secret`. Change it, then delete this Secret.
- `network` stays `Progressing`: in kind, the Ingress never gets an external address.
- In a fork, replace this repository's address in `k8s/argocd/*-app.yaml`, and the image names and the identity in `k8s/kyverno/`.

</details>

<details>
<summary><b>10. Movie data</b></summary>

The movie data is not in Git, nor in the published image. Download `tmdb_5000_movies.csv` from the [TMDB 5000 Movie Dataset](https://www.kaggle.com/datasets/tmdb/tmdb-movie-metadata) and save it as `backend/movies.csv`, then copy it into the pod and import it:

```powershell
$pod = kubectl get pod -n devsecops -l app=backend-deployment -o jsonpath='{.items[0].metadata.name}'
kubectl cp backend/movies.csv "devsecops/${pod}:/tmp/movies.csv" -c backend
kubectl exec -n devsecops $pod -c backend -- python manage.py import_movies --csv /tmp/movies.csv
```

Open http://localhost: Traefik sends `/api` to the backend and everything else to the frontend.

</details>

> [!WARNING]
> Never run `kubectl apply -f k8s/examples`: it would replace your real Secret with `change-me`.

## Lab vs production

This is a single-person lab on a laptop. What I would do differently in production:

| | This lab | Production |
| --- | --- | --- |
| Unseal keys | 3 shares, 2 needed, in one file outside the repo | shares split between different people, or encrypted per person (`-pgp-keys`) |
| Unsealing | by hand after each restart (`unseal.ps1`) | auto-unseal with a cloud KMS or an HSM |
| Root token | kept for re-running `configure.sh` | used for the first setup, then revoked |
| OpenBao servers | 1 (standalone) | 3+ with Raft (HA) |
| TLS | disabled on the OpenBao listener | TLS everywhere |
| Injector certificate | self-generated (hence the Helm conflict) | cert-manager |
| Backups | not yet | scheduled snapshots stored outside the cluster |
| Kyverno | 1 copy: if it's down, no new pod can start in `devsecops` | several copies |
| Kyverno rules | applied by hand | managed by Argo CD, like the rest |
| Argo CD login | local `admin` account, through a port-forward | SSO, with one account per person |

## Roadmap

- [x] v0.0: app running on kind with Ingress, NetworkPolicies and basic RBAC; secrets removed from Git
- [x] v0.1: tested quick start on a fresh cluster, first public release
- [ ] v0.2: hardening
  - [x] dedicated namespace, one ServiceAccount per app without API token
  - [x] Pod Security Admission `restricted`, every container non-root (including nginx on 8080)
  - [x] default-deny NetworkPolicies for ingress and egress, only the needed flows allowed
  - [x] secrets manager: OpenBao, Kubernetes auth, Agent injector, audit log, configuration as code
  - [ ] NetworkPolicies in the `openbao` namespace
  - [ ] OpenBao snapshot backups
  - [x] dynamic database users from OpenBao, for the backend and the migrations
  - [ ] remove the unused static database password from the backend
- [x] v0.3: CI with GitHub Actions (tests, build, manifest validation)
- [ ] v0.4: supply chain security
  - [x] gitleaks, CodeQL, Trivy, Dependabot
  - [x] images published on GHCR and signed with Cosign
  - [ ] SBOM for each image
  - [ ] publish an image only when its code changes
- [ ] v0.5: GitOps
  - [x] Argo CD: automatic sync, self-heal, migrations before each deployment
  - [ ] Kyverno rules managed by Argo CD
  - [ ] Helm chart
- [ ] v0.6: observability (Prometheus, Grafana, Loki)
- [ ] v0.7: policy and runtime security
  - [x] Kyverno: only signed or allowed images
  - [ ] Falco
- [ ] v1.0: isolated tenants and tested backups

## Learning log

Everything I did, the commands I typed and the problems I debugged (for example a Calico token expiry that blocked pod deletion) are in [docs/learning-log.md](docs/learning-log.md).
