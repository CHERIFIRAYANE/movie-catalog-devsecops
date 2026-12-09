# Movie Catalog on Kubernetes (DevSecOps practice)

[![CI](https://github.com/CHERIFIRAYANE/movie-catalog-devsecops/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/CHERIFIRAYANE/movie-catalog-devsecops/actions/workflows/ci.yml)

A movie catalog web app (React, Django REST, PostgreSQL) deployed on a local Kubernetes cluster, used to practice Kubernetes, security and DevSecOps step by step.

> Originally a school project. I rebuilt its containerization and Kubernetes deployment from scratch to practice DevSecOps.

## Architecture

```text
Browser ── http://localhost ──► kind node :30080 ──► Traefik (Ingress)
                                                     ├── /api ──► backend-service :8000 ──► Django (Gunicorn)
                                                     │                                        │
                                                     │                                        ▼
                                                     │                          postgres-service :5432 ──► PostgreSQL (StatefulSet + PVC)
                                                     └── /    ──► frontend-service :80  ──► React (nginx :8080)
```

The backend's signing key (`SECRET_KEY`) comes from **OpenBao**, not from a Kubernetes Secret:

```text
 ns devsecops: backend pod                                     ns openbao
┌─────────────────────────────────────────────┐             ┌─────────────────────────────────────┐
│ kubelet → JWT (audience openbao, 10 min)     │             │ OpenBao (standalone, PVC, audit log) │
│ vault-agent-init ── login with the JWT ──────┼── :8200 ──► │  role backend → policy backend-read  │
│                 ◄── OpenBao token (1h) ──────┼──────────── │                                      │
│                 ── read the secret ──────────┼──────────► │  secret/data/devsecops/backend       │
│   → /vault/secrets/secret-key (in memory)    │             └──────────────┬──────────────────────┘
│ backend (Django): SECRET_KEY_FILE            │                            │ TokenReview
│ vault-agent: renews the token                │                            ▼
└─────────────────────────────────────────────┘                  API server: "valid, devsecops/backend"
```

Everything runs in the `devsecops` namespace. Allowed network flows (everything else is denied, in both directions):

```text
  ns traefik                         ns devsecops
 ┌───────────┐                      ┌────────────┐
 │           │────── :8080 ────────►│  frontend  │   (no egress)
 │  Traefik  │                      └────────────┘
 │   pods    │                      ┌────────────┐                ┌────────────┐
 │           │────── :8000 ────────►│  backend   │──── :5432 ────►│  postgres  │   (no egress)
 └───────────┘                      └────────────┘                └────────────┘
                                       │      │ :53 UDP + TCP
                              :8200    │      ▼
                                       │    ns kube-system: CoreDNS
                                       ▼
                                 ns openbao: OpenBao server
```

## What is implemented

**Cluster**

- kind cluster: 1 control plane and 2 workers, with Calico as the CNI (needed to enforce NetworkPolicies).
- Traefik installed with Helm as the Ingress controller, exposed through a NodePort mapped to `localhost:80`.

**Workloads**

- Frontend and backend Deployments with liveness and readiness probes, plus CPU and memory requests and limits.
- PostgreSQL as a StatefulSet with a persistent volume, configured through a ConfigMap and a Secret.
- OpenBao (open-source fork of Vault) installed with Helm in its own namespace, in standalone mode with persistent storage and an audit log.

**Security**

- No secrets in Git: real Secrets are ignored, and only templates with placeholder values are committed.
- **Secrets manager (OpenBao)** for the backend's signing key:
  - stored encrypted on disk, never in etcd (Kubernetes Secrets are only base64-encoded there);
  - the backend authenticates with its own ServiceAccount: a projected JWT whose audience is `openbao`, so the API server refuses it and OpenBao accepts it only for the `backend` role;
  - the role gives a 1-hour token with a read-only policy on one path (least privilege, tested: other paths, writes and policy changes are refused);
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
- Default-deny NetworkPolicies for ingress **and** egress, plus one policy per allowed flow: Traefik → frontend/backend, backend → PostgreSQL, backend → CoreDNS, backend → OpenBao. No pod can reach the Internet.
- RBAC: example Roles and a RoleBinding for a ServiceAccount, following least privilege.
- Repository scanned with gitleaks before publishing.

## CI pipeline

Every pull request runs 5 jobs in GitHub Actions ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)). The `main` branch is protected by a ruleset: no direct push, no force push, and a PR can only be merged (squash) when all 5 jobs pass.

