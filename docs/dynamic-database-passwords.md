# Dynamic database passwords (Postgres + OpenBao)

## The whole idea in 30 seconds

Before: the backend logged in as `postgres` (superuser), with one password that never changes. every backend pod shares these credentials, if compromised, the attacker has access fully to the database.

Now: OpenBao creates a **temporary user** for the backend, valid 1 hour, with only the rights it needs.

```
OpenBao ──creates──▶ v-kubernet-app-1QjAy9 (LOGIN, VALID UNTIL +1h) ──member of──▶ app_rw
        ──deletes it when its lease ends
```

Why: if someone steals the password, it stops working soon. And that user can't delete tables.

---

## The map: 3 separate parts, connected

Three questions. Each one is configured in its own place:

| Question                                        | Where                              | In my project                             |
| ----------------------------------------------- | ---------------------------------- | ----------------------------------------- |
| **WHO** are you? (authentication)               | OpenBao: `auth/kubernetes/`        | the pod with the ServiceAccount `backend` |
| **WHAT** can you do in OpenBao? (authorization) | OpenBao: the policy `backend-read` | read `database/creds/app`                 |
| **HOW** is the user created? (database engine)  | OpenBao: `database/`               | a temporary user in `app_rw`              |

How they connect, each line points to the next one:

```
backend pod (ServiceAccount "backend")
   │  logs in with
   ▼
auth/kubernetes/role/backend     WHO:  this pod is accepted...
   │  gives
   ▼
policy backend-read              WHAT: ...and can read only this path
   │  allows
   ▼
database/creds/app               HOW:  the ticket machine
   │  uses the recipe
   ▼
database/roles/app               the SQL + how long it lives
   │  uses the connection
   ▼
database/config/movie-db         the address of postgres + the user "openbao"
   │  logs in to postgres and creates
   ▼
v-kubernet-app-...               member of the group app_rw
   │  gets its permissions from
   ▼
app_rw                           read and write the tables
```

The trick to not mix them: both sides of OpenBao have the **same shape**, a config and a role.

|                                          | `auth/kubernetes/` (who can come in)                        | `database/` (what it creates)              |
| ---------------------------------------- | ----------------------------------------------------------- | ------------------------------------------ |
| **config** = the other system to talk to | `auth/kubernetes/config`: the API server                    | `database/config/movie-db`: postgres       |
| **role** = the rule                      | `auth/kubernetes/role/backend`: which pod gets which policy | `database/roles/app`: which user to create |

They don't know each other. **The policy is the bridge between them.**

There are also 2 authorizations, one in each system:

- in OpenBao, the **policy** says which paths the pod can read
- in Postgres, the **GRANTs** of `app_rw` say what the user can do on the tables

---

## 1. Postgres: users and groups

In Postgres, everything is a ROLE. One attribute makes the difference:

