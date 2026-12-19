# first we used the root token to log in to openbao, created /secret with the kv engine, which is a kv store in bao, so /secret is a kv mount
# bao secrets enable -path=secret kv-v2 : so here we enable a kv store in /secret
# the we put the secret where we want in the kv mount: bao kv put -mount=secret devsecops/backend SECRET_KEY=- : kv: key value store: 
#-mount=secret: the kv mount we created
# devsecops/backend: devsecops is just a folder we created
# backend is the secret itself, but it's like a file, it can contain many key value pairs!
# also we have to enable kuberntes auth: a policy for the backend role after authentication to allow only reading. 

#secret/                     ← mount
  #devsecops/                ← folder (just a name prefix)
    #backend                 ← the secret (like a file)
      #SECRET_KEY = ...          ← key = value
      #DATABASE_PASSWORD = ...   ← key = value (what you're adding)



#!/usr/bin/env bash
# Configure OpenBao for the movie catalog. Run it after init + unseal.
# It can be run again safely: it skips what already exists and never overwrites the backend's key.
#
# Usage (from the repository root, with Git Bash or any bash):
#   BAO_TOKEN=<root token> bash k8s/openbao/configure.sh
set -euo pipefail
: "${BAO_TOKEN:?set BAO_TOKEN (the root token) first}"

# Run "bao" inside the OpenBao pod with kubectl exec, sending the token with each command (no login session)
bao() { kubectl exec -i -n openbao openbao-0 -- env BAO_TOKEN="$BAO_TOKEN" bao "$@"; }

# 1. Audit log: declared in the server config (values.yaml). Here we only check it's there
audits=$(bao audit list)
grep -q '^file/' <<<"$audits" || { echo "No audit device: check server.standalone.config in values.yaml"; exit 1; }

# 2. KV v2 engine at secret/ (normal mode starts with no engine)
engines=$(bao secrets list)
grep -q '^secret/' <<<"$engines" || bao secrets enable -path=secret kv-v2

# 3. Policy: the backend may only read its own secret (least privilege)
bao policy write backend-read - <<'POLICY'
path "secret/data/devsecops/backend" {
  capabilities = ["read"]
}
path "database/creds/app" {
  capabilities = ["read"]
}
POLICY

# 4. Kubernetes auth: OpenBao checks the pods' JWTs with the API server (TokenReview)
methods=$(bao auth list)
grep -q '^kubernetes/' <<<"$methods" || bao auth enable kubernetes
bao write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443"

# 5. Role: SA devsecops/backend, with a JWT made for OpenBao (audience) -> policy backend-read, 1h tokens
bao write auth/kubernetes/role/backend \
  bound_service_account_names=backend \
  bound_service_account_namespaces=devsecops \
  audience=openbao \
  token_policies=backend-read \
  token_ttl=1h token_max_ttl=4h

# 6. The backend's SECRET_KEY, only if OpenBao doesn't have it yet (a new key would log every user out)
if ! bao kv get -mount=secret devsecops/backend >/dev/null 2>&1; then
  if kubectl get secret backend-secret -n devsecops >/dev/null 2>&1; then
    # Migration: keep the key from the old Kubernetes Secret, so existing logins stay valid
    kubectl get secret backend-secret -n devsecops -o jsonpath='{.data.SECRET_KEY}' | base64 -d \
      | bao kv put -mount=secret devsecops/backend SECRET_KEY=-
  else
    # Fresh install: generate a random key inside the OpenBao pod; it never leaves the cluster or shows on screen
    kubectl exec -n openbao openbao-0 -- env BAO_TOKEN="$BAO_TOKEN" sh -c \
      'head -c 48 /dev/urandom | base64 | tr -d "\n" | bao kv put -mount=secret devsecops/backend SECRET_KEY=-'
  fi
fi

# DATABASE_PASSWORD: copied from postgres-secret (it must be the password Postgres really uses: never generate one)
if ! bao kv get -mount=secret -field=DATABASE_PASSWORD devsecops/backend >/dev/null 2>&1; then
  if kubectl get secret postgres-secret -n devsecops >/dev/null 2>&1; then
    kubectl get secret postgres-secret -n devsecops -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d \
      | bao kv patch -mount=secret devsecops/backend DATABASE_PASSWORD=- # - : what flows from the pipe
  else
    echo "postgres-secret not found in devsecops: create it first (see k8s/examples/)"; exit 1
  fi
fi


echo "OpenBao configured."
