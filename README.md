# Movie Catalog on Kubernetes (DevSecOps practice)

A movie catalog web app (React, Django REST, PostgreSQL) deployed on a local Kubernetes cluster, used to practice Kubernetes, security and DevSecOps step by step.

> Originally a school project. I rebuilt its containerization and Kubernetes deployment from scratch to practice DevSecOps.

## Architecture

```text
Browser ── http://localhost ──► kind node :30080 ──► Traefik (Ingress)
                                                     ├── /api ──► backend-service :8000 ──► Django (Gunicorn)
                                                     │                                        │
                                                     │                                        ▼
                                                     │                          postgres-service :5432 ──► PostgreSQL (StatefulSet + PVC)
                                                     └── /    ──► frontend-service :80  ──► React (nginx)
```

## What is implemented

**Cluster**
- kind cluster: 1 control plane and 2 workers, with Calico as the CNI (needed to enforce NetworkPolicies).
- Traefik installed with Helm as the Ingress controller, exposed through a NodePort mapped to `localhost:80`.

**Workloads**
- Frontend and backend Deployments with liveness and readiness probes, plus CPU and memory requests and limits.
- PostgreSQL as a StatefulSet with a persistent volume, configured through a ConfigMap and a Secret.

**Security**
- No secrets in Git: real Secrets are ignored, and only templates with placeholder values are committed.
- The backend refuses to start without a real `SECRET_KEY` and database password (fail closed), and the image is built without secrets.
- Backend container: non-root user (UID 10001), read-only root filesystem, no privilege escalation.
- NetworkPolicies: only Traefik can reach the frontend and backend, and only the backend can reach PostgreSQL.
- RBAC: example Roles and a RoleBinding for a ServiceAccount, following least privilege.
- Repository scanned with gitleaks before publishing.

## Repository structure

```text
backend/          Django REST API and its Dockerfile
frontend/         React (Vite) app served by nginx, and its Dockerfile
kind/             kind cluster config and Calico custom resources
k8s/
  app/            backend and frontend Deployments and Services
  database/       PostgreSQL StatefulSet, Service and ConfigMap
  network/        Ingress and NetworkPolicies
  rbac/           Roles and RoleBindings
  traefik/        Helm values for Traefik
  examples/       Secret templates with placeholder values (never apply them as they are)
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
# Frontend: the API URL is baked in at build time; /api is relative, so Traefik routes it
docker build --build-arg VITE_API_URL=/api -t frontend:0.2.0 frontend
kind load docker-image frontend:0.2.0 --name cka

# Backend: built without secrets, runs as UID 10001
docker build -t backend:0.2.0 backend
kind load docker-image backend:0.2.0 --name cka
```

### 4. Secrets (never committed)

The real Secrets are not in this repository. `k8s/examples/` only shows their shape with `change-me` values, and the backend refuses to start with `change-me`. **Generate your own values** and create the Secrets directly in the cluster:

```powershell
# Generate two random values (48 random bytes each, from a cryptographic generator)
$bytes = New-Object byte[] 48; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$dbPassword = [Convert]::ToBase64String($bytes)
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$secretKey = [Convert]::ToBase64String($bytes)

# One Secret per consumer: PostgreSQL and the backend each get only what they need
kubectl create secret generic postgres-secret --from-literal=POSTGRES_PASSWORD=$dbPassword
kubectl create secret generic backend-secret --from-literal=SECRET_KEY=$secretKey

# Remove the values from the shell session
Remove-Variable bytes, dbPassword, secretKey
```

Things to know:
- `POSTGRES_PASSWORD` is only used when the database volume is created for the first time. To change it later, you also need `ALTER USER postgres PASSWORD '...'` inside PostgreSQL.
- Creating Secrets from the command line keeps the values out of files, so they can't be committed by mistake. Sealed Secrets are planned for v0.2.

### 5. Database (folder `k8s/database/`)

```powershell
kubectl apply -f k8s/database
kubectl rollout status statefulset/postgres-deployment
```

### 6. Application (folder `k8s/app/`)

```powershell
kubectl apply -f k8s/app
kubectl rollout status deployment/backend-deployment
kubectl rollout status deployment/frontend-deployment

# Create the tables, then import the movies
kubectl exec deployment/backend-deployment -- python manage.py migrate
kubectl exec deployment/backend-deployment -- python manage.py import_movies --csv /app/movies.csv
```

### 7. Network and RBAC (folders `k8s/network/` and `k8s/rbac/`)

```powershell
kubectl apply -f k8s/network   # Ingress + NetworkPolicies
kubectl apply -f k8s/rbac      # example Roles and RoleBinding
```

Open http://localhost: Traefik sends `/api` to the backend and everything else to the frontend.

**Never run `kubectl apply -f k8s/examples`**: it would replace your real Secrets with `change-me`.

## Roadmap

- [x] v0.0: app running on kind with Ingress, NetworkPolicies and basic RBAC; secrets removed from Git
- [ ] v0.1: tested quick start on a fresh cluster, first public release
- [ ] v0.2: hardening (Sealed Secrets, default-deny NetworkPolicies, Pod Security Admission, non-root frontend, one ServiceAccount per app)
- [ ] v0.3: CI with GitHub Actions (tests, build, manifest validation)
- [ ] v0.4: supply chain security (gitleaks, Semgrep, Trivy, images on GHCR, SBOM, Cosign signatures)
- [ ] v0.5: Helm chart and GitOps with Argo CD
- [ ] v0.6: observability (Prometheus, Grafana, Loki)
- [ ] v0.7: policy and runtime security (Kyverno, Falco)
- [ ] v1.0: isolated tenants and tested backups

## Learning log

Everything I did, the commands I typed and the problems I debugged (for example a Calico token expiry that blocked pod deletion) are in [docs/learning-log.md](docs/learning-log.md).
