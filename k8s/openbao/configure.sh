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

# DB dynamic password engine setup

# 7. Postgres roles: the 2 groups, and the user "openbao" that creates the temporary users
pg() { kubectl exec -i -n devsecops postgres-deployment-0 -- psql -U postgres -d movie_db -v ON_ERROR_STOP=1 -q; }

pg <<'SQL'
-- create the 3 roles, only if they don't exist (\gexec runs the text that the SELECT returns)
SELECT 'CREATE ROLE movie_owner NOLOGIN'      WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'movie_owner') \gexec
SELECT 'CREATE ROLE app_rw NOLOGIN'           WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_rw') \gexec
SELECT 'CREATE ROLE openbao LOGIN CREATEROLE' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'openbao') \gexec

-- movie_owner owns all the tables
GRANT USAGE, CREATE ON SCHEMA public TO movie_owner;
SELECT format('ALTER TABLE public.%I OWNER TO movie_owner', tablename) FROM pg_tables WHERE schemaname = 'public' \gexec

-- app_rw can only read and write rows, in today's tables...
GRANT USAGE ON SCHEMA public TO app_rw;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO app_rw;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO app_rw;
-- ...and in the future tables created by movie_owner
ALTER DEFAULT PRIVILEGES FOR ROLE movie_owner IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_rw;
ALTER DEFAULT PRIVILEGES FOR ROLE movie_owner IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO app_rw;

-- openbao can add members to the 2 groups, without getting their permissions
GRANT app_rw, movie_owner TO openbao WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
SQL


# On vault side: 
#enable db engine
# create a connection to our postgres server called movie-db: with the username: openbao 
# openbao is a role we created above with LOGIN attribute (it's a user), that can create roles, and add them to the two groups, each group with its own set of permissions)
# the connection also requires a password, randomly generated, seeded in postgres, use the same in openbao configu

# 8. Database engine at database/
grep -q '^database/' <<<"$engines" || bao secrets enable database

# The connection, only if it doesn't exist yet (after the rotation, only OpenBao knows the password)
if ! bao read database/config/movie-db >/dev/null 2>&1; then
  PW=$(openssl rand -hex 24)
  pg <<<"ALTER ROLE openbao PASSWORD '$PW';"
  printf '%s' "$PW" | bao write database/config/movie-db \
    plugin_name=postgresql-database-plugin \
    connection_url="postgresql://{{username}}:{{password}}@postgres-service.devsecops.svc:5432/movie_db?sslmode=disable" \
    username=openbao \
    password=- 
  unset PW
fi

# The recipes allowed to use this connection. We have two: app generates users in the app_rw group,
# and migrate generates users in movie_owner, which can change the shape of the tables.
# It's outside the "if", so it's updated even when the connection already exists
bao write database/config/movie-db allowed_roles=app,migrate,backup

# Change the lock: OpenBao replaces its own password, on both sides
bao write -f database/rotate-root/movie-db

# The recipe: how to create and delete a temporary user
# each vault read on /database/creds/<recipe-name, here we called it app>, will generate a fresh pair of random username and password, with a lease
bao write database/roles/app \
  db_name=movie-db \
  default_ttl=1h max_ttl=24h \
  revocation_statements='DROP ROLE IF EXISTS "{{name}}";' \
  creation_statements=- <<'SQL'
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT app_rw TO "{{name}}";
SQL


#9 migrations, which will use the same openbao user with LOGIN and CREATEROLE attributes, but will get its own recipe, and it's own kuberntes auth role with its own authorization policy
# 9. Migrations: their own recipe (HOW), policy (WHAT) and login (WHO)

# first, a new recipe in /database/roles called migrate, with the same db connection (movie-db that uses openboa role, we defined earlier)

bao write database/roles/migrate \
  db_name=movie-db \
  default_ttl=15m max_ttl=15m \
  revocation_statements='DROP ROLE IF EXISTS "{{name}}";' \
  creation_statements=- <<'SQL'
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT movie_owner TO "{{name}}";
ALTER ROLE "{{name}}" SET role = 'movie_owner';
SQL

# second: write a new policy for /database/creds/migrate, the policy name is migrator-read: this policy defined the autorization for the kubernetes auth role
bao policy write migrator-read - <<'POLICY'
path "database/creds/migrate" {
  capabilities = ["read"]
}
POLICY

# the kubernetes auth backend role has the service account that can access or authenticate to openbao or vault server, which is the migrator SA, in devsecops namespace, with openbao audience, with the access policy we just defined
bao write auth/kubernetes/role/migrator \
  bound_service_account_names=migrator \
  bound_service_account_namespaces=devsecops \
  audience=openbao \
  token_policies=migrator-read \
  token_ttl=15m token_max_ttl=15m



#==============================================
# This is the postgres job setup: I have already got the postgres job azure service principal and put in a kv secret file called backup in vault/openbao in secret/devsecops/backup
#==============================================

# create a read only policy on that secret file in that secret kv path
# 10. Backup job: may only read the Azure password

pg <<'SQL'
GRANT pg_read_all_data TO openbao WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
SQL


# this backup recipe can generate the credentials, cause it's reading the ticket engine
bao policy write backup-read - <<'POLICY'
path "secret/data/devsecops/backup" {
  capabilities = ["read"]
}
path "database/creds/backup" {
  capabilities = ["read"]
}
POLICY

bao write database/roles/backup \
  db_name=movie-db \
  default_ttl=15m max_ttl=15m \
  revocation_statements='DROP ROLE IF EXISTS "{{name}}";' \
  creation_statements=- <<'SQL'
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT pg_read_all_data TO "{{name}}";
SQL


bao write auth/kubernetes/role/backup \
  bound_service_account_names=backup \
  bound_service_account_namespaces=devsecops \
  audience=openbao \
  token_policies=backup-read \
  token_ttl=15m token_max_ttl=15m

echo "OpenBao configured."