```mermaid
flowchart LR
  PR[Pull request] --> B[backend<br/>flake8 + tests on PostgreSQL]
  PR --> F[frontend<br/>ESLint + Vitest + build]
  PR --> Z[zizmor<br/>workflow security]
  PR --> K[kubeconform<br/>manifest schemas]
  PR --> D[kind<br/>server-side dry-run + PSA]
  B & F & Z & K & D --> M[merge to main]
```

| Job                               | Checks                                                                                         |
| --------------------------------- | ---------------------------------------------------------------------------------------------- |
| backend                           | flake8, Django tests against a PostgreSQL 16 service container                                 |
| frontend                          | ESLint, Vitest, production build                                                               |
| zizmor                            | security audit of the workflow itself (pedantic), results in Code scanning                     |
| manifests (kubeconform)           | every manifest is valid against the Kubernetes 1.34 schemas, strict mode                       |
| manifests (kind + server dry-run) | a throwaway kind cluster accepts every manifest, including Pod Security Admission `restricted` |

Pipeline hardening:

- every action pinned by commit SHA, the PostgreSQL and kubeconform images by digest, the kind binary checked by SHA-256
- `GITHUB_TOKEN` read-only by default, `persist-credentials: false` on checkout
- repository settings: SHA pinning required, actions allowlist, approval for fork PRs
- concurrency group: a new push cancels the previous run of the same PR

## Repository structure

```text
backend/          Django REST API and its Dockerfile
frontend/         React (Vite) app served by nginx, and its Dockerfile
kind/             kind cluster config and Calico custom resources
k8s/
  namespace.yaml  the devsecops namespace, with its Pod Security labels
  app/            backend and frontend Deployments and Services
  database/       PostgreSQL StatefulSet, Service and ConfigMap
  network/        Ingress, default-deny and allow NetworkPolicies
  rbac/           ServiceAccounts, Roles and RoleBindings
  traefik/        Helm values for Traefik
  openbao/        OpenBao namespace, Helm values, configure.sh (policies, auth, role) and unseal.ps1
  examples/       Secret templates with placeholder values (never apply them as they are)
  tests/          netpol-test: a restricted test pod to check what the NetworkPolicies block
docs/
  learning-log.md my learning log: commands, problems met and how I fixed them
```

## Quick start

This is the chain I followed on my machine (Windows, PowerShell). Run every command from the repository root.

**Requirements:** Docker Desktop (with its built-in Kubernetes disabled, since it takes port 80), kind, kubectl and Helm.

### 1. Cluster and network (folder `kind/`)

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

### 2. Ingress controller (folder `k8s/traefik/`)

```powershell
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm install traefik traefik/traefik --namespace traefik --create-namespace -f k8s/traefik/values.yaml
```

### 3. Images (folders `frontend/` and `backend/`)

The images are built locally and copied into the kind nodes, so no registry is needed yet.