- **user**: has the LOGIN attribute (it can log in to the postgres server) (don't forget, postgres is a client server architecture)
- **group**: has the NOLOGIN attribute (it only holds permissions)

A postgres user is not a user of my website: those are just rows in the `auth_user` table.

There are two kinds of "rights", don't mix them:

- **attributes**: what the role can do on the server (LOGIN, CREATEROLE, SUPERUSER)
- **permissions (GRANT)**: what it can do on the tables (read, write...)

### Who is who in my database

| Role                 | User or group?   | What it's for                                                                            |
| -------------------- | ---------------- | ---------------------------------------------------------------------------------------- |
| `postgres`           | user, superuser  | can do everything, the app should not use it                                             |
| `movie_owner`        | group            | owns the tables: can change their structure (for migrations, later)                      |
| `app_rw`             | group            | only read and write rows: the minimum the app needs                                      |
| `openbao`            | user, CREATEROLE | creates and deletes the temporary users. **Not a superuser**, and it can't read the data |
| `v-kubernet-app-...` | temporary user   | what Django logs in with, member of `app_rw`                                             |

Only the owner of a table can change or drop it. That's why I moved the tables from `postgres` to `movie_owner`.

### Reading the permissions (`\dp movies_movie`)

```
movie_owner=arwdDxt/movie_owner    app_rw=arwd/movie_owner
```

Read it like this: `who=what they can do/who gave it`

| Letter | Meaning                              |
| ------ | ------------------------------------ |
| `a`    | append: INSERT new rows              |
| `r`    | read: SELECT                         |
| `w`    | write: UPDATE rows                   |
| `d`    | DELETE rows                          |
| `D`    | TRUNCATE (empty the table)           |
| `x`    | REFERENCES (link other tables to it) |
| `t`    | TRIGGER (automatic actions)          |

---

## 2. OpenBao: the database engine

`database/` is the engine. It has these paths:

| Path                            | Think of it as     | What's inside                                          |
| ------------------------------- | ------------------ | ------------------------------------------------------ |
| `database/config/movie-db`      | the connection     | the address of postgres + the `openbao` user           |
| `database/roles/app`            | the recipe         | the SQL to create a user, and how long it lives        |
| `database/creds/app`            | the ticket machine | each read gives a fresh username + password            |
| `database/rotate-root/movie-db` | changing the lock  | OpenBao changes its own password, so no human knows it |

The recipe: OpenBao fills in the blanks `{{ }}`

```sql
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT app_rw TO "{{name}}";
```

The word "role" means 3 different things, be careful:

| "role"                                      | What it is                                             |
| ------------------------------------------- | ------------------------------------------------------ |
| postgres role `app_rw`                      | a user or a group in the database                      |
| openbao role `database/roles/app`           | the recipe to create a user                            |
| openbao role `auth/kubernetes/role/backend` | which pod can log in to OpenBao, and with which policy |

The policy `backend-read` only allows **reading** `database/creds/app` and the KV secret. Everything else is refused (least privilege).

**rotate-root (changing the lock):**

1. In postgres, I created the user `openbao` and gave it a password, I used a randomly generated $PW variable in my terminal.
2. In OpenBao, I wrote the same password in `database/config/movie-db`, so it can log in to postgres.
3. With `rotate-root`, OpenBao changes that password to a new one that only it knows, and also changes it in postgres. Mine doesn't work anymore.

---

## 3. Kubernetes: how Django gets the password

Client-server: the Agent is the client, OpenBao is the server.

1. The **injector** adds the Agent to the pod when it's created. That's all it does.
2. The **Agent** logs in to OpenBao with the ServiceAccount token.
3. OpenBao asks the API server "is this token real?", then gives the Agent its own OpenBao token.
4. The Agent reads `database/creds/app` (takes a ticket).
5. OpenBao creates the temporary user in Postgres, and answers with the username + password.
6. The Agent writes them in `/vault/secrets/db-creds`.
7. **Django reads this file at each new connection**, so a new password works without restarting Django.

`/vault/secrets` is in the RAM of the node, and only the containers of this pod that mount it can see it. Never on disk, and gone with the pod.

Network: OpenBao connects to Postgres, so Postgres needs an **ingress** rule for it (port 5432). The answer comes back by itself.

---

## 4. The exact steps I did, in order

Each step needs the one before it.

### Part A: on the postgres side (prepare the groups and the `openbao` user)

Open psql as the superuser:

```bash
kubectl exec -it -n devsecops postgres-deployment-0 -- psql -U postgres -d movie_db
```

**A1. Create the 2 groups**

```sql
CREATE ROLE movie_owner NOLOGIN;
CREATE ROLE app_rw NOLOGIN;
```

**A2. Give the tables to `movie_owner`** (done for each of the 14 tables)

```sql
GRANT USAGE, CREATE ON SCHEMA public TO movie_owner;
ALTER TABLE movies_movie OWNER TO movie_owner;
```

**A3. Give `app_rw` its permissions** (read and write rows, nothing else)

```sql
GRANT USAGE ON SCHEMA public TO app_rw;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO app_rw;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO app_rw;
```

Sequences are the counters that give the next id to a new row. I also set the "default privileges", so future tables created by `movie_owner` get the same permissions.

**A4. Create the user `openbao`, and let it add members to the 2 groups**

```sql
CREATE ROLE openbao LOGIN CREATEROLE;
GRANT app_rw      TO openbao WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
GRANT movie_owner TO openbao WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
```

`ADMIN TRUE`: it can add members. `INHERIT FALSE, SET FALSE`: it doesn't get the permissions itself.

**A5. Give `openbao` its first password** (`$PW`, from my terminal)

```bash
kubectl exec -i -n devsecops postgres-deployment-0 -- psql -U postgres -d movie_db -v pw="$PW" <<'SQL'
ALTER ROLE openbao PASSWORD :'pw';
SQL
```

### Part B: the network (let OpenBao reach postgres)

**B1.** NetworkPolicy `postgres-ingress-openbao`: allows the OpenBao server pods to reach postgres on port 5432. Without it, part C can't connect.

### Part C: on the OpenBao side, the database engine (HOW the user is created)

All these commands run inside the OpenBao pod, so they start with:

```bash
kubectl exec -n openbao openbao-0 -- env BAO_TOKEN="$BAO_TOKEN" <the bao command>
```

**C1. Turn on the engine**

```bash
bao secrets enable database
```

**C2. The connection** (needs A5: the same password, and B1: the network)

```bash
bao write database/config/movie-db \
  plugin_name=postgresql-database-plugin \
  connection_url="postgresql://{{username}}:{{password}}@postgres-service.devsecops.svc:5432/movie_db?sslmode=disable" \
  username=openbao \ #the openbao super user we created on postgres that's the admin of the two groups and has the ATTRIBUTES login and CreateRole
  password="$PW" \
  allowed_roles="app" # we said that /database role is the "recipe" that generates the credentials, review table of diff roles
```

**C3. Change the lock** (explained in section 2)

```bash
bao write -f database/rotate-root/movie-db #rotate the password on both sides, on openbao and in postgres
```

**C4. The recipe** (needs A1: it puts the user in `app_rw`)

This one reads the SQL from my terminal, so it needs `kubectl exec -i`:

```bash
bao write database/roles/app \
  db_name=movie-db \ # the database anme
  default_ttl=1h \
  max_ttl=24h \
  revocation_statements='DROP ROLE IF EXISTS "{{name}}";' \ #when it expires, define the revocation strategy, drop the roles when it expires.
  creation_statements=- <<'SQL' # this is the creation statement, between 'SQL' and SQL
CREATE ROLE "{{name}}" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';
GRANT app_rw TO "{{name}}";
SQL
```

**C5. Test: take a ticket by hand** (it shows a password, but a temporary one)

```bash
bao read database/creds/app
```

### Part D: on the OpenBao side, the access of the pod (WHO + WHAT)

**D1. The policy = authorization** (needs C4: it allows the path of the recipe)

```bash
bao policy write backend-read - <<'POLICY'
path "secret/data/devsecops/backend" {
  capabilities = ["read"]
}
path "database/creds/app" {
  capabilities = ["read"]
}
POLICY
```

Where is it stored? In `sys/policies/acl/backend-read`. `sys/` is the part of OpenBao for its own settings, so the policy is **not** inside `database/` or `auth/kubernetes/`: it's between them. `bao policy write` goes to that path for me, I only choose the name.

Don't mix the 2 kinds of paths:

- `sys/policies/acl/backend-read`: where the policy **is stored**
- `database/creds/app`, written inside it: what the policy **allows**

A policy alone does nothing. It works when a role gives it to someone: `token_policies=backend-read` in D2, by its name.

To read it again: `bao policy read backend-read`

**D2. The Kubernetes auth = authentication.** I already had it from the KV secrets, so nothing to change:

```bash
bao auth enable kubernetes
bao write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443"
bao write auth/kubernetes/role/backend \
  bound_service_account_names=backend \
  bound_service_account_namespaces=devsecops \
  audience=openbao \
  token_policies=backend-read \
  token_ttl=1h token_max_ttl=4h
```

Read the role like a sentence: "a pod with the ServiceAccount `backend`, in the namespace `devsecops`, gets the policy `backend-read`". **`token_policies` is the line that connects WHO to WHAT.**

### Part E: on the Kubernetes side (use the credentials)

**E1. In `backend.yaml`, the annotations:** the Agent takes a ticket and writes it in a file (needs D1 and D2)

```yaml
vault.hashicorp.com/agent-inject-secret-db-creds: "database/creds/app"
vault.hashicorp.com/agent-inject-template-db-creds: |
  {{- with secret "database/creds/app" -}}
  username={{ .Data.username }}
  password={{ .Data.password }}
  {{- end -}}
```

**E2. In the Django code, `config/dynamic_postgres/base.py`:** reads that file at each new connection.

**E3. In `backend.yaml`, the env variables:** turn on E2 and tell it where the file is

```yaml
- name: DATABASE_ENGINE
  value: config.dynamic_postgres
- name: DATABASE_CREDS_FILE
  value: /vault/secrets/db-creds
```

### If it breaks, which part is it?

| What I see                                            | Look at                                       |
| ----------------------------------------------------- | --------------------------------------------- |
| OpenBao can't connect to postgres                     | B1 (network) or C2 (connection)               |
| the Agent can't log in                                | D2 (WHO): ServiceAccount, namespace, audience |
| the Agent logs in but gets `permission denied`        | D1 (WHAT): the policy                         |
| OpenBao can't create the user                         | A4 (rights of `openbao`) or C4 (the SQL)      |
| Django logs in but gets `permission denied for table` | A3 (GRANTs of `app_rw`)                       |

---

## 5. When does a password stop working?

Two locks:

| Lock            | Who      | How                                                |
| --------------- | -------- | -------------------------------------------------- |
| the **lease**   | OpenBao  | a timer: at the end it deletes the user            |
| **VALID UNTIL** | Postgres | a date: after it, the password is refused at login |

- The **Agent** renews the lease. When it can't anymore, it takes a new ticket.
- **OpenBao** deletes the user when the lease ends. I can also do it now with `bao lease revoke`.
- Why two? If OpenBao is down or sealed, it can't delete anything, but the date still works.
- VALID UNTIL is only checked at login: a connection already open stays open.

---

## 6. Things that surprised me

- **My expired user could still log in.** My laptop was asleep, so the OpenBao timer was paused. And `127.0.0.1` inside the postgres pod is `trust`: no password asked, so the date was never checked.
- **2 users for one pod.** There are 2 Agents: the init one (before Django) and the sidecar (next to Django). Each takes a ticket.
- **The username says who asked**: `v-root-...` (me with the root token), `v-kubernet-...` (a pod).
- **Testing with the root token proves nothing**, it can do everything. Test with a token that has only the backend's policy.

---

## 7. Commands to check that it works

See the users and groups, then who is member of what:

```bash
kubectl exec -n devsecops postgres-deployment-0 -- psql -U postgres -d movie_db -c '\du' -c '\drg'
```

See the username the Agent wrote (never print the password):

```bash
kubectl exec -n devsecops deployment/backend-deployment -c backend -- sh -c 'grep username /vault/secrets/db-creds'
```

Ask Django which user it is:

```bash
kubectl exec -n devsecops deployment/backend-deployment -c backend -- python manage.py shell -c "from django.db import connection as c; cur = c.cursor(); cur.execute('SELECT current_user'); print(cur.fetchone())"
```

Restart only the Agent, to get a new user while Django keeps running:

```bash
kubectl exec -n devsecops deployment/backend-deployment -c vault-agent -- kill 1
```

Delete all the temporary users now (the app stops working until the Agent takes a new ticket):

```bash
kubectl exec -n openbao openbao-0 -- env BAO_TOKEN="$BAO_TOKEN" bao lease revoke -prefix database/creds/app
```

---

## Still to do

- [ ] put the database engine setup in `configure.sh` (today it only exists in my cluster)
- [ ] remove the old `postgres` password from the backend
- [ ] migrations with their own temporary user, in `movie_owner`
