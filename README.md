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