The movie data is not in Git. Download `tmdb_5000_movies.csv` from the [TMDB 5000 Movie Dataset](https://www.kaggle.com/datasets/tmdb/tmdb-movie-metadata) and save it as `backend/movies.csv` before building the backend image.

```powershell
# Frontend: the API URL is baked in at build time (default /api, relative, so Traefik routes it)
# Runs as non-root nginx (UID 101) on port 8080
docker build -t frontend:0.3.1 frontend
kind load docker-image frontend:0.3.1 --name cka

# Backend: built without secrets, runs as UID 10001
docker build -t backend:0.3.0 backend
kind load docker-image backend:0.3.0 --name cka
```

### 4. Namespace and ServiceAccounts (`k8s/namespace.yaml`, `k8s/rbac/`)

```powershell
kubectl apply -f k8s/namespace.yaml                # devsecops, Pod Security "restricted" enforced
kubectl apply -f k8s/rbac -n devsecops             # one ServiceAccount per app (no token), example Roles
```

Every following command uses `-n devsecops`.

### 5. Database password (never committed)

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
- The database password is still a Kubernetes Secret: moving it to OpenBao is the next step (see the roadmap). The backend's key is created by OpenBao itself in step 7.

### 6. Database (folder `k8s/database/`)

```powershell
kubectl apply -f k8s/database -n devsecops
kubectl rollout status statefulset/postgres-deployment -n devsecops
```

### 7. OpenBao (folder `k8s/openbao/`)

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

**Unseal** (2 of the 3 keys), then **configure** (KV engine, policy, Kubernetes auth, role, and a random `SECRET_KEY` generated inside OpenBao):

```powershell
powershell -ExecutionPolicy Bypass -File k8s\openbao\unseal.ps1     # -InitFile <path> if init.json is elsewhere

$env:BAO_TOKEN = (Get-Content "$HOME\Desktop\openbao-lab\init.json" -Raw | ConvertFrom-Json).root_token
& "C:\Program Files\Git\bin\bash.exe" k8s/openbao/configure.sh
Remove-Item Env:BAO_TOKEN
```

Things to know:

- OpenBao starts **sealed** after every restart (PC, Docker Desktop, pod): run `unseal.ps1` again. It does nothing if OpenBao is already unsealed, and restarts the backend if it was waiting for its key.
- The Helm 4 + injector combination: `helm upgrade` on this release fails with a conflict on the webhook's `caBundle` (the injector writes its own CA there). Use `--force-conflicts`, then `kubectl rollout restart deployment/openbao-agent-injector -n openbao`.
- The StatefulSet uses `OnDelete`: after an upgrade, delete `openbao-0` yourself, then unseal.

### 8. Application (folder `k8s/app/`)

```powershell
kubectl apply -f k8s/app -n devsecops
kubectl rollout status deployment/backend-deployment -n devsecops   # 2/2: backend + OpenBao Agent
kubectl rollout status deployment/frontend-deployment -n devsecops

# Create the tables, then import the movies
kubectl exec -n devsecops deployment/backend-deployment -c backend -- python manage.py migrate
kubectl exec -n devsecops deployment/backend-deployment -c backend -- python manage.py import_movies --csv /app/movies.csv
```

### 9. Network (folder `k8s/network/`)

```powershell
kubectl apply -f k8s/network -n devsecops   # Ingress + default-deny + allowed flows
```

Open http://localhost: Traefik sends `/api` to the backend and everything else to the frontend.

**Never run `kubectl apply -f k8s/examples`**: it would replace your real Secret with `change-me`.

### 10. Check what is blocked (optional)

```powershell
kubectl apply -f k8s/tests/netpol-test.yaml -n devsecops
kubectl exec -n devsecops netpol-test -- nc -zv -w 2 postgres-service 5432   # bad address: no DNS for this pod
kubectl exec -n devsecops netpol-test -- wget -qO- -T 3 http://example.com    # bad address: no egress
kubectl run psa-test --image=nginx -n devsecops                              # Forbidden: Pod Security "restricted"
kubectl delete pod netpol-test -n devsecops
```

## Lab vs production

This is a single-person lab on a laptop. What I would do differently in production:

|                      | This lab                                         | Production                                                                   |
| -------------------- | ------------------------------------------------ | ---------------------------------------------------------------------------- |
| Unseal keys          | 3 shares, 2 needed, in one file outside the repo | shares split between different people, or encrypted per person (`-pgp-keys`) |
| Unsealing            | by hand after each restart (`unseal.ps1`)        | auto-unseal with a cloud KMS or an HSM                                       |
| Root token           | kept for re-running `configure.sh`               | used for the first setup, then revoked                                       |
| OpenBao servers      | 1 (standalone)                                   | 3+ with Raft (HA)                                                            |
| TLS                  | disabled on the OpenBao listener                 | TLS everywhere                                                               |
| Injector certificate | self-generated (hence the Helm conflict)         | cert-manager                                                                 |
| Backups              | not yet                                          | scheduled snapshots stored outside the cluster                               |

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
  - [ ] database password from OpenBao, then dynamic database credentials
- [x] v0.3: CI with GitHub Actions (tests, build, manifest validation)
- [ ] v0.4: supply chain security (gitleaks, Semgrep, Trivy, images on GHCR, SBOM, Cosign signatures)
- [ ] v0.5: Helm chart and GitOps with Argo CD
- [ ] v0.6: observability (Prometheus, Grafana, Loki)
- [ ] v0.7: policy and runtime security (Kyverno, Falco)
- [ ] v1.0: isolated tenants and tested backups

## Learning log

Everything I did, the commands I typed and the problems I debugged (for example a Calico token expiry that blocked pod deletion) are in [docs/learning-log.md](docs/learning-log.md).
