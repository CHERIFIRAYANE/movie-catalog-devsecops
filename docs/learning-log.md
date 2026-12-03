# RAYANE — Kubernetes learning log

My notes while containerizing and orchestrating the Movie Catalog app (React/Vite
frontend, Django REST backend, PostgreSQL) on Kubernetes, by hand.

## Contents

1. [My setup](#1-my-setup)
2. [Frontend: container and Deployment](#2-frontend-container-and-deployment)
3. [Liveness and readiness probes](#3-liveness-and-readiness-probes)
4. [Rolling updates and rollback](#4-rolling-updates-and-rollback)
5. [Backend: security context and logs](#5-backend-security-context-and-logs)
6. [PostgreSQL: StatefulSet, Secret and ConfigMap](#6-postgresql-statefulset-secret-and-configmap)
7. [Testing the app end to end](#7-testing-the-app-end-to-end)
8. [Ingress with Traefik](#8-ingress-with-traefik)
9. [NetworkPolicies with Calico](#9-networkpolicies-with-calico)
10. [RBAC](#10-rbac)
11. [Accessing and debugging nodes](#11-accessing-and-debugging-nodes)
12. [Troubleshooting log](#12-troubleshooting-log)
13. [Resource reference: commands and YAML from my project](#13-resource-reference-commands-and-yaml-from-my-project)
14. [kubectl cheat sheet](#14-kubectl-cheat-sheet)
15. [Glossary](#15-glossary)
16. [Installation guides: kind, Calico, Traefik](#16-installation-guides-kind-calico-traefik)
17. [Authentication: certificates, the CA and tokens](#17-authentication-certificates-the-ca-and-tokens)
18. [Hardening: namespace, ServiceAccounts, Pod Security and NetworkPolicies](#18-hardening-namespace-serviceaccounts-pod-security-and-networkpolicies)

---

## 1. My setup

- **kind** cluster called `cka`: 1 control plane + 2 workers (`cka-worker`, `cka-worker2`).
  In kind, each node is a Docker container.
- **Calico** is the CNI. The default kind CNI is disabled in `kind/kind-config.yaml`,
  then Calico is installed with its custom resources (namespace `calico-system`).
- `kind-config.yaml` maps my PC's port 80 to port 30080 on the nodes.
- **Docker Desktop's built-in Kubernetes must stay disabled.** It takes host port 80
  and once broke my control plane (see [problem 3](#p3)).
- Check I'm talking to the right cluster: `kubectl config current-context` → `kind-cka`.
- Manifests are in `k8s/`.

> PowerShell tip: `>` writes files in UTF-16. Use `| Out-File -Encoding utf8 file.yaml`.

---

## 2. Frontend: container and Deployment

### Containerization (multi-stage build)

1. First stage: build the React application (`npm ci`, `npm run build`).
2. Second stage: an nginx image. Copy the nginx configuration into nginx's default
   config folder.
3. Copy the built files from the first stage and serve them from the nginx folder.

Build and test the image:

```powershell
docker build -t frontend:0.1.0 .
docker run --name frontend-test -p 8060:80 frontend:0.1.0
```

`docker run` creates a container called `frontend-test` from the image `frontend:0.1.0`
and forwards my PC's port 8060 to port 80 in the container.

> Vite bakes `VITE_API_URL` into the JavaScript **at build time**. Changing it means
> rebuilding the image: `docker build --build-arg VITE_API_URL=/api -t frontend:0.2.0 .`

### Loading the image into kind

The kind nodes don't see my local Docker images, so I load them:

```powershell
kind load docker-image frontend:0.2.0 --name cka
```

### Deployment

1. Generate a Deployment template:

   ```powershell
   kubectl create deployment frontend-deployment --image=frontend:0.1.0 --replicas=2 --dry-run=client -o yaml | Out-File -Encoding utf8 k8s\frontend-deployment.yaml
   ```

   Rules: check the YAML file (matching labels, resources requests and limits,
   container port), and add a Service so the pods get a stable DNS name.

2. Create a Service (`kind: Service`, type `ClusterIP`, `NodePort` or `LoadBalancer`).
   Its selector must match the labels of the pods defined in the Deployment's template.

3. Validate, then deploy:

   ```powershell
   kubectl apply --dry-run=client -f frontend-deployment.yaml   # checks the YAML locally
   kubectl apply --dry-run=server -f frontend-deployment.yaml   # the API server validates it, nothing is saved
   kubectl apply -f frontend-deployment.yaml
   ```

4. Check the pods:

   ```powershell
   kubectl get pods -A        # all namespaces
   kubectl get pods
   kubectl rollout status deployment/frontend-deployment
   kubectl describe pod <pod-name>   # to debug: look at the Events
   ```

If I update the YAML manifest, I just apply it again. Kubernetes handles the rollout of
the new version.

---

## 3. Liveness and readiness probes

| Probe     | Question                          | If it fails                                                  |
| --------- | --------------------------------- | ------------------------------------------------------------ |
| Liveness  | Is the container alive?           | The **container** restarts (the pod stays).                  |
| Readiness | Is it ready to receive traffic?   | The pod is removed from the Service endpoints (`READY 0/1`). |

**Liveness:** we ping the `/health` API to check on the container. If it's not alive,
the *container* restarts, but the *pod* keeps existing. The check is done by the
**kubelet on the node**, not by the control plane.

**Readiness:** a more complete check: is my DB connected, is my cache ready? If it
fails, a simple container restart wouldn't fix it. The pod is still created and the
container still runs, but the kubelet reports the pod as not ready, so it is removed
from the Service endpoints and gets no traffic until the check passes.

In my project:
- Backend: HTTP probes on `/api/health/` (with the header `Host: backend`, see
  `ALLOWED_HOSTS`).
- Frontend: HTTP probes on `/healthz`, port 80 (nginx returns `200 ok`).
- PostgreSQL: readiness with a command, `pg_isready`.

---

## 4. Rolling updates and rollback

```powershell
kubectl rollout status deployment/backend-deployment    # follow a rollout
kubectl rollout history deployment/backend-deployment   # list the revisions
kubectl rollout undo deployment/backend-deployment      # go back to the previous one
kubectl rollout restart deployment/backend-deployment   # recreate the pods
```

With the `RollingUpdate` strategy, the old pod keeps serving until the new one is ready.

---

## 5. Backend: security context and logs

### Running as non-root with a numerical UID

I configured the container to run as non-root, to protect against privilege
escalation. The problem: the backend image used a non-numerical user `app:app`, and
Kubernetes (`runAsNonRoot`) can't verify that a name is not root.

Solution: give the user a numerical UID and GID in the Dockerfile:

```dockerfile
&& groupadd --system --gid 10001 app \
&& useradd --system \
   --uid 10001 \
   --gid 10001 \
   --home-dir /app \
   --shell /usr/sbin/nologin \
   app
```

```powershell
docker image inspect backend:0.1.0 --format "{{.Config.User}}"   # result: app:app (not UID:GID)
docker build -t backend:0.1.2 .                                   # after editing to 10001:10001
docker image inspect backend:0.1.2 --format "{{.Config.User}}"   # result: 10001:10001
```

### CrashLoopBackOff: read-only filesystem

Steps to debug:

1. `kubectl get pods -o wide` → pod not ready.
2. `kubectl describe pod <name>` → liveness and readiness both failed:
   `Last State: Terminated, Reason: Error, Exit Code: 255`.
3. `kubectl logs <name> --previous` → the reason:
   `FileNotFoundError: [Errno 2] No usable temporary directory found in ['/tmp', '/var/tmp', '/usr/tmp', '/app']`

**Cause:** the security context sets `readOnlyRootFilesystem: true`, but Gunicorn
writes temporary files in `/tmp`.

**Solution:** declare an `emptyDir` volume called `tmp` at the pod `spec` level, and
mount it at `/tmp` in the backend container with a `volumeMount`. The container can
write its temporary files there, and they are deleted automatically with the pod.

### Logging and checking logs

- `kubectl logs <pod>` : logs actuels ;
- `kubectl logs <pod> --previous` : logs du conteneur précédent, uniquement après un redémarrage ;
- `kubectl logs <pod> --tail 20` : the last 20 lines *ever written*, so old errors stay
  visible after a fix ;
- `kubectl logs <pod> --since=1m` or `-f` : only current activity.

---

## 6. PostgreSQL: StatefulSet, Secret and ConfigMap

### Why a StatefulSet

A database needs a stable name and its own disk that survives restarts:

- **StatefulSet:** pods get stable names (`postgres-deployment-0`).
- **`volumeClaimTemplates`:** each pod gets its own PVC (1Gi, `ReadWriteOnce`), created
  by the `local-path` provisioner on the node.
- **Headless Service** (`clusterIP: None`): gives a DNS name to each pod. The
  StatefulSet's `serviceName` points to it.
- **`PGDATA`:** tells PostgreSQL where to put its data. It's a subfolder of the mounted
  volume (`/var/lib/postgresql/data/...`), because Postgres refuses a non-empty folder.

### Environment variables: Secret and ConfigMap

The backend (client) and PostgreSQL (server) need the same information under
different variable names:

| Value    | PostgreSQL pod      | Backend pod         | Stored in |
| -------- | ------------------- | ------------------- | --------- |
| Database | `POSTGRES_DB`       | `DATABASE_NAME`     | ConfigMap |
| User     | `POSTGRES_USER`     | `DATABASE_USER`     | ConfigMap |
| Password | `POSTGRES_PASSWORD` | `DATABASE_PASSWORD` | Secret    |
| Host     | -                   | `DATABASE_HOST`     | ConfigMap |
| Port     | -                   | `DATABASE_PORT`     | ConfigMap |

Host and port are only for the backend (the client). It finds the database through
the Service name `postgres-service` on port 5432.

To avoid storing the password twice, I create **one** Secret and **one** ConfigMap and
read them in two ways:

- **`envFrom`** (PostgreSQL): imports every key as an environment variable, with the
  same name as the key (`configMapRef`, `secretRef`).
- **`env` + `valueFrom`** (backend): picks one key from the Secret or the ConfigMap and
  gives it the name Django expects (`configMapKeyRef`, `secretKeyRef`).

### Steps I followed

Order: Secret → ConfigMap → headless Service → StatefulSet → backend env vars → migrate.

1. Create the Secret:

   ```powershell
   kubectl create secret generic postgres-secret --from-literal=POSTGRES_PASSWORD=<password> --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-secret.yaml
   ```

   > Never commit `postgres-secret.yaml`: the value is only base64, not encrypted.

2. Create the ConfigMap:

   ```powershell
   kubectl create configmap postgres-config --from-literal=POSTGRES_DB=movie_db --from-literal=POSTGRES_USER=postgres --from-literal=POSTGRES_HOST=postgres-service --from-literal=POSTGRES_PORT=5432 --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-config.yaml
   ```

3. Apply them (dry run first), and check the keys and values:

   ```powershell
   kubectl apply --dry-run=server -f postgres-secret.yaml
   kubectl apply --dry-run=server -f postgres-config.yaml
   kubectl apply -f postgres-secret.yaml
   kubectl apply -f postgres-config.yaml
   kubectl get cm -o wide
   kubectl get secrets -o wide
   ```

4. Headless Service and StatefulSet:

   ```powershell
   kubectl create service clusterip postgres-service --tcp=5432:5432 --clusterip=None --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-service.yaml
   kubectl apply -f postgres-service.yaml
   kubectl apply -f postgres-sql.yaml
   ```

   In `postgres-sql.yaml`: `envFrom` for the ConfigMap and Secret, plus `PGDATA`.

5. Declare the backend env variables with `env` + `valueFrom`.

6. Apply, then check the rollout and the events of both:

   ```powershell
   kubectl get pods -o wide
   kubectl get pods -w                     # watch changes live
   kubectl describe pod <backend or postgres pod>
   kubectl rollout status deployment/backend-deployment
   kubectl rollout status statefulset/postgres-deployment
   kubectl get sts -o wide                 # sts = statefulsets
   kubectl get pvc
   kubectl logs pod/<name> --since=1m
   ```

7. Create the tables and load the data:

   ```powershell
   kubectl exec deployment/backend-deployment -- python manage.py migrate
   kubectl exec deployment/backend-deployment -- python manage.py import_movies --csv /app/movies.csv
   kubectl exec -it postgres-deployment-0 -- psql -U postgres -d movie_db
   ```

> `POSTGRES_*` variables only apply the **first time** the volume is initialised.
> Deleting a StatefulSet does **not** delete its PVC.

---

## 7. Testing the app end to end

### From inside the cluster (temporary test pods)

```powershell
kubectl run dns-test --rm -it --image=busybox:1.36 --restart=Never -- nslookup postgres-service
kubectl run curl-test --rm -it --image=curlimages/curl --restart=Never -- curl -s -i http://backend-service:8000/api/health/
```

`--rm` deletes the pod when the command ends, `-it` shows me the output,
`--restart=Never` creates a simple Pod instead of a Deployment.

### From my PC (port-forward)

```powershell
kubectl port-forward service/backend-service 8000:8000
kubectl port-forward service/frontend-service 18080:80
```

Opens a tunnel from my PC's port to the Service, as long as the command runs.

### Difference between CORS origin and ALLOWED_HOSTS

```
Page loaded from:  http://localhost:18080  -> Origin: http://localhost:18080  (checked by CORS)
API call sent to:  http://localhost:8000   -> Host:   localhost:8000          (checked by ALLOWED_HOSTS)
```

A request from the client to the server contains both headers, so it's checked by CORS
*and* by the allowed hosts list.

| | `ALLOWED_HOSTS` | CORS (`CORS_ALLOWED_ORIGINS`) |
| --- | --- | --- |
| Checks | the `Host` header: the name the client used to reach the backend (destination) | the `Origin` header: the site the page came from (source) |
| Enforced by | Django, on the server | the browser |
| Error | `DisallowedHost`, HTTP 400 | "blocked by CORS policy" in the browser console |
| In my project | env var in `backend-deployment.yaml`, **no spaces after commas** | hardcoded list in `settings.py` |

---

## 8. Ingress with Traefik

### Ingress vs Ingress controller vs IngressClass

- **Ingress:** a Kubernetes object with routing rules (`/api` → backend, `/` → frontend).
  On its own it does nothing.
- **Ingress controller:** the program that reads the Ingress rules and routes the HTTP
  requests (Traefik here). ingress-nginx was retired in March 2026, so I chose Traefik.
- **IngressClass:** links an Ingress to a controller (`ingressClassName: traefik`).

### Calico vs. Traefik

Traefik is **not an alternative to Calico**. They work at different networking layers,
and I use both.

| Feature           | Calico                                                                                               | Traefik (or any Ingress Controller)                                                        |
| ----------------- | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| **Job**           | Pod networking (CNI): gives pods IPs, enables pod-to-pod communication, and enforces NetworkPolicies | HTTP routing: reads Ingress rules and forwards requests to Services based on host and path |
| **Network Layer** | Layers 3 and 4 (IP and ports)                                                                        | Layer 7 (HTTP requests)                                                                    |
| **Runs as**       | `calico-node` DaemonSet on every node                                                                | Deployment of pods                                                                         |
| **Installed**     | in `calico-system`                                                                                   | with Helm, in its own namespace `traefik`                                                  |

Traefik's pods are ordinary pods, so they get their networking from Calico, like my
frontend and backend.

- **Calico** moves network packets between pods (and handles the routing between nodes).
- **Traefik** inspects HTTP requests and decides which Service should receive them
  (routing HTTP requests from outside to the right service in the cluster).

### Installing Traefik with Helm

Helm is a package manager for Kubernetes. A **chart** is a package of manifests, a
**release** is one installation of a chart.

```powershell
helm repo add traefik https://traefik.github.io/charts   # register the chart source (on my PC, not in the project)
helm repo update                                         # refresh the list of charts
helm show values traefik/traefik                         # every setting with its default (reference, don't commit it)
helm install traefik traefik/traefik --namespace traefik --create-namespace -f k8s/traefik-values.yaml --dry-run
helm install traefik traefik/traefik --namespace traefik --create-namespace -f k8s/traefik-values.yaml
helm list -n traefik
helm get values traefik -n traefik                       # the values I overrode
```

My `k8s/traefik-values.yaml`:

```yaml
service:
  spec:
    type: NodePort      # careful: it's service.spec.type in this chart, not service.type
ports:
  web:
    nodePort: 30080     # the port that kind maps from my PC's port 80
```

**Why NodePort?** kind forwards my PC's port 80 to port 30080 on the nodes. So the
Traefik Service must open that same port 30080 on every node. That's the door from
outside into the cluster.

### The Ingress object (`k8s/ingress.yaml`)

```powershell
kubectl get ingressclass      # → traefik
kubectl create ingress movie-ingress --class=traefik --rule="/api*=backend-service:8000" --rule="/*=frontend-service:80" --dry-run=client -o yaml
kubectl apply -f ingress.yaml
```

```yaml
spec:
  ingressClassName: traefik
  rules:
  - http:
      paths:
      - path: /api
        pathType: Prefix
        backend:
          service: { name: backend-service, port: { number: 8000 } }
      - path: /
        pathType: Prefix
        backend:
          service: { name: frontend-service, port: { number: 80 } }
```

Then I rebuilt the frontend with `VITE_API_URL=/api` (a relative URL), so the browser
calls the same address and Traefik routes `/api` to the backend.

### The full chain

Before the Ingress existed, `curl http://localhost/` returned **404**: Traefik was
reachable but had no matching route. That proved the chain up to Traefik worked.

```
browser → localhost:80
  → kind port mapping (kind-config.yaml)
  → node :30080 (NodePort of Traefik's Service)
  → Traefik Service :80
  → Traefik pod :8000, which reads the Ingress rules
       /api → backend-service:8000 → postgres-service:5432 → PostgreSQL (PVC)
       /    → frontend-service:80
```

Important:
- The NodePort belongs to **Traefik's** Service. `frontend-service` and
  `backend-service` stay internal (`ClusterIP`).
- The frontend pod **does not** call the backend. The React code runs in the user's
  **browser**. The browser calls `/api`, Traefik sends it to the backend. The frontend
  pod only serves static files.

---

## 9. NetworkPolicies with Calico

### Concepts

- By default, every pod can talk to every pod.
- A NetworkPolicy is an **allow-list**. As soon as a pod is selected by a policy,
  everything not explicitly allowed is denied (for the direction in `policyTypes`).
- Policies add up: there are no "deny" rules.
- Kubernetes stores the policy, but the **CNI (Calico) enforces it**. Without a CNI that
  supports policies, they are ignored.
- A policy selects **pods by labels**, never Services or Deployments. So `ports` is the
  port of the pod (8000), not of the Service.
- There is **no `kubectl create networkpolicy`**: I write the YAML by hand. Help:
  `kubectl explain networkpolicy.spec.ingress.from`.

### Labels and selectors

Labels are free-form `key: value` pairs. `app` is only a convention, not a special key.
A selector matches only if the **key and the value** are both identical.

To allow Traefik to reach the backend, I need Traefik's labels. Traefik lives in the
`traefik` namespace:

```powershell
kubectl get deployment -o wide -n traefik
# SELECTOR: app.kubernetes.io/instance=traefik-traefik,app.kubernetes.io/name=traefik
kubectl get ns traefik --show-labels
# LABELS: kubernetes.io/metadata.name=traefik,name=traefik
kubectl get pods --show-labels
```

So `app: traefik` does not match Traefik's pods. The key is `app.kubernetes.io/name`.

### The skeleton

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: <policy-name>
spec:
  podSelector:          # WHO is protected
    matchLabels:
      app: <label>
  policyTypes:
    - Ingress           # we only control incoming traffic
  ingress:
    - from:             # WHO may connect (the source)
        - <selector>
      ports:            # on WHICH port of the protected pod (the destination)
        - protocol: TCP
          port: <number>
```

Read it as a sentence: "pods matching `podSelector` accept traffic `from` these
sources, on these `ports`".

### `from`: AND vs OR

A `podSelector` in `from:` only looks in the policy's **own namespace**. Traefik is in
`traefik`, so I add a `namespaceSelector` **in the same list item** (no dash = AND):

```yaml
    - from:
        - namespaceSelector:          # in the traefik namespace...
            matchLabels:
              kubernetes.io/metadata.name: traefik
          podSelector:                # ...AND labeled as Traefik
            matchLabels:
              app.kubernetes.io/name: traefik
```

With a dash before `podSelector`, it would be two separate items = **OR** (much wider).

### My three policies (namespace `default`, where the pods are)

| File | Protects | Allows from | Port |
| --- | --- | --- | --- |
| `postgres-ingress.yaml` | `app: postgres` | pods `app: backend-deployment` (same namespace) | 5432 |
| `backend-ingress.yaml` | `app: backend-deployment` | Traefik pods in namespace `traefik` | 8000 |
| `frontend-ingress.yaml` | `app: frontend` | Traefik pods in namespace `traefik` | 80 |

- "postgres accepts traffic from the backend, on 5432."
- "backend accepts traffic from Traefik, on 8000."
- "frontend pods accept traffic from Traefik, on port 80."

```powershell
kubectl apply --dry-run=server -f postgres-ingress.yaml
kubectl apply -f postgres-ingress.yaml
kubectl apply -f backend-ingress.yaml
kubectl apply -f frontend-ingress.yaml
kubectl get networkpolicy -o wide          # short name: netpol
kubectl describe networkpolicy postgres-network-policy
```

### Testing a policy

A test pod has no labels, so it must be **blocked**:

```powershell
kubectl run np-test --rm -it --image=postgres:16 --restart=Never -- pg_isready -h postgres-service -p 5432 -t 3
kubectl run np-test --rm -it --image=curlimages/curl --restart=Never -- curl -s -m 3 -o /dev/null -w "%{http_code}" http://backend-service:8000/api/health/
```

- `-m 3`: give up after 3 seconds. `-o /dev/null`: hide the body. `-w "%{http_code}"`:
  print only the status code.
- `000` = connection blocked ✅. `200` = it went through.
- Then check the allowed path still works: pods `1/1 Ready`, app loads at
  `http://localhost/`.

> A wrong selector is still valid YAML: it just selects nothing and blocks Traefik.
> Always test after applying.

---

## 10. RBAC

### The concept

RBAC answers: **who** can do **what** on **which resources**, and **where**.

1. **Identity (subject):** `User`, `Group` or `ServiceAccount`.
   - Users and groups don't exist as Kubernetes objects. They come from certificates
     (or an external identity provider). My admin certificate from kubeadm is in the
     group `kubeadm:cluster-admins`, bound to `cluster-admin`.
   - A ServiceAccount is a Kubernetes object, used by **pods** (programs).
2. **Role / ClusterRole:** a list of permissions: `apiGroups` + `resources` + `verbs`
   (`get`, `list`, `watch`, `create`, `update`, `patch`, `delete`).
   - A **Role** lives in one namespace.
   - A **ClusterRole** is general: it can be reused in many namespaces, or for
     cluster-wide resources (nodes, namespaces).
3. **RoleBinding / ClusterRoleBinding:** connects a role to subjects.
   - **The scope comes from the binding.** A RoleBinding gives the permissions only in
     its own namespace, even if it points to a ClusterRole.
   - A ClusterRoleBinding gives them in the whole cluster.

Rules:
- Permissions only **add up**. There are no "deny" rules: what isn't allowed is denied.
- Least privilege: give only the verbs and resources that are needed, in the smallest scope.

### What I did

```powershell
kubectl create serviceaccount pod-reader
kubectl create role pod-reader --verb=get,list,watch --resource=pods --dry-run=client -o yaml | Out-File -Encoding utf8 pod-reader-role.yaml
kubectl create rolebinding pod-reader-rolebinding --role=pod-reader --serviceaccount=default:pod-reader --dry-run=client -o yaml | Out-File -Encoding utf8 pod-reader-rolebinding.yaml
kubectl apply -f pod-reader-role.yaml
kubectl apply -f pod-reader-rolebinding.yaml
```

Same for `secret-writer` (`list get watch patch update` on `secrets`).

```powershell
kubectl get roles
kubectl describe role/secret-writer
kubectl get rolebinding
kubectl describe rolebinding/secret-writer-rolebinding
```

ClusterRoles work the same way: `kubectl create clusterrole ...` and
`kubectl create clusterrolebinding ...`.

### Testing permissions with `can-i`

```powershell
kubectl auth can-i '*' '*'                                                     # me (admin) → yes
kubectl auth can-i list pods --as=system:serviceaccount:default:pod-reader      # yes
kubectl auth can-i delete pods --as=system:serviceaccount:default:pod-reader    # no (verb not in the Role)
kubectl auth can-i list secrets --as=system:serviceaccount:default:pod-reader   # no (resource not in the Role)
kubectl auth can-i list pods -n kube-system --as=system:serviceaccount:default:pod-reader   # no (other namespace)
kubectl auth can-i --list --as=system:serviceaccount:default:pod-reader        # everything it can do
```

`--as` makes kubectl pretend to be that identity.

### My mistake: the ServiceAccount name format

```powershell
kubectl auth can-i list secrets --as=system:default:secret-writer
# no
```

The format of a ServiceAccount identity is `system:serviceaccount:<namespace>:<name>`.
I forgot `serviceaccount`, so Kubernetes treated it as an unknown **user** with no
permissions. Correct:

```powershell
kubectl auth can-i list secrets --as=system:serviceaccount:default:secret-writer
# yes
```

> `can-i` says `no` both when the permission is missing **and** when the identity is
> misspelled. Check the `--as` string first.
> Roles are namespaced: always add `-n <namespace>` when testing another namespace.

### Where this leads: multi-tenant SaaS

For a multi-tenant SaaS (several customers on the same platform), the usual models are:
shared database, one schema or database per tenant, one **namespace** per tenant, or one
cluster per tenant. With a namespace per tenant, the isolation comes from the things I
practised: RBAC per namespace, default-deny NetworkPolicies, ResourceQuota, and Pod
Security. In health data (RGPD, HDS), isolation and least privilege are mandatory.

---

## 11. Accessing and debugging nodes

### Opening a shell on a kind node

A kind node is a Docker container, so I use `docker exec`:

```powershell
docker ps --filter name=cka                 # list the node containers
docker exec -it cka-worker bash             # open a shell on the node (exit to leave)
docker exec cka-worker crictl ps            # containers running on that node
docker exec cka-worker crictl images        # images present on that node
```

### The kubelet

The kubelet is the agent on each node. It starts the pods and reports the node's health
to the API server. It's a **systemd service**, not a pod:

```powershell
docker exec cka-worker systemctl status kubelet
docker exec cka-worker journalctl -u kubelet --no-pager -n 30    # last 30 lines of its log
```

On the control plane, the API server, scheduler, controller-manager and etcd are
**static pods**: their manifests are in `/etc/kubernetes/manifests`, started directly by
the kubelet.

### Exercise: node `NotReady` (stop the kubelet)

I pick a worker **without** the postgres pod (`kubectl get pods -o wide`), because the
postgres volume is local to its node and a StatefulSet pod doesn't move by itself.

```powershell
docker exec cka-worker2 systemctl stop kubelet     # break it
kubectl get nodes -w                               # NotReady after ~40 s
kubectl describe node cka-worker2                  # Conditions, Taints, Events
kubectl get pods -o wide                           # pods evicted after ~5 min
docker exec cka-worker2 systemctl status kubelet   # inactive (dead) → root cause
docker exec cka-worker2 journalctl -u kubelet --no-pager -n 20
docker exec cka-worker2 systemctl start kubelet    # fix it
```

What to expect in `describe node`:
- `Conditions`: `Ready` = `Unknown`, "Kubelet stopped posting node status".
- `Taints`: `node.kubernetes.io/unreachable` added automatically.
- `Events`: `NodeNotReady`.
- The containers keep running (containerd is still up). Only the reporting stops.

Debug path for a `NotReady` node: `kubectl describe node` → go on the node → status and
logs of the kubelet (then containerd).

Next variants: stop `containerd`, or break `/var/lib/kubelet/config.yaml` (make a copy first).

---

## 12. Troubleshooting log

General method: `kubectl get` → `kubectl describe` (Events) → `kubectl logs`
(`--previous`) → check the node or the CNI.

### P1. Calico installation
See `kind-config.yaml`: disabled the default CNI, then installed the custom resources
created by the provider to install the Calico CNI.

### P2. `ImagePullBackOff`

```
Warning Failed 84m (x5 over 87m) kubelet Failed to pull image "frontend:0.1.0": failed to pull and unpack image "docker.io/library/frontend:0.1.0"
```

**Cause:** the image only exists in my local Docker, so the node tries Docker Hub.
**Fix:** load the image into the nodes through kind:

```powershell
kind load docker-image frontend:0.1.0 --name cka --nodes cka-worker,cka-worker2
```

### P3. Cluster unreachable after restarting Docker Desktop <a id="p3"></a>

**Symptom:** `Unable to connect to the server: dial tcp 127.0.0.1:12357: connection refused`.
The control-plane container was down, so no `kubectl` command worked.
**Diagnosis:** `docker ps -a --filter name=cka` showed `cka-control-plane` as
`Exited (128)`; the workers were up. `docker inspect cka-control-plane --format "{{.State.Error}}"`
gave a cgroup error (`devices.allow: invalid argument`). Host port 80 (mapped in
kind-config.yaml) was held by Docker Desktop's built-in Kubernetes ingress.
**Fix:** disable Docker Desktop's Kubernetes, restart Docker Desktop, then check that
`kubectl config current-context` is `kind-cka`.
**Note:** I did not verify which of the two (cgroup error or port 80) was the real
blocker. Never `kind delete cluster` for this; it erases the cluster.

### P4. Empty Service endpoints

After each deployment, make sure the Service endpoints aren't **empty**. If they are,
the Service has no pods, so kube-proxy has nothing to DNAT the traffic to.

1. `kubectl get svc -o wide`
2. `kubectl describe svc backend-service` → `Selector: app=backend-service`,
   `Endpoints:` **(empty!)**
3. **Cause:** label mismatch. The Service selector was `app: backend-service`, but the
   pod label was `app: backend-deployment`.
4. Corrected the selector, `kubectl apply -f`, then checked again:
   `Endpoints: 10.1.245.3:8000` (we have an endpoint, wohoooo).

**Lesson:**

```
Service has endpoints    → kube-proxy: ClusterIP → DNAT to a pod IP → CNI delivers
Service has no endpoints → kube-proxy: ClusterIP → REJECT (connection refused)
```

### P5. Probes failing on the backend (`ALLOWED_HOSTS`)

**Symptom:** liveness and readiness couldn't call `/api/health/`.
**Cause:** not CORS: Django's `ALLOWED_HOSTS` rejected the `Host` header of the probe
(`DisallowedHost`, HTTP 400).
**Fix:** `ALLOWED_HOSTS` env var in the backend container, and a `Host: backend` header
in the probes.

### P6. `DisallowedHost` because of spaces

**Symptom:** after allowing `localhost`, requests through the port-forward still failed
with `DisallowedHost`.
**Cause:** `settings.py` does `.split(',')` without removing spaces, so
`"backend, localhost"` gives `" localhost"`, which never matches.
**Fix:** `ALLOWED_HOSTS: "backend,localhost,127.0.0.1,backend-service"` (no spaces).
Then movies were loading!

### P7. CORS blocked on port 8090

**Symptom:** frontend forwarded to port 8090 → the browser blocked the API calls (CORS).
**Cause:** `http://localhost:8090` isn't in `CORS_ALLOWED_ORIGINS` (hardcoded in
`settings.py`).
**Fix:** use a port that is in the list (18080). With the Ingress, the page and the API
have the same origin (`http://localhost`), so CORS isn't involved anymore.

### P8. Manifests saved in UTF-16

**Symptom:** `k8s/*.yaml` files were UTF-16 (grep, git diff and some tools could not read them).
**Cause:** in Windows PowerShell 5.1, `>` writes UTF-16.
**Fix:** use `| Out-File -Encoding utf8 file.yaml` instead of `> file.yaml`.

### P9. Backend `DATABASE_*` env vars

- `configMapRef` under `valueFrom` → `configMapKeyRef`.
- `value: POSTGRES_HOST` → `key: POSTGRES_HOST` (`configMapKeyRef` takes `name` and `key`).
- Typo `key: POSTGRES_PASSWORD8` → `POSTGRES_PASSWORD` (otherwise `CreateContainerConfigError`).

### P10. PVC stuck in `Pending`, pod `Pending` (no events)

**Symptom:** `postgres-deployment-0` was `Pending` with `Node: <none>`.
**Diagnosis:** `kubectl get pvc` → `Pending`. `kubectl describe pvc` showed the
`local-path` provisioner failing: `create process timeout after 120 seconds` (its
helper pod never started on the node). The PV is only created once a pod uses the PVC
(`WaitForFirstConsumer`), so it is normal for it to wait.
**Fix:** after the cluster and Docker were restarted (P3), the provisioner's retry
succeeded: PVC `Bound`, pod `1/1`.
**Note:** the exact cause wasn't confirmed. If it recurs, look at the events of the
helper pod in `local-path-storage` while it is failing.

### P11. Wrong database name (upper case)

**Symptom:** Postgres log: `FATAL: database "movie_db" does not exist` every 10 s.
**Cause:** the ConfigMap had `POSTGRES_DB: MOVIE_DB`. PostgreSQL names are
case-sensitive, so it created `MOVIE_DB`, while the readiness probe
(`pg_isready -d movie_db`) used lower case. (`pg_isready` still counted as ready, so the
pod showed `1/1`.)
**Fix:** set `POSTGRES_DB: movie_db`, delete the StatefulSet **and its PVC**
(`kubectl delete pvc postgres-pvc-postgres-deployment-0`), re-apply, restart the backend.
**Lesson:** `POSTGRES_*` variables only apply the first time the data directory is
initialised. Changing them later requires wiping the volume. Deleting a StatefulSet
does not delete its PVC.

### P12. `migrate` killed: exit code 137 (out of memory)

**Symptom:** `kubectl exec deployment/backend-deployment -- python manage.py migrate`
→ `exit code 137`. Backend log: `Worker (pid:12) was sent SIGKILL! Perhaps out of memory?`
**Cause:** the memory limit was `128Mi`. `kubectl exec` starts a second process inside
the same container, sharing the limit with 2 gunicorn workers. The container shows
`RESTARTS 0` because only child processes were killed.
**Fix:** raise `resources` in backend-deployment.yaml (requests 250Mi, limits 500Mi),
apply, run `migrate` again.
**Lesson:** exceeding a memory limit kills the process (137 = 128 + 9, SIGKILL);
exceeding a CPU limit only slows it. `Mi` = mebibytes (256Mi ≈ 268 MB). One-off tasks
like `migrate` are better run as a Kubernetes Job.

### P13. Pods stuck in `ContainerCreating` (Calico "Unauthorized")

**Symptom:** pods stayed in `ContainerCreating` with no IP. `kubectl logs` only said
"waiting to start".

```
Failed to create pod sandbox: ... plugin type="calico" failed (add):
error getting ClusterInformation: connection is unauthorized: Unauthorized
```

**What happens when a pod starts:**
scheduler (node) ⇒ kubelet asks the container runtime to create the pod ⇒ CNI assigns
an IP ⇒ API server, authenticated with a token.

1. The scheduler assigns the pod to a node.
2. The kubelet asks the container runtime (containerd) to create the pod sandbox.
3. The runtime calls the Calico CNI plugin to set up the pod's network and assign an IP.
4. The plugin queries the API server (e.g. `ClusterInformation`), authenticating with a
   token stored in a kubeconfig file on the node, written by `calico-node`.

**Diagnosis:** the pod was `Scheduled` (so not a scheduling or resource problem).
`kubectl describe pod` → Events: `FailedCreatePodSandBox` from the kubelet, and the
message names the failing component (the Calico CNI plugin). The problem is networking,
not the application. The old pod kept serving thanks to the RollingUpdate strategy.
**Cause:** the API server rejected the token used by the Calico CNI plugin (stale or
invalid). The trigger wasn't confirmed (likely the Docker/control-plane restarts, or
WSL2 clock drift after the PC slept).
**Fix:**

```powershell
kubectl rollout restart daemonset/calico-node -n calico-system
kubectl rollout status daemonset/calico-node -n calico-system
```

Pods then retry automatically (or delete them so the Deployment recreates them).
**Lesson:** pods stuck in `ContainerCreating` with `FailedCreatePodSandBox` → check the
Events first, then suspect the CNI.

### P14. Pod stuck in `Terminating` after a scale-down (Calico "Unauthorized")

**Date:** 2026-11-26

**Symptom:** I scaled down a Deployment, and one pod stayed stuck in `Terminating`.
`kubectl describe pod <pod>` → the Events showed an `Unauthorized` error coming from Calico.

**My reasoning:**
- `Unauthorized` means an authentication problem with the API server, so something on
  the node is presenting bad credentials.
- Calico runs on every node through `calico-node`, which is a DaemonSet (one pod per node).
- Restarting that DaemonSet should recreate the `calico-node` pods and refresh their
  credentials on every node.

**What I did:**

```powershell
kubectl get pods                                                # found the stuck pod
kubectl describe pod <pod>                                      # Events → Calico "Unauthorized"
kubectl get daemonsets -n calico-system                         # found the DaemonSet name: calico-node
kubectl rollout restart daemonset/calico-node -n calico-system
kubectl rollout status daemonset/calico-node -n calico-system   # wait for the restart to finish
```

➡️ The stuck pod terminated right after the restart. ✅

**Why it worked:**
- When a pod is deleted, the kubelet calls the Calico CNI plugin to tear down the pod's
  network.
- The plugin authenticates to the API server with a token stored on the node, in
  `/etc/cni/net.d/calico-kubeconfig`.
- `calico-node` writes and refreshes that token. If it expires or becomes invalid, the
  plugin gets `Unauthorized`, the network teardown fails, and the pod stays in
  `Terminating`.
- Restarting `calico-node` writes a fresh token on each node, so the teardown can finish.

**Common causes:**
- The cluster or VMs were stopped or suspended for a long time.
- The clocks of the nodes drifted apart (time not in sync).
- Certificates or tokens were regenerated.

**Things to remember:**
- `calico-system` is the namespace, and `calico-node` is the DaemonSet name.
- Same root cause as P13, on the other side of the pod's life: P13 = network **setup**
  fails (`ContainerCreating`), P14 = network **teardown** fails (`Terminating`).
- Related RBAC lesson: Roles are namespaced. Always add `-n <namespace>` with
  `kubectl auth can-i`, for example:
  `kubectl auth can-i get configmaps -n calico-system --as=system:serviceaccount:calico-system:goldmane`

#### It happened again: cause confirmed (expired token)

**Date:** 2026-11-30

**Symptom:** I scaled the postgres StatefulSet from 3 back to 1, and a pod stayed in
`Terminating`. Events: `FailedKillPod`, Calico network error.

**What I did (it worked):**

```powershell
kubectl scale statefulset/postgres-deployment --replicas=1
kubectl get po -o wide                                          # a postgres pod is stuck in Terminating
kubectl describe pod <pod>                                      # Events → Calico network error
kubectl get ns -o wide                                          # found the namespace: calico-system
kubectl get all -o wide -n calico-system                        # found the DaemonSet: calico-node
kubectl rollout restart daemonset/calico-node -n calico-system
kubectl rollout status daemonset/calico-node -n calico-system   # wait for the restart to finish
kubectl get po -o wide                                          # 1 replica = the declared state in the YAML
```

**Summary:**

```
CNI token expires (valid 24 h)
  → the API server refuses the Calico plugin: 401 Unauthorized
  → the plugin can't tear down the pod's network
  → the pod stays in Terminating
  → restart calico-node → new token → the kubelet retries → the pod terminates ✅
```

| | Finding |
| --- | --- |
| **Evidence** | API server log: `service account token has expired` (13:24:59 UTC). The restart then wrote new tokens on the 3 nodes (13:25:07 to 13:26:20), and the pods terminated. |
| **Ruled out** | RBAC: a missing permission gives `Forbidden`, not `Unauthorized`. |
| **Checked after the fix** | The node clocks were within 1 second of each other. |
| **Not proven** | Why Calico didn't renew the token in time. My hypothesis: the PC slept, so the renewal timer paused while the expiry time kept approaching. |

> **401 `Unauthorized`** = "I can't verify who you are" (expired or invalid token).
> **403 `Forbidden`** = "I know who you are, but you're not allowed" (RBAC).

**A faster and more accurate chain:** my chain fixes the problem, but restarting also
replaces the evidence (the old token). Next time: **prove, then fix, then verify.**

1. **Find the error**, without describing every pod:

   ```powershell
   kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | Select-String "Unauthorized"
   ```

   All namespaces (`-A`), warnings only, newest last. Events are kept about 1 hour.

2. **Find the node** of the stuck pod:

   ```powershell
   kubectl get pod <pod> -o wide
   ```

3. **Check the age of the token on each node**, before restarting anything:

   ```powershell
   foreach ($n in "cka-control-plane","cka-worker","cka-worker2") { "$n  $(docker exec $n stat -c '%y' /etc/cni/net.d/calico-kubeconfig)" }
   docker exec cka-worker2 date -u
   ```

   `stat -c '%y'` = when the file was last written (it doesn't show the token).
   Compare with the current time (`date -u`): more than 24 h → the token has expired.

4. **Confirm with the API server**, the component that refuses the token:

   ```powershell
   kubectl logs -n kube-system kube-apiserver-cka-control-plane --since=1h | Select-String "token has expired"
   ```

   This line doesn't name the client: use it **together** with steps 1 and 3.

5. **Fix.** If several nodes are affected, restart the DaemonSet. If only one is, restart
   only its pod (the DaemonSet recreates it):

   ```powershell
   # several nodes
   kubectl rollout restart daemonset/calico-node -n calico-system
   # or one node only (not tried yet, only dry-run)
   kubectl delete pod -n calico-system -l k8s-app=calico-node --field-selector spec.nodeName=cka-worker2
   ```

6. **Verify that the cause is fixed**, not only the symptom:

   ```powershell
   kubectl rollout status daemonset/calico-node -n calico-system
   docker exec cka-worker2 stat -c '%y' /etc/cni/net.d/calico-kubeconfig   # the date must be new
   kubectl get pods -o wide                                                # no more Terminating
   ```

**How to read the results:**

| Step 3: token age | Step 4: log | Conclusion |
| --- | --- | --- |
| more than 24 h | `token has expired` | expired token → restart `calico-node` |
| less than 24 h | another authentication error | invalid token or clocks → compare `date -u` on the nodes |
| less than 24 h | nothing | probably not the token → `kubectl logs -n calico-system <calico-node pod>` |

Don't force-delete the pod (`--force --grace-period=0`): it removes the object from the
API without fixing the token. For a StatefulSet it's also dangerous: the old container
may still be running and writing to the same disk as its replacement.

---

## 13. Resource reference: commands and YAML from my project

How I work for every resource:

1. **Generate** a template with `kubectl create <type> ... --dry-run=client -o yaml`
   (`--dry-run=client` = nothing is sent to the cluster, `-o yaml` = print the YAML).
2. **Save** it with `| Out-File -Encoding utf8 file.yaml` (not `>`, which writes UTF-16).
3. **Edit** the file (labels, resources, probes, env...).
4. **Validate**: `kubectl apply --dry-run=server -f file.yaml`.
5. **Apply**: `kubectl apply -f file.yaml`, then `get` / `describe` to check.

Some resources have **no** `kubectl create` generator: StatefulSet, NetworkPolicy,
PersistentVolumeClaim. For those I start from a similar YAML (a Deployment for the
StatefulSet) or from the Kubernetes docs, and use `kubectl explain`.

Every YAML has the same four top-level fields:

```yaml
apiVersion: apps/v1     # API group/version of the type (kubectl api-resources shows them)
kind: Deployment        # the type of object
metadata:               # name, namespace, labels
  name: ...
spec:                   # the desired state (what I want)
  ...
```

### 13.1 Deployment (`k8s/frontend-deployment.yaml`)

```powershell
kubectl create deployment frontend-deployment --image=frontend:0.1.0 --replicas=2 --port=80 --dry-run=client -o yaml | Out-File -Encoding utf8 frontend-deployment.yaml
```

| Param | Meaning |
| --- | --- |
| `frontend-deployment` | name of the Deployment |
| `--image` | container image (must exist on the nodes → `kind load docker-image`) |
| `--replicas` | number of pods |
| `--port` | adds `containerPort` |
| `-n <ns>` | namespace (default: `default`) |

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: frontend-deployment
  labels:
    app: frontend-deployment
spec:
  replicas: 2
  selector:
    matchLabels:
      app: frontend          # must be equal to template.metadata.labels
  template:                  # the pod "mould"
    metadata:
      labels:
        app: frontend        # the label that Services and NetworkPolicies select
    spec:
      containers:
        - name: frontend
          image: frontend:0.2.0
          imagePullPolicy: IfNotPresent   # use the image already on the node
          ports:
            - containerPort: 80
              name: http
          livenessProbe:
            httpGet: { path: /healthz, port: 80 }
            initialDelaySeconds: 5   # wait before the first check
            periodSeconds: 10        # check every 10 s
            timeoutSeconds: 5        # a check longer than 5 s = failed
            failureThreshold: 3      # 3 failures in a row → restart
          readinessProbe:
            httpGet: { path: /healthz, port: 80 }
            initialDelaySeconds: 15
            periodSeconds: 20
          resources:
            requests: { cpu: 250m, memory: 64Mi }   # reserved, used by the scheduler
            limits:   { cpu: 500m, memory: 128Mi }  # maximum
```

`250m` = 250 millicores = a quarter of a CPU. `64Mi` = 64 mebibytes of RAM.

**The backend Deployment** (`k8s/backend-deployment.yaml`) adds: env variables, a
`securityContext`, an `emptyDir` volume and probes with a `Host` header:

```yaml
spec:
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 25%          # how many extra pods during an update
      maxUnavailable: 25%    # how many pods may be down during an update
  template:
    spec:
      containers:
        - name: backend
          image: backend:0.1.2
          securityContext:
            privileged: false
            readOnlyRootFilesystem: true     # can't write on the image filesystem
            allowPrivilegeEscalation: false  # no sudo
            runAsNonRoot: true               # refuse to start as root
            runAsUser: 10001                 # numerical UID (needed by runAsNonRoot)
            runAsGroup: 10001
          volumeMounts:
            - name: tmp
              mountPath: /tmp                # Gunicorn writes its temp files here
          livenessProbe:
            httpGet:
              path: /api/health/
              port: 8000
              httpHeaders:
                - name: Host
                  value: backend             # a host that is in ALLOWED_HOSTS
      volumes:
        - name: tmp
          emptyDir: {}                       # temporary, deleted with the pod
```

Useful commands after creation:

```powershell
kubectl get deploy -o wide
kubectl set image deployment/frontend-deployment frontend=frontend:0.2.0   # change the image → rolling update
kubectl scale deployment/frontend-deployment --replicas=3
kubectl rollout status deployment/frontend-deployment
```

### 13.2 Service: ClusterIP (`frontend-service`, `backend-service`)

```powershell
kubectl create service clusterip frontend-service --tcp=80:80 --dry-run=client -o yaml
# or, from an existing Deployment:
kubectl expose deployment frontend-deployment --name=frontend-service --port=80 --target-port=80 --dry-run=client -o yaml
```

| Param | Meaning |
| --- | --- |
| `clusterip` / `nodeport` / `loadbalancer` | the Service type (lower case!) |
| `--tcp=<port>:<targetPort>` | Service port : container port |
| `expose` | creates a Service whose selector copies the Deployment's labels |

> `kubectl create service clusterip` sets the selector to `app: <service-name>`.
> That's exactly the mistake from P4 (empty endpoints): always fix the selector.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: frontend-service
spec:
  type: ClusterIP
  selector:
    app: frontend          # = the pod label, not the Deployment name
  ports:
    - name: http
      protocol: TCP
      port: 80             # port of the Service (what clients call)
      targetPort: 80       # port of the container (containerPort)
```

### 13.3 Headless Service (`k8s/postgres-service.yaml`)

```powershell
kubectl create service clusterip postgres-service --tcp=5432:5432 --clusterip=None --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-service.yaml
```

```yaml
apiVersion: v1
kind: Service
metadata:
  name: postgres-service
spec:
  clusterIP: None          # headless: no virtual IP, DNS returns the pod IPs
  selector:
    app: postgres
  ports:
    - port: 5432
      targetPort: 5432
```

Check: `kubectl get svc postgres-service` → `CLUSTER-IP None`, and
`kubectl get endpoints postgres-service` shows the pod IP.

### 13.4 ConfigMap (`k8s/postgres-config.yaml`)

```powershell
kubectl create configmap postgres-config --from-literal=POSTGRES_DB=movie_db --from-literal=POSTGRES_USER=postgres --from-literal=POSTGRES_HOST=postgres-service --from-literal=POSTGRES_PORT=5432 --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-config.yaml
```

| Param | Meaning |
| --- | --- |
| `--from-literal=KEY=value` | one key per flag (no space after `=`) |
| `--from-file=file` | the whole file becomes one key |
| `--from-env-file=.env` | each `KEY=value` line becomes a key |

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: postgres-config
data:
  POSTGRES_DB: movie_db
  POSTGRES_HOST: postgres-service
  POSTGRES_PORT: "5432"      # numbers must be quoted: values are always strings
  POSTGRES_USER: postgres
```

```powershell
kubectl get cm
kubectl describe cm postgres-config
kubectl get cm postgres-config -o yaml
```

### 13.5 Secret (`k8s/postgres-secret.yaml`)

```powershell
kubectl create secret generic postgres-secret --from-literal=POSTGRES_PASSWORD=<password> --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-secret.yaml
```

| Param | Meaning |
| --- | --- |
| `generic` | ordinary key/value secret (others: `tls`, `docker-registry`) |
| `--from-literal` / `--from-file` | same as ConfigMap |

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: postgres-secret
type: Opaque
data:
  POSTGRES_PASSWORD: <base64 of the password>   # base64 is encoding, NOT encryption
```

```powershell
kubectl get secrets
kubectl describe secret postgres-secret      # shows the keys and sizes, not the values
```

> A Secret file must not be committed to git. Anybody with `get secrets` permission can
> read it (that's why RBAC on secrets matters).

### 13.6 Using ConfigMaps and Secrets in a pod

**`envFrom`** = import all the keys, same names (PostgreSQL, `k8s/postgres-sql.yaml`):

```yaml
          envFrom:
            - configMapRef:              # the whole ConfigMap
                name: postgres-config
            - secretRef:                 # the whole Secret
                name: postgres-secret
          env:
            - name: PGDATA               # a plain value written directly
              value: /var/lib/postgresql/data/pgdata
```

**`env` + `valueFrom`** = pick one key and choose the variable name (backend,
`k8s/backend-deployment.yaml`):

```yaml
          env:
            - name: ALLOWED_HOSTS                  # plain value
              value: "backend,localhost,127.0.0.1,backend-service"
            - name: DATABASE_HOST                  # the name Django expects
              valueFrom:
                configMapKeyRef:                   # ONE key of a ConfigMap
                  name: postgres-config
                  key: POSTGRES_HOST
            - name: DATABASE_PASSWORD
              valueFrom:
                secretKeyRef:                      # ONE key of a Secret
                  name: postgres-secret
                  key: POSTGRES_PASSWORD
```

| Under | Refers to | Takes |
| --- | --- | --- |
| `envFrom` | `configMapRef` / `secretRef` | the whole object |
| `env[].valueFrom` | `configMapKeyRef` / `secretKeyRef` | `name` + `key` |

Check inside the pod: `kubectl exec deployment/backend-deployment -- env`.
Env variables are read at start: after changing a ConfigMap, restart the pods
(`kubectl rollout restart deployment/backend-deployment`).

### 13.7 StatefulSet + PVC (`k8s/postgres-sql.yaml`)

No generator: I created a Deployment template and changed it.

```powershell
kubectl create deployment postgres-deployment --image=postgres:16 --dry-run=client -o yaml | Out-File -Encoding utf8 postgres-sql.yaml
# then: kind: StatefulSet, add serviceName and volumeClaimTemplates, remove strategy
```

```yaml
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: postgres-deployment
spec:
  replicas: 1
  serviceName: postgres-service    # the headless Service (gives the pods stable DNS names)
  selector:
    matchLabels:
      app: postgres
  template:
    metadata:
      labels:
        app: postgres
    spec:
      containers:
        - name: postgres
          image: postgres:16
          ports:
            - containerPort: 5432
          envFrom:
            - configMapRef: { name: postgres-config }
            - secretRef: { name: postgres-secret }
          env:
            - name: PGDATA
              value: /var/lib/postgresql/data/pgdata   # sub-folder: the volume root isn't empty
          volumeMounts:
            - name: postgres-pvc                       # = name in volumeClaimTemplates
              mountPath: /var/lib/postgresql/data
          readinessProbe:
            exec:                                      # runs a command in the container
              command: ["pg_isready", "-U", "postgres", "-d", "movie_db"]
            initialDelaySeconds: 10
            periodSeconds: 10
            failureThreshold: 6
  volumeClaimTemplates:            # one PVC per pod: postgres-pvc-postgres-deployment-0
    - metadata:
        name: postgres-pvc
      spec:
        accessModes: ["ReadWriteOnce"]   # mounted by one node at a time
        resources:
          requests:
            storage: 1Gi
```

| Deployment | StatefulSet |
| --- | --- |
| random pod names (`backend-deployment-7c9f...`) | stable names (`postgres-deployment-0`) |
| pods are interchangeable | each pod has its own identity and disk |
| shares volumes or none | `volumeClaimTemplates` = one PVC per pod |
| any Service | needs `serviceName` (headless Service) |

```powershell
kubectl get sts
kubectl get pvc
kubectl get pv
kubectl get storageclass         # "standard" = the local-path provisioner of kind
kubectl rollout status statefulset/postgres-deployment
kubectl delete pvc postgres-pvc-postgres-deployment-0   # only when I really want to wipe the data
```

### 13.8 Pod (temporary test pods)

```powershell
kubectl run curl-test --rm -it --image=curlimages/curl --restart=Never -- curl -s -i http://backend-service:8000/api/health/
kubectl run nginx-test --image=nginx --dry-run=client -o yaml    # generate a Pod YAML
kubectl run np-test --rm -it --image=busybox:1.36 --restart=Never --labels=app=test -- sh
```

| Param | Meaning |
| --- | --- |
| `--rm` | delete the pod when the command ends |
| `-it` | interactive, attach my terminal |
| `--restart=Never` | a simple Pod (not restarted) |
| `--labels=k=v` | give labels (useful to test NetworkPolicies) |
| `-- <cmd>` | the command to run in the container |

### 13.9 Ingress (`k8s/ingress.yaml`)

```powershell
kubectl create ingress movie-ingress --class=traefik --rule="/api*=backend-service:8000" --rule="/*=frontend-service:80" --dry-run=client -o yaml | Out-File -Encoding utf8 ingress.yaml
```

| Param | Meaning |
| --- | --- |
| `--class` | the IngressClass (which controller applies it) |
| `--rule="host/path=service:port"` | no host = any host; `*` at the end = `pathType: Prefix` |

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: movie-ingress
spec:
  ingressClassName: traefik
  rules:
    - http:
        paths:
          - path: /api
            pathType: Prefix          # /api and everything under it
            backend:
              service:
                name: backend-service
                port:
                  number: 8000
          - path: /
            pathType: Prefix          # everything else
            backend:
              service:
                name: frontend-service
                port:
                  number: 80
```

```powershell
kubectl get ingress
kubectl describe ingress movie-ingress     # shows the rules and the backends found
curl http://localhost/api/health/
```

### 13.10 NetworkPolicy (`k8s/postgres-ingress.yaml`, `backend-ingress.yaml`, `frontend-ingress.yaml`)

No generator: YAML by hand (see [section 9](#9-networkpolicies-with-calico)).

Same namespace (postgres accepts the backend):

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: postgres-network-policy
spec:
  podSelector:
    matchLabels:
      app: postgres
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: backend-deployment
      ports:
        - protocol: TCP
          port: 5432
```

Other namespace (backend accepts Traefik):

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: backend-network-policy
spec:
  podSelector:
    matchLabels:
      app: backend-deployment
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: traefik
          podSelector:
            matchLabels:
              app.kubernetes.io/name: traefik
      ports:
        - protocol: TCP
          port: 8000
```

A default-deny policy (not applied yet, the next step for real isolation):

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
spec:
  podSelector: {}          # {} = every pod in the namespace
  policyTypes:
    - Ingress              # and no ingress rules = nothing allowed
```

### 13.11 ServiceAccount

```powershell
kubectl create serviceaccount pod-reader
kubectl get sa
kubectl create token pod-reader          # a short-lived token for this identity
```

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pod-reader
  namespace: default
```

A pod uses it with `spec.serviceAccountName: pod-reader`. If a pod never talks to the
API server (like my backend), add `automountServiceAccountToken: false`.

### 13.12 Role (`k8s/pod-reader-role.yaml`, `k8s/secret-writer.yaml`)

```powershell
kubectl create role pod-reader --verb=get,list,watch --resource=pods --dry-run=client -o yaml | Out-File -Encoding utf8 pod-reader-role.yaml
kubectl create role secret-writer --verb=get,list,watch,patch,update --resource=secrets --dry-run=client -o yaml | Out-File -Encoding utf8 secret-writer.yaml
```

| Param | Meaning |
| --- | --- |
| `--verb` | allowed actions: `get list watch create update patch delete` |
| `--resource` | `pods`, `secrets`, `deployments.apps`... |
| `--resource-name` | limit to one named object |

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pod-reader
rules:
  - apiGroups: [""]          # "" = the core group (pods, services, secrets, configmaps)
    resources: ["pods"]
    verbs: ["get", "list", "watch"]
```

For Deployments, `apiGroups: ["apps"]`. `kubectl api-resources` shows the group of each type.

### 13.13 RoleBinding (`k8s/pod-reader-rolebinding.yaml`)

```powershell
kubectl create rolebinding pod-reader-rolebinding --role=pod-reader --serviceaccount=default:pod-reader --dry-run=client -o yaml | Out-File -Encoding utf8 pod-reader-rolebinding.yaml
```

| Param | Meaning |
| --- | --- |
| `--role` / `--clusterrole` | which role to give |
| `--serviceaccount=<ns>:<name>` | a ServiceAccount subject |
| `--user` / `--group` | a user or group subject (from certificates) |

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: pod-reader-rolebinding
roleRef:                     # WHAT (can't be changed after creation)
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: pod-reader
subjects:                    # WHO
  - kind: ServiceAccount
    name: pod-reader
    namespace: default
```

### 13.14 ClusterRole and ClusterRoleBinding (same commands, cluster-wide)

```powershell
kubectl create clusterrole node-reader --verb=get,list,watch --resource=nodes --dry-run=client -o yaml
kubectl create clusterrolebinding node-reader-binding --clusterrole=node-reader --serviceaccount=default:pod-reader --dry-run=client -o yaml
kubectl get clusterroles | Select-String -NotMatch "system:"   # hide the built-in ones
```

Use a ClusterRole for cluster-wide resources (nodes, namespaces, PVs), or as a reusable
template given per namespace with a RoleBinding.

### 13.15 Job (not used yet: the better way to run `migrate`)

```powershell
kubectl create job migrate --image=backend:0.1.2 --dry-run=client -o yaml -- python manage.py migrate
```

The generated Job then needs the same `env` as the backend. It runs one pod until the
command succeeds, with its own memory limit (avoids P12).

### 13.16 Namespace and labels

```powershell
kubectl create namespace tenant-a
kubectl get ns --show-labels                  # kubernetes.io/metadata.name is added automatically
kubectl label pod <pod> env=test              # add a label
kubectl label pod <pod> env-                  # remove it
kubectl get pods -l app=frontend              # filter by label
kubectl config set-context --current --namespace=tenant-a   # change my default namespace
```

---

## 14. kubectl cheat sheet

### Look

| Command | What it does |
| --- | --- |
| `kubectl get pods -o wide` | pods with their IP and node |
| `kubectl get pods -A` | all namespaces |
| `kubectl get pods -w` | watch changes live |
| `kubectl get pods --show-labels` | show the labels |
| `kubectl get all` | pods, services, deployments, replicasets |
| `kubectl get nodes -o wide` | nodes, their IPs and status |
| `kubectl get svc,endpoints` | services and their pod IPs |
| `kubectl get pvc` / `kubectl get pv` | storage |
| `kubectl get cm` / `kubectl get secrets` | ConfigMaps and Secrets |
| `kubectl get sts` / `kubectl get ds -A` | StatefulSets / DaemonSets |
| `kubectl get ingress` / `kubectl get ingressclass` | Ingress |
| `kubectl get netpol` | NetworkPolicies |
| `kubectl get roles,rolebindings` | RBAC in the namespace |
| `kubectl get ns <ns> --show-labels` | labels of a namespace |
| `kubectl config current-context` | which cluster I'm talking to |

### Debug

| Command | What it does |
| --- | --- |
| `kubectl describe pod <pod>` | details + **Events** (start here) |
| `kubectl describe node <node>` | Conditions, Taints, Events |
| `kubectl logs <pod>` / `--previous` / `--since=1m` / `-f` | container logs |
| `kubectl exec -it <pod> -- sh` | shell inside a container |
| `kubectl exec deployment/<name> -- <cmd>` | run a command in one pod of a Deployment |
| `kubectl run test --rm -it --image=... --restart=Never -- <cmd>` | temporary test pod |
| `kubectl port-forward service/<svc> <local>:<port>` | tunnel from my PC |
| `kubectl explain <resource>.spec` | documentation of the fields |
| `kubectl auth can-i <verb> <resource> --as=<identity> -n <ns>` | test permissions |

### Create and change

| Command | What it does |
| --- | --- |
| `kubectl create deployment/service/configmap/secret/role/rolebinding ... --dry-run=client -o yaml` | generate a YAML template |
| `kubectl apply --dry-run=server -f file.yaml` | validate without saving |
| `kubectl apply -f file.yaml` | create or update |
| `kubectl delete -f file.yaml` | delete what the file describes |
| `kubectl rollout status/history/undo/restart deployment/<name>` | rollouts |
| `kubectl scale deployment/<name> --replicas=3` | change the number of pods |

### Outside kubectl

| Command | What it does |
| --- | --- |
| `docker build -t <img>:<tag> .` | build an image |
| `docker image inspect <img> --format "{{.Config.User}}"` | which user the image runs as |
| `kind load docker-image <img>:<tag> --name cka` | copy an image into the nodes |
| `docker exec -it cka-worker bash` | shell on a node |
| `docker exec <node> systemctl status kubelet` | kubelet state |
| `docker exec <node> journalctl -u kubelet --no-pager -n 30` | kubelet logs |
| `docker exec <node> crictl ps` | containers on the node |
| `helm install/list/get values/uninstall` | manage Helm releases |

---

## 15. Glossary

| Term | Definition |
| --- | --- |
| **Pod** | The smallest unit: one or more containers sharing an IP and volumes. |
| **Deployment** | Keeps N identical pods running (through a ReplicaSet), handles rolling updates. For stateless apps. |
| **ReplicaSet** | Created by a Deployment; ensures the number of pods. |
| **StatefulSet** | Like a Deployment, but pods have stable names and their own volume. For databases. |
| **DaemonSet** | One pod on every node (e.g. `calico-node`). |
| **Job** | Runs a pod until a task finishes (e.g. `migrate`). |
| **Service** | Stable name and IP in front of pods, selected by labels. |
| **ClusterIP** | Default Service type, reachable only inside the cluster. |
| **NodePort** | Service type that opens a port (30000–32767) on every node. |
| **LoadBalancer** | Service type that asks the cloud for an external load balancer. |
| **Headless Service** | `clusterIP: None`: DNS returns the pod IPs directly. Used by StatefulSets. |
| **Endpoints** | The list of pod IPs behind a Service. Empty = no matching pods. |
| **Ingress** | HTTP routing rules (host, path → Service). |
| **Ingress controller** | The program that applies Ingress rules (Traefik). |
| **IngressClass** | Links an Ingress to a controller. |
| **ConfigMap** | Non-secret configuration (key: value). |
| **Secret** | Sensitive configuration. Only base64-encoded, not encrypted by default. |
| **PV / PVC** | PersistentVolume (the disk) / PersistentVolumeClaim (the request for a disk). |
| **StorageClass / provisioner** | Creates PVs automatically (`local-path` in kind). |
| **`WaitForFirstConsumer`** | The PV is created only when a pod using the PVC is scheduled. |
| **Namespace** | A folder for resources. Many objects (Roles, policies, labels in selectors) are scoped to one. |
| **Label / selector** | `key: value` tags, and the filters that match them. Both key and value must match. |
| **Probe** | Health check run by the kubelet: liveness (restart), readiness (traffic), startup. |
| **requests / limits** | Resources reserved for scheduling / maximum allowed. Over memory limit → OOMKilled (137). |
| **securityContext** | Security settings: `runAsUser`, `runAsNonRoot`, `readOnlyRootFilesystem`... |
| **emptyDir** | Temporary volume, deleted with the pod. |
| **kubelet** | Agent on each node: starts pods, runs probes, reports node status. |
| **containerd / CRI** | The container runtime that the kubelet drives. `crictl` talks to it. |
| **kube-proxy** | Programs the rules (DNAT) that send Service traffic to pod IPs. |
| **CNI** | Plugin that gives pods their network and IP (Calico). |
| **Static pod** | Pod started by the kubelet from a file in `/etc/kubernetes/manifests` (control-plane components). |
| **Taint** | A mark on a node that repels pods (e.g. `node.kubernetes.io/unreachable`). |
| **NetworkPolicy** | Allow-list of traffic to/from pods, enforced by the CNI. |
| **ServiceAccount** | Identity for pods to talk to the API server. |
| **Role / ClusterRole** | A set of permissions, namespaced / cluster-wide. |
| **RoleBinding / ClusterRoleBinding** | Gives a role to subjects, in one namespace / everywhere. |
| **Helm chart / release** | A package of manifests / one installation of it. |
| **ALLOWED_HOSTS** | Django check of the `Host` header (destination name), on the server. |
| **CORS** | Browser check of the `Origin` header (source site). |
| **Multi-tenancy** | Several customers (tenants) sharing one platform, isolated from each other. |
| **CRD** | Custom Resource Definition: adds a new object type to the API (e.g. Calico's `Installation`). |
| **Operator** | A controller that watches CRDs and creates/updates the real resources (e.g. `tigera-operator`). |

---

## 16. Installation guides: kind, Calico, Traefik

What is running in my cluster today:

| Component | Version | Namespace |
| --- | --- | --- |
| kind cluster `cka` | 1 control plane + 2 workers | - |
| Calico (Tigera operator) | Calico v3.31.4, operator v1.40.7 | `tigera-operator`, `calico-system` |
| Traefik (Helm) | chart `traefik-42.4.1`, Traefik v3.7.19 | `traefik` |
| local-path provisioner | comes with kind | `local-path-storage` |

### 16.1 The kind cluster (`kind/kind-config.yaml`)

kind nodes are Docker containers running on my PC.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane          # API server, scheduler, controller manager, etcd
    extraPortMappings:
      - containerPort: 30080     # port on the node container...
        hostPort: 80             # ...reachable from my PC's port 80
  - role: worker                 # kubelet, kube-proxy, container runtime
  - role: worker
networking:
  disableDefaultCNI: true        # no kindnet: I install Calico instead (NetworkPolicies)
  podSubnet: 10.1.0.0/16         # pod IP range, must equal Calico's IP pool
```

```powershell
kind create cluster --name cka --config kind/kind-config.yaml
kubectl config current-context           # kind-cka
kubectl get nodes                        # NotReady: normal, there is no CNI yet
kind get clusters
```

> Never `kind delete cluster --name cka` to fix a problem: it erases everything.

What kind gives me in `kube-system` (static pods on the control plane + DaemonSets):

| Pod | Role |
| --- | --- |
| `kube-apiserver` | the front door: every `kubectl` command goes through it |
| `etcd` | the database of the cluster state |
| `kube-scheduler` | picks a node for each new pod |
| `kube-controller-manager` | the control loops (ReplicaSets, nodes, endpoints...) |
| `kube-proxy` (DaemonSet) | Service rules (iptables DNAT) on each node |
| `coredns` (Deployment) | DNS: `backend-service` → Service IP |

### 16.2 Calico (CNI + NetworkPolicies)

Calico is installed with the **Tigera operator**: I install the operator, then I give
it one `Installation` object, and it creates all the Calico pieces.

**Steps** (official "Calico on kind" method, for the version I have):

```powershell
# 1. The CRDs: new object types (Installation, IPPool, ...)
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.31.4/manifests/operator-crds.yaml

# 2. The operator (namespace tigera-operator)
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.31.4/manifests/tigera-operator.yaml

# 3. My configuration: custom-resources.yaml, downloaded then edited
curl.exe -o kind/custom-resources.yaml https://raw.githubusercontent.com/projectcalico/calico/v3.31.4/manifests/custom-resources.yaml
#    → change the cidr to 10.1.0.0/16 (= podSubnet of kind-config.yaml)
kubectl create -f kind/custom-resources.yaml

# 4. Wait until everything is ready
kubectl get tigerastatus                  # every line AVAILABLE True
kubectl get pods -n calico-system -w
kubectl get nodes                         # now Ready
```

`kubectl create` (not `apply`) for the big manifests: the CRDs are too large for the
annotation that `apply` adds.

**My `kind/custom-resources.yaml`:**

```yaml
apiVersion: operator.tigera.io/v1
kind: Installation               # "please install Calico like this"
metadata:
  name: default
spec:
  calicoNetwork:
    ipPools:
      - name: default-ipv4-ippool
        cidr: 10.1.0.0/16        # pod IPs (must match kind's podSubnet)
        blockSize: 26            # each node gets blocks of 64 IPs
        encapsulation: VXLANCrossSubnet   # tunnel packets between nodes when needed
        natOutgoing: Enabled     # pods can reach the outside (internet)
        nodeSelector: all()
---
apiVersion: operator.tigera.io/v1
kind: APIServer                  # Calico's own API (kubectl get ippools...)
metadata:
  name: default
---
apiVersion: operator.tigera.io/v1
kind: Goldmane                   # flow logs aggregator
metadata:
  name: default
---
apiVersion: operator.tigera.io/v1
kind: Whisker                    # web UI to see the flows
metadata:
  name: default
```

**Main components** (`kubectl get pods -n calico-system -o wide`):

| Component | Kind | Role |
| --- | --- | --- |
| `tigera-operator` | Deployment (ns `tigera-operator`) | reads `Installation` and creates/updates everything below |
| `calico-node` | **DaemonSet** (1 per node) | the heart: installs the CNI plugin and its config on the node, programs routes, **enforces NetworkPolicies** (Felix component), writes the CNI token |
| `calico-typha` | Deployment | a cache between the API server and the `calico-node` pods, so they don't all hit the API server |
| `calico-kube-controllers` | Deployment | cleans up and syncs Calico data with Kubernetes (deleted nodes, pods...) |
| `calico-apiserver` | Deployment | serves Calico's own resources (`projectcalico.org`) |
| `csi-node-driver` | DaemonSet | used by some advanced Calico features |
| `goldmane` | Deployment | collects network flow logs |
| `whisker` | Deployment | web UI that shows those flows (allowed/denied) |

On each node, `calico-node` writes:
- the CNI plugin binary in `/opt/cni/bin/`,
- the CNI config and its kubeconfig (token) in `/etc/cni/net.d/` (see P13 and P14).

```powershell
docker exec cka-worker ls /etc/cni/net.d/
kubectl get ippools                      # the pod IP pool (Calico API)
kubectl get installation default -o yaml
kubectl port-forward -n calico-system service/whisker 8081:8081   # then http://localhost:8081
```

Whisker is useful to **see** the NetworkPolicies working: denied flows show up there.

### 16.3 Traefik (Ingress controller, with Helm)

```powershell
# 1. Register the chart repository (stored on my PC, once)
helm repo add traefik https://traefik.github.io/charts
helm repo update

# 2. Read the possible settings (reference only, don't commit it)
helm show values traefik/traefik | Out-File -Encoding utf8 $env:TEMP\traefik-default-values.yaml

# 3. Write my overrides: k8s/traefik-values.yaml
#    service.spec.type: NodePort, ports.web.nodePort: 30080

# 4. Simulate, then install
helm install traefik traefik/traefik --namespace traefik --create-namespace -f k8s/traefik-values.yaml --dry-run
helm install traefik traefik/traefik --namespace traefik --create-namespace -f k8s/traefik-values.yaml

# 5. Check
helm list -n traefik
kubectl get pods,svc -n traefik          # service/traefik NodePort 80:30080/TCP
kubectl get ingressclass                 # traefik
curl.exe -i http://localhost/            # 404 before any Ingress = Traefik answers
```

| Part of the command | Meaning |
| --- | --- |
| `install traefik` | name of the **release** (this installation) |
| `traefik/traefik` | `<repo>/<chart>` |
| `--namespace traefik --create-namespace` | install in its own namespace, create it if missing |
| `-f k8s/traefik-values.yaml` | my values override the chart defaults |
| `--dry-run` | render the manifests without installing |

What the chart creates: a Deployment (the Traefik pod), a Service (`traefik`, NodePort),
an IngressClass `traefik`, a ServiceAccount and the ClusterRole/ClusterRoleBinding that
let Traefik read Ingresses, Services and Endpoints in all namespaces.

Later changes and removal:

```powershell
helm upgrade traefik traefik/traefik -n traefik -f k8s/traefik-values.yaml   # after editing the values
helm get values traefik -n traefik        # my overrides
helm history traefik -n traefik
helm rollback traefik 1 -n traefik
helm uninstall traefik -n traefik
```

### 16.4 Full install order from zero

1. Disable Docker Desktop's Kubernetes.
2. `kind create cluster --name cka --config kind/kind-config.yaml`
3. Calico: operator CRDs → operator → `custom-resources.yaml` → `kubectl get tigerastatus`.
4. Build the images and `kind load docker-image` them (frontend, backend; postgres can be pulled).
5. PostgreSQL: Secret → ConfigMap → headless Service → StatefulSet.
6. Backend Deployment + Service → `migrate` → `import_movies`.
7. Frontend Deployment + Service (image built with `VITE_API_URL=/api`).
8. Traefik with Helm → Ingress `movie-ingress` → test `http://localhost/`.
9. NetworkPolicies (postgres, backend, frontend) → test with `np-test` pods.
10. RBAC: ServiceAccounts, Roles, RoleBindings → test with `kubectl auth can-i`.

---

## 17. Authentication: certificates, the CA and tokens

### The one sentence to remember

> **The CA is not a public service.** It only signs what its owner decides to sign.
> So a successful attack depends on access to the CA's private key, which sits on the
> control plane: that's why the control plane must be the most protected part.

### Every request goes through three checks

```text
Request ──► 1. Authentication ──► 2. Authorization ──► 3. Admission ──► etcd
            "Who are you?"        "Are you allowed?"   "Is this object OK?"
            certificate / token   RBAC                 PSA, policies...
```

Certificates and tokens are only about **step 1**. With no RoleBinding, an authenticated
identity can do nothing (like the `default` ServiceAccount: default **identity**, not
default **permissions**).

### What a certificate contains

```text
┌─────────────── certificate ───────────────┐
│ Name:        kube-apiserver                │
│ Valid for:   kubernetes.default.svc,       │
│              10.96.0.1, localhost...       │  ◄── all of this
│ Public key:  (the API server's)            │      is signed
│ Validity:    Nov 2026 → Nov 2027           │      together
│ Issuer:      kubernetes (the cluster CA)   │
├────────────────────────────────────────────┤
│ CA signature over everything above         │  ◄── made with the CA PRIVATE key
└────────────────────────────────────────────┘
```

- The certificate is **public**: it's sent to every client. Copying it gives nothing.
- The **private key** is the secret: it never leaves its owner.
- The CA signature **links a name to a public key**. Change anything (name, key...)
  and the signature no longer matches.

On my kind cluster: `/etc/kubernetes/pki/apiserver.crt` (+ `apiserver.key`), signed by
`/etc/kubernetes/pki/ca.crt` (+ `ca.key`). The CA is `CN = kubernetes`, signed by itself
(a **root CA**), valid until 2036.

### How the API server gets its certificate (issuing, done once)

```text
API server                                 CA (ca.key, on the control plane)
    │
    │ 1. creates its key pair
    │    apiserver.key (private, stays here)
    │    + public key
    │
    │ 2. builds a request (CSR):
    │    "my name is kube-apiserver,
    │     here is my public key"
    │    and signs it with ITS private key
    │    (proves it owns that key)
    │ ─────────────── CSR ───────────────────►│
    │                                         │ 3. the owner of the CA decides
    │                                         │    to accept, then signs:
    │                                         │    hash(content) + CA PRIVATE key
    │                                         │    = CA signature
    │ ◄──────── signed certificate ───────────│
    │
    │ 4. apiserver.crt + apiserver.key
```

On kind, `kubeadm` does all of this automatically when the cluster is created (it has
`ca.key`, so it signs directly).

### How a client checks the API server (at every connection)

The client already has the CA certificate (= the CA **public** key), given in advance:
`ca.crt` in every pod, `certificate-authority-data` in my kubeconfig.

```text
1. Is the certificate genuine?
   received content ──SHA-256──► fingerprint A      (the client computes it)
   CA signature ──CA PUBLIC key──► fingerprint B     (the one the CA signed)
   A == B ?  yes → genuine   no → rejected

2. Is it the right server?
   the address I called (kubernetes.default.svc) must be in the "Valid for" list

3. Is it the OWNER of the certificate?
   both sides exchange fresh random values for this connection
   the server signs them with its PRIVATE key
   the client checks with the PUBLIC key inside the certificate
```

- **No stored copy to compare with**: the proof travels inside the certificate (the
  signature), and the CA public key is enough to check it.
- A **hash** (SHA-256) = fingerprint: same content → same fingerprint; one character
  changed → a completely different one.
- Step 3 exists because the certificate is public: a stolen **copy** passes step 1 but
  fails step 3 (no private key). The random values change every time, so an old
  signature can't be replayed.
- Only after these checks does the client send its token.

**Analogy:** the certificate is an ID card. The stamp (CA signature) proves the card is
real; comparing the photo with the face (private key) proves it's yours.

(that means, the CA proves that the certificate is legite, approved by the admin, in the cluster, but the real authentication comes with the singature check inside that certificate with the public key inside it)

### Why the attack fails

| Attempt                                     | Result                                                                       |
| ------------------------------------------- | ---------------------------------------------------------------------------- |
| Copy a real certificate                     | Fails at step 3: no private key                                              |
| Put **my** public key in a real certificate | Fails at step 1: content changed → signature no longer matches               |
| Make my own certificate, signed by me       | Fails at step 1: my signature isn't the CA's                                 |
| Get the CA to sign my key                   | **Works**, but that's not an attack: it's how a legitimate identity is given |

So the only real attacks: **steal `ca.key`**, **get a CSR approved**, or **steal an
existing certificate + its private key** (a leaked kubeconfig).

### mTLS: both sides prove who they are

```text
kubectl / kubelet                         API server
     │  ◄── server certificate ──────────────  │  client checks it with the CA public key
     │  ─── client certificate ─────────────►  │  API server checks it with the CA public key
     │      (CN = username, O = groups)        │  + each side signs the fresh random values
     │                                         │    with its own private key
```

- `kubectl` (me, `kubernetes-admin`) and the kubelets use **mTLS**.
- A pod uses **one-way TLS**: it checks the server, then sends its **token** in the request.

### Adding a user (the legitimate way, in the CKA too)

```text
User (on their PC)                 Admin                        Cluster CA
   │ 1. creates their key pair
   │    (private key stays on the PC)
   │ 2. CSR: "I'm rayane,
   │    here is my public key"
   │ ──────── CSR ─────────────────► │
   │                                 │ 3. kubectl certificate approve
   │                                 │ ───────────────────────────► │ 4. signs with ca.key
   │ ◄──────────────── signed certificate ──────────────────────────│
   │ 5. authenticated as rayane, but NO rights until a RoleBinding
```

The security is in **step 3**: who is allowed to approve. That right is guarded by RBAC,
and giving it out is a privilege escalation.

### ServiceAccount tokens (for pods)

A token is a **JWT**: `header.payload.signature`.

- **Created** by the API server, when the **kubelet** asks for it as it starts the pod.
- **Signed** with the API server's ServiceAccount private key (`sa.key`, not the CA).
- **Checked** by the API server with the matching public key.
- Valid about **1 hour**, renewed by the kubelet, **bound to the pod** (pod deleted → token
  invalid). The Calico CNI token that expired (P13, P14) was one of these.
- The payload is only base64: **anyone can read it**. The signature prevents changes, it
  doesn't hide anything.
- It's a **bearer** token: whoever has it _is_ that identity. So a pod that never calls
  the API server should have **no token** (`automountServiceAccountToken: false`).

### Summary

|                            | Used by                           | Signed by                      | Revocable                       |
| -------------------------- | --------------------------------- | ------------------------------ | ------------------------------- |
| API server certificate     | The API server, to prove itself   | Cluster CA                     | n/a                             |
| Client certificate         | Humans (kubeconfig), kubelets     | Cluster CA                     | **No**, valid until it expires  |
| ServiceAccount token (JWT) | Pods, programs                    | API server's SA key (`sa.key`) | Yes (expires, bound to the pod) |
| OIDC token                 | Humans in companies (Keycloak...) | Identity provider              | Yes (short-lived)               |

### What to protect on the control plane

| Target                    | Why                                                          |
| ------------------------- | ------------------------------------------------------------ |
| `ca.key`                  | Signs any certificate → admin identity that can't be revoked |
| `sa.key`                  | Signs any token → impersonate any ServiceAccount             |
| etcd                      | Holds every Secret, often unencrypted                        |
| Admin kubeconfigs         | Certificate + private key: a ready-to-use identity           |
| The right to approve CSRs | Makes the CA sign without touching `ca.key`                  |

On EKS/GKE/AKS, the provider hides the control plane: I never see `ca.key` or etcd. On
kind, `docker exec cka-control-plane` reaches these files, so access to Docker on my PC =
cluster admin.

### Commands to see it on my cluster

```powershell
# Read the API server certificate: name, issuer, validity, valid names
docker exec cka-control-plane openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -subject -issuer -dates -ext subjectAltName

# Do the client's check: is it signed by my CA?  → OK
docker exec cka-control-plane openssl verify -CAfile /etc/kubernetes/pki/ca.crt /etc/kubernetes/pki/apiserver.crt

# The attack: a self-signed "kubernetes-admin" certificate → refused
docker exec cka-control-plane sh -c "openssl req -x509 -newkey rsa:2048 -nodes -keyout /tmp/fake.key -out /tmp/fake.crt -subj /CN=kubernetes-admin -days 1 2>/dev/null; openssl verify -CAfile /etc/kubernetes/pki/ca.crt /tmp/fake.crt; rm /tmp/fake.key /tmp/fake.crt"

# Read a token's payload (no key needed)
$t = kubectl create token default -n devsecops --duration=10m
$p = $t.Split('.')[1].Replace('-','+').Replace('_','/'); $p += '=' * ((4 - $p.Length % 4) % 4)
[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json | ConvertTo-Json -Depth 5
Remove-Variable t, p
```

### Lesson from the Calico check

`kubectl auth can-i` said the `default` ServiceAccount could create Calico policies
(binding `calico-tiered-policy-passthrough`, given to all authenticated users). The real
action was refused by Calico's own API server (`user cannot get tier`).
**`can-i` shows what RBAC allows, not what will really succeed: test the real action
with `--dry-run=server`.**

---

## 18. Hardening: namespace, ServiceAccounts, Pod Security and NetworkPolicies

Goal: if someone takes over a pod, limit what they can reach.

### Step 1: a dedicated namespace (`devsecops`)

| What                           | What I learned                                                                                                                                                                                                  |
| ------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `default`                      | just the fallback namespace (anything without a namespace lands there), can't be deleted → leave it empty                                                                                                       |
| Is a namespace security?       | no: pods in different namespaces still talk to each other (tested with `wget` to `frontend-service.devsecops.svc.cluster.local`). It's where security rules attach: RBAC, Pod Security, NetworkPolicies, quotas |
| Moving a pod                   | impossible, the namespace is part of the object's identity → recreate everything in the new one                                                                                                                 |
| ConfigMap / Secret             | only read from the pod's own namespace → my backend stayed in `CreateContainerConfigError` until I created them in `devsecops`                                                                                  |
| New PostgreSQL                 | new empty volume → new password (rotation of the leaked one)                                                                                                                                                    |
| 2 Ingresses with the same rule | Traefik picks one, no way to know which → one Ingress per path/host                                                                                                                                             |

### Step 2: one ServiceAccount per app, no token

(created 3 serviceaccounts, then added serviceAccountName on the manifest of each object: front, back, post)

- ServiceAccount = the identity of a **program** (nothing to do with the `Service` object).
- Every pod runs as one (`default` if none is set), and gets its token mounted at
  `/var/run/secrets/kubernetes.io/serviceaccount/token`.
- `default` has no rights, but the token is still an identity: an attacker who reads it is
  authenticated and can probe the API server.
- My 3 apps never call the API server → each gets its own ServiceAccount with
  `automountServiceAccountToken: false`, set with `serviceAccountName` in the pod spec.

**No identity → nothing to steal.** Proof: `ls` on the token folder → `No such file or directory`.

My mistake: `serviceAccountName` indented inside the container →
`unknown field "spec.template.spec.containers[0].serviceAccountName"`. It belongs to the pod
(same level as `containers:`).

### Step 3: Pod Security Admission (PSA)

|       | securityContext                                   | PSA                                                                |
| ----- | ------------------------------------------------- | ------------------------------------------------------------------ |
| What  | what the pod declares about itself (user, rights) | checks that declaration before creating the pod                    |
| Where | in each manifest                                  | a label on the namespace                                           |
| Why   |                                                   | the securityContext is optional, nothing forces anyone to write it |

Admission = the 3rd check of every request: authentication → authorization (RBAC) →
**admission** → saved.

| Level        | Meaning                                                       |
| ------------ | ------------------------------------------------------------- |
| `privileged` | no rule                                                       |
| `baseline`   | blocks the obvious dangers (privileged pods, host network...) |
| `restricted` | strict: non-root, no escalation, no capabilities, seccomp     |

| Mode      | Meaning                                |
| --------- | -------------------------------------- |
| `enforce` | refuses the pod                        |
| `warn`    | warning in kubectl, the pod is created |
| `audit`   | written in the audit log               |

- Only checks pods **at creation**, running pods are never touched.
- A Deployment is accepted, its pods get refused → look at the events / ReplicaSet.
- Test: namespace with `enforce: restricted` + `kubectl run test --image=nginx` → `Forbidden`.
- PSA checks **the YAML, not the runtime**: my backend already had a seccomp filter on kind,
  PSA still wanted it written (so it works on any cluster).

Safe order: `enforce: baseline` + `warn: restricted` → fix the manifests → `enforce: restricted`.

```yaml
# namespace.yaml
metadata:
  name: devsecops
  labels:
    pod-security.kubernetes.io/enforce: baseline
    pod-security.kubernetes.io/warn: restricted
```

### What `restricted` asks for

| Field                                 | Meaning                                                                                                                                                                                                    |
| ------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `runAsNonRoot: true`                  | refuses to run as root. ⚠️ `privileged: false` ≠ not root, it only means no full access to the node                                                                                                        |
| `allowPrivilegeEscalation: false`     | a process can't gain more rights than its parent (no sudo, no setuid)                                                                                                                                      |
| `capabilities.drop: ["ALL"]`          | capabilities = pieces of root's power (chown, ports < 1024, raw network...) → remove them all                                                                                                              |
| `seccompProfile.type: RuntimeDefault` | seccomp = "secure computing mode": filters the syscalls a process can make to the kernel. Pods share the node's kernel, so this blocks the dangerous ones (`mount`, `reboot`...). Without it: `Unconfined` |

### Backend ✅ (first pod at `restricted`)

Already had non-root (10001), read-only filesystem, no escalation. Added `seccompProfile:
RuntimeDefault` + `capabilities.drop: ALL`.

Proof: `grep -E "Seccomp:|CapEff|CapBnd" /proc/1/status`

| Line      | Value              | Meaning                                                  |
| --------- | ------------------ | -------------------------------------------------------- |
| `Seccomp` | `2`                | filter active (`0` = none)                               |
| `CapEff`  | `0000000000000000` | no capability in use                                     |
| `CapBnd`  | `0000000000000000` | no capability it could ever get (emptied by `drop: ALL`) |

### PostgreSQL: start directly as 999

|                      |                                                                                                                                                                              |
| -------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Official image       | starts as root → `chown` the data folder → switches to the `postgres` user (UID 999)                                                                                         |
| Problem              | `runAsNonRoot` blocks the root phase                                                                                                                                         |
| Solution             | start directly as 999 (`runAsUser: 999`)                                                                                                                                     |
| Why not the backend? | the **PVC**: files on a volume belong to whoever created them. Mine were created by PostgreSQL on first init → already 999 (`pgdata` = `drwx------ 999`, only 999 can enter) |

### fsGroup

- A new cloud disk is usually mounted owned by root → a process running as 999 can't write.
- The root phase used to fix that with `chown`. Without root, `fsGroup: 999` does it. The kubelet:
  1. gives the **volume** to group 999, with write access,
  2. adds group 999 to the **process**.
- On kind it's ignored (the volume is a folder on the node), but it works because my data
  already belongs to 999. I keep it for real disks (EKS, GKE, AKS).

|            | `runAsUser` | `fsGroup`                           |
| ---------- | ----------- | ----------------------------------- |
| Applies to | the process | the volumes                         |
| Answers    | who am I?   | which group can write to the disks? |

### The two levels of securityContext

| Field                                                                | Pod level | Container level     |
| -------------------------------------------------------------------- | --------- | ------------------- |
| `runAsUser`, `runAsGroup`, `runAsNonRoot`, `seccompProfile`          | ✅        | ✅ (container wins) |
| `fsGroup`                                                            | ✅ only   | ❌                  |
| `allowPrivilegeEscalation`, `capabilities`, `readOnlyRootFilesystem` | ❌        | ✅ only             |

```yaml
spec: # pod template
  securityContext: # pod level: all containers + volumes
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: postgres
      securityContext: # container level
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
```

### Frontend: non-root nginx on port 8080

| | |
|---|---|
| Problem | official nginx starts as **root** to open port 80: ports < 1024 need the `NET_BIND_SERVICE` capability, and `drop: ALL` removes it |
| Solution | base image `nginxinc/nginx-unprivileged` (user 101), `listen 8080;` in `nginx.conf` |
| Where the base image is set | the `FROM` line of the **Dockerfile**. Kubernetes only knows **my** image (`frontend:0.3.1`) |

Everything that mentions the port had to follow:

| File | Change |
|---|---|
| `Dockerfile` | `FROM nginxinc/nginx-unprivileged:1.27-alpine`, `EXPOSE 8080`, `HEALTHCHECK` → `localhost:8080` |
| `nginx.conf` | `listen 8080;` ← the line that really makes nginx listen |
| Deployment | `containerPort: 8080`, both probes on 8080, securityContext (`runAsUser: 101`...) |
| Service | `targetPort: 8080`, **`port: 80` kept** → the Ingress didn't change |
| NetworkPolicy | `port: 8080` (it filters the **pod's** port) |

Path of a request: Traefik → Service `:80` → `targetPort 8080` → nginx `listen 8080`.

`EXPOSE` and `containerPort` open nothing: they're documentation. nginx listens because of
`nginx.conf`.

My mistake: I built `0.3.0` **without** `--build-arg VITE_API_URL=/api`, so the JS called
`http://localhost:8000/api` → `net::ERR_CONNECTION_REFUSED` in the browser. Vite bakes the URL
in at **build time**. Fixed with `0.3.1`. Safer: `ARG VITE_API_URL=/api` as the Dockerfile default.

| Browser error | Meaning |
|---|---|
| `blocked by CORS policy` | the server answered, but refused to share it with the page |
| `net::ERR_CONNECTION_REFUSED` | **nothing** listens on that address/port |

Test pods must follow the rules too: in `enforce: restricted`, a plain `busybox` is refused, so
my `netpol-test` pod has its own securityContext (user `65534` = `nobody`, `sleep 3600`).

### Step 4: NetworkPolicies, default-deny ingress and egress

#### Ingress vs egress: the schema

An arrow **entering** a block = **ingress** of that block. An arrow **leaving** a block =
**egress** of that block. So every arrow is the egress of one block AND the ingress of another.

```text
  ns traefik                         ns devsecops
 ┌───────────┐                      ┌────────────┐
 │           │────── :8080 ────────►│  frontend  │   (no arrow out)
 │  Traefik  │                      └────────────┘
 │   pods    │                      ┌────────────┐                ┌────────────┐
 │           │────── :8000 ────────►│  backend   │──── :5432 ────►│  postgres  │   (no arrow out)
 └───────────┘                      └────────────┘                └────────────┘
                                          │
                                          │ :53 UDP + TCP
                                          ▼
                                    ns kube-system
                                    ┌────────────┐
                                    │  CoreDNS   │
                                    └────────────┘

  ✗ netpol-test / any new pod: no arrow in, no arrow out
  ✗ Internet: no arrow out of any pod
```

One example of each, on the backend block:

```yaml
# INGRESS: the arrow ENTERING the backend (Traefik → backend :8000)
# backend-network-policy.yaml
spec:
  podSelector:                  # the block: the backend pods (the ones PROTECTED)
    matchLabels:
      app: backend-deployment
  policyTypes: [Ingress]
  ingress:
    - from:                     # where the arrow comes FROM
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: traefik
          podSelector:
            matchLabels:
              app.kubernetes.io/name: traefik
      ports:
        - protocol: TCP
          port: 8000            # the backend's OWN port (where the arrow arrives)
```

```yaml
# EGRESS: the arrow LEAVING the backend (backend → postgres :5432)
# backend-egress-postgres.yaml
spec:
  podSelector:                  # the block: the backend pods (the ones LIMITED)
    matchLabels:
      app: backend-deployment
  policyTypes: [Egress]
  egress:
    - to:                       # where the arrow goes TO
        - podSelector:
            matchLabels:
              app: postgres
      ports:
        - protocol: TCP
          port: 5432            # the DESTINATION's port (postgres)
```

Same skeleton, three words change: `Ingress`/`Egress`, `ingress: - from:`/`egress: - to:`, and
what `port` means (my own port / the destination's port).

- **Only the side that starts a connection needs egress.** Replies go back automatically
  (Calico remembers the connection), no rule needed.
- One connection (backend → postgres) has **two doors**: the backend's egress + postgres's
  ingress. Both must be open. Replies postgres → backend: no rule.
- Ingress stops attackers from moving sideways. Egress stops them from **calling home**
  (downloading tools, reverse shell) and **sending data out**.

Who starts connections in my app:

| Pod | Starts connections to | Egress needed |
|---|---|---|
| Frontend | nobody (static; the `/api` calls come from the **browser**, through Traefik) | nothing |
| Backend | CoreDNS, then PostgreSQL | DNS 53 + PostgreSQL 5432 |
| PostgreSQL | nobody (only answers) | nothing |

#### Default-deny

```yaml
spec:
  podSelector: {}     # {} = ALL pods in the namespace, future ones too
  policyTypes:
    - Ingress         # (or Egress) and no rules → allows nothing
```

- Without it: a pod with no policy is **open to everyone** (`netpol-test`, any new pod).
- **Policies add up** (union of everything allowed). No order, no "deny" rule overriding an
  "allow". So default-deny + my allow policies = only my allowed flows.
- One file per direction: `default-deny-ingress.yaml`, `default-deny-egress.yaml`.

#### DNS: the trap of default-deny egress

To connect to `postgres-service`, the backend first asks **CoreDNS** for its IP. With
default-deny egress, that DNS request is blocked too → the backend can't even find postgres.

Finding the labels to write the rule:

```powershell
kubectl get pods -n kube-system -l k8s-app=kube-dns --show-labels   # pods: k8s-app=kube-dns
kubectl get svc -n kube-system kube-dns                             # 10.96.0.10, 53/UDP + 53/TCP
kubectl get namespace kube-system --show-labels                     # kubernetes.io/metadata.name=kube-system
```

`kubernetes.io/metadata.name=<name>` is added **automatically** to every namespace: that's
what a `namespaceSelector` uses.

```yaml
# backend-egress-dns.yaml
spec:
  podSelector:
    matchLabels:
      app: backend-deployment
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:          # in kube-system...
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:                # ...AND the CoreDNS pods (no "-": same item = AND)
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP               # normal DNS questions
          port: 53
        - protocol: TCP               # big answers
          port: 53
```

```yaml
# backend-egress-postgres.yaml
  egress:
    - to:
        - podSelector:                # podSelector alone = same namespace (devsecops)
            matchLabels:
              app: postgres           # the POD label, not the StatefulSet's
      ports:
        - protocol: TCP
          port: 5432
```

#### Each arrow of the schema and the policies that open it

| Arrow | Egress side (leaves) | Ingress side (enters) |
|---|---|---|
| Traefik → frontend :8080 | Traefik: no policy in `traefik`, open | `frontend-network-policy` |
| Traefik → backend :8000 | Traefik: open | `backend-network-policy` |
| backend → postgres :5432 | `backend-egress-postgres` | `postgres-network-policy` |
| backend → CoreDNS :53 | `backend-egress-dns` | CoreDNS: no policy in `kube-system`, open |

- Inside `devsecops`, both doors are closed by default, so an arrow needs **two** policies
  (backend → postgres).
- An arrow that crosses into another namespace only needs the policy on the `devsecops` side,
  because `traefik` and `kube-system` have no policies.
- Replies travel back on the same arrow: no arrow drawn, no rule needed.

#### My 7 policies in `devsecops`

| Policy | Type | Allows |
|---|---|---|
| `default-deny-ingress` | Ingress | nothing |
| `default-deny-egress` | Egress | nothing |
| `frontend-network-policy` | Ingress | Traefik → frontend :8080 |
| `backend-network-policy` | Ingress | Traefik → backend :8000 |
| `postgres-network-policy` | Ingress | backend → postgres :5432 |
| `backend-egress-dns` | Egress | backend → CoreDNS :53 |
| `backend-egress-postgres` | Egress | backend → postgres :5432 |

#### Testing

| Test | Expected |
|---|---|
| `curl.exe http://localhost/` and `/api/movies/` | `200` (`/api/movies/` = Traefik → backend → DNS → postgres in one request) |
| `netpol-test`: `nc -zv -w 2 postgres-service 5432` | `bad address` (no DNS) |
| `netpol-test`: `nc -zv -w 2 10.96.0.1 443` (API server) | timeout |
| `netpol-test`: `wget -T 3 http://example.com` | `bad address` |
| backend → `1.1.1.1:443` (Python socket) | timeout: only DNS + postgres allowed |

- A NetworkPolicy block = the request **hangs** → timeout or `504`/`503`. A `404` with a Django
  page means the network works (I got one from a stray `` ` `` in the URL: `/api/movies/%60/`).
- The backend's health check does `Movie.objects.count()`: with postgres blocked it hangs → liveness
  fails → `CrashLoopBackOff`.

#### My mistakes

| Mistake | Symptom | Lesson |
|---|---|---|
| Copied `default-deny-ingress.yaml`, kept `name: default-deny-ingress` | `apply` **overwrote** the ingress policy (generation 2, type `[Egress]`) | the name is the object's identity. Dry run says `created` for new, `configured` for existing → `configured` on a new file = wrong name |
| Edited the name in VS Code without saving | file on disk still `backend-egress-dns` | kubectl reads the file **on disk**: `Ctrl+S` first |
| `-podSelector:` (no space) | `cannot unmarshal object into ... of type []v1.NetworkPolicyPeer` | `- ` (dash + space) starts a list item; `[]` in the error = it expected a list |
| `app: postgres-deployment` | (would select no pod, no error) | policies match **pod** labels: `Pod Template: Labels` in `kubectl describe`, not `Labels:` |
| `CrashLoopBackOff` right after fixing the policy | the pod didn't retry | back-off delay (up to 5 min): `kubectl rollout restart` retries now |
| Comment "this is the backend pod port" on `port: 53` | | in egress, `ports` = the destination's port |

Pod vs object labels in my app:

| App | Object label | Pod label (for policies) |
|---|---|---|
| PostgreSQL | `app=postgres-deployment` | `app=postgres` |
| Frontend | `app=frontend-deployment` | `app=frontend` |
| Backend | `app=backend-deployment` | `app=backend-deployment` |

#### NetworkPolicy vs RBAC

| | NetworkPolicy | RBAC |
|---|---|---|
| Controls | network traffic between pods (IP, port) | requests to the API server (`get`, `list`, `delete`...) |
| Applies to | **pods** (labels) | **identities** (users, groups, ServiceAccounts) |
| Enforced by | the CNI (Calico) | the API server |
| My tests | `nc` from `netpol-test` | `kubectl auth can-i --as=...` |

A pod gets RBAC rights only through its ServiceAccount. Both are needed: RBAC doesn't stop
data going to the Internet; NetworkPolicies don't stop a token from reading Secrets.
