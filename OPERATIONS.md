# Operations & Troubleshooting

Reference for upgrading and troubleshooting the Glia OpenProject deployment
(`project.glia.org`). Read this before upgrading or debugging — it captures
hard-won specifics of this setup that are not obvious from the chart alone.

## Current baseline (as of last session)

- **OpenProject 18.0.3**, image `ghcr.io/gliax/openproject:18.0.3-vtodo2`
  (upstream `openproject/openproject:18.0.3` + the
  `openproject-meeting_markdown_export` plugin pinned to commit b94d154 + the
  iCal VTODO export patch; Ruby 4.0.10, Rails 8.1.4.1, hocuspocus v4.7.1).
- Database: DigitalOcean managed **PostgreSQL 17.12**, connected via the
  **direct endpoint (:25060/openproject_glia)** — the 18 migration installed
  **pgvector 0.8.7** in `pg_catalog`. Current data (post-upgrade):
  356 migrations, 261 public tables, 1339 work packages, 107 projects,
  425 attachments (422 pre-existing + 3 report/list attachments added to #1488),
  90 users, 8216 journals.
- Post-18 admin state: all 25 statuses have categories (see "18.0 upgrade
  notes"); one migrated Task variant `Task without Approved by ` (variant id
  14; **DB name has a trailing space**) is used by 105 projects / 899 Task work
  packages. Lists: `~/workspace/glia-server/openproject-task-without-approved-by-2026-12-22.csv`
  and `...-projects-2026-12-22.csv` (also attached to WP #1488).
- Deployed in namespace `openproject` on DOKS cluster **`k8s-glia1`**
  (kubeconfig context `do-tor1-k8s-glia1`).
- Pod healthy at `replicas=1`, `strategy: Recreate`, running on its **own
  dedicated node** — selected by label `glia.workload=openproject`, whose taint
  keeps every other workload off it (see "Dedicated node" below).
- Memory: request 1Gi / limit **8Gi**; puma workers=1, GoodJob threads=5.
  Measured ~**2.1 GiB** RSS shortly after the 18.0.3 boot (was ~3.6 GB
  pre-upgrade). Monitor over the first days; 18.0.x can change memory use
  under load.
- Attachments up to **100 MB** (ingress `proxy-body-size: 100m` + OpenProject
  `attachment_max_size=102400` KB — rule 12).
- TLS via cert-manager `letsencrypt-prod`, cert valid (renews automatically).

## Architecture at a glance

| Thing | Value |
|---|---|
| Cluster | DigitalOcean DOKS `k8s-glia1` (2 nodes: `pool-f971mwbjk-372vs6`, `-372vst`) |
| Public DNS | `*.glia.org` → `159.203.50.191` = `office.emlondon.ca` = ingress-nginx LoadBalancer |
| Ingress | class `nginx`; **cluster-direct** (NO reverse proxy on `auth.emlondon.ca`) |
| TLS | cert-manager, `cluster-issuer: letsencrypt-prod`, HTTP-01 |
| Database | DigitalOcean managed PostgreSQL 17.12 `db-postgresql-tor1-15038-…:25060/openproject_glia` — **direct endpoint** since 2026-12-22 (the `:25061/openproject_pool` transaction pool broke prepared statements after the 18 migration; see 18.0 notes) |
| Image | `ghcr.io/gliax/openproject:<ver>` (public package) = upstream all-in-one + plugin |
| Secrets | GitHub Actions repo secrets → K8s Secret `openproject-secrets` (never in git) |
| Assets | PVC `openproject-assets` (RWO, `do-block-storage`, `helm.sh/resource-policy: keep`), node-pinned |
| Old Docker host | `auth.emlondon.ca` (`mail.emlondon.ca`, `174.138.112.166`) — the previous Docker deployment, now **OFF** |

The all-in-one image runs **puma + GoodJob (configured 5 threads) + hocuspocus + memcached + caddy + postfix** under one supervisord.

## The non-obvious rules (read before touching anything)

1. **The image MUST run as root.** The all-in-one entrypoint checks the external DB via `su postgres -c "psql …"` and runs supervisord as root. If the Dockerfile ends with `USER app`, the pod crash-loops with `su: Authentication failure` → `Unable to contact postgres`. Always finish the Dockerfile with `USER root`.
2. **17.6+ aborts on the default `SECRET_KEY_BASE`.** The image ships `SECRET_KEY_BASE=OVERWRITE_ME`; OpenProject 17.6.0 refuses to boot if it's still that value. Set **both** `OPENPROJECT_SECRET_KEY_BASE` **and** the raw `SECRET_KEY_BASE` from the Secret (the check reads the raw one). Both already wired in `templates/deployment.yaml`.
3. **Probes must send the Host header.** OpenProject validates the HTTP Host (from `OPENPROJECT_HOST__NAME`); a kubelet probe to the pod IP gets HTTP 400. `readinessProbe`/`livenessProbe` use `httpHeaders: [{name: Host, value: project.glia.org}]`.
4. **Disable ingress ssl-redirect.** ingress-nginx's default ssl-redirect 308's the cert-manager HTTP-01 challenge (which arrives over plain HTTP) → TLS never issues. `nginx.ingress.kubernetes.io/ssl-redirect: "false"` (OpenProject still forces HTTPS at the app layer).
5. **Memory is the tightest constraint.** The all-in-one is memory-hungry; steady state ≈ 3.6 GB (3 Rails processes). It now runs on a **dedicated node** (rule 11) so the 8Gi limit is honorable. Puma workers=1 / GoodJob threads=5 trim the footprint.
6. **Use Deployment `strategy: Recreate`.** Single replica + RWO PVC: RollingUpdate tries two pods at once ⇒ resource contention / Multi-Attach. Recreate kills the old pod first, then starts the new one (brief downtime).
7. **Pin the image tag + converge on the upstream lockfile.** `FROM openproject/openproject:<ver>` (pinned; the `:17` tag is moving). Do NOT ship a `Gemfile.lock` — `bundle install` converges on the image's own lockfile so rails stays at the OpenProject-supported version.
8. **Keep `.helmignore`.** Helm has no default ignore; without it helm packages `.git/` and fails ("chart file … larger than 5242880") if any git object exceeds 5 MB.
9. **No concurrent helm operations.** Concurrent deploys (CI + manual, or multiple pushes) corrupt the release ("another operation is in progress" / pending-rollback). `deploy.yml` has a `concurrency` group; never run a local `helm` command while CI is deploying.
10. **Re-pushing the same tag won't re-pull.** The chart uses `imagePullPolicy: IfNotPresent`, so the node caches by tag — always publish a **new unique tag** for every rebuild (do not reuse/re-push `:18.0.3-vtodo2`). The unique tag also avoids a mandatory ~3 GB pull on every pod restart.
11. **OpenProject runs on its own dedicated node.** The pod selects node label `glia.workload=openproject` and tolerates the matching taint; that taint keeps **all other workloads off** the node (only DaemonSets like cilium/csi/kube-proxy remain). This is why a small instance gets the whole 8 GB. The label+taint live on the **node/pool**, not the chart — if the node is ever replaced you must re-apply them (see "Dedicated node" below). The chart also keeps a `node.kubernetes.io/memory-pressure` toleration as a safety net.
12. **Attachment uploads are capped at two layers.** ingress-nginx `proxy-body-size` (**defaults to `1m`** — the usual "~1 MB" culprit) and OpenProject `attachment_max_size` (KB; image default 5120 = 5 MB). Both are currently **100 MB** (`100m` / `OPENPROJECT_ATTACHMENT_MAX_SIZE=102400`). A ConfigMap-only change reaches a running pod only via the `checksum/config` rollout annotation.

## Dedicated node (OpenProject's own node)

OpenProject runs on a **dedicated node** so it gets the whole machine and nothing
else competes for RAM. Mechanism: **label + taint** on the node, matching
`nodeSelector` + `toleration` in the chart.

```bash
# 1. grow the pool (or add a pool), then dedicate the node:
kubectl label node <node> glia.workload=openproject
kubectl taint node <node> glia.workload=openproject:NoSchedule
# 2. the chart selects that label and tolerates the taint — just deploy:
helm upgrade --install openproject . -n openproject      # or push to main
```

- The taint keeps normal workloads off the node. DaemonSets still run there
  (cilium, csi-do-node, kube-proxy, node-exporter, do-node-agent ≈ 300–400 MB).
- The assets PVC is **region-scoped** (`region In [tor1]`), so it follows the pod
  onto the new node. `Recreate` = a single mount, so the move is safe (a transient
  `Multi-Attach` error during detach/attach is normal and resolves on its own).
- Moving nodes costs ~3–5 min downtime (Recreate + volume reattach + Rails boot).
- **Fragile bit:** the label/taint live on the *node*, not the chart. If the node
  is recycled you must re-apply them — or better, move them onto a **dedicated
  node pool** so they survive:
  `doctl kubernetes cluster node-pool create k8s-glia1 --name openproject --size s-4vcpu-8gb --count 1 --label glia.workload=openproject --taint "glia.workload=openproject:NoSchedule"`

## Upgrading OpenProject

```bash
# 1. Pick the target (latest stable on Docker Hub; -rc/dev are NOT stable)
curl -s 'https://hub.docker.com/v2/repositories/openproject/openproject/tags?page_size=100&ordering=last_updated' \
  | jq -r '[.results[].name | select(test("^(17|18|19)\\d*\\.\\d+\\.\\d+$"))] | sort_by(split(".")|map(tonumber))|last'
```

**2. Backup FIRST (and verify both DB and assets).** Keep backups outside the
repo dir, mode 600. Use a file inside the pod and `cat` it out (a raw pipe can
truncate); use a compressed assets tar and verify checksums.

```bash
POD=$(kubectl -n openproject get pod -l app.kubernetes.io/name=openproject -o jsonpath='{.items[0].metadata.name}')
DEST="$HOME/workspace/glia-server/openproject-upgrade-$(date +%F)" # private, not the chart dir
mkdir -p "$DEST" && chmod 700 "$DEST"

# DB — write to a file inside the pod, then stream it out
kubectl -n openproject exec "$POD" -- sh -c 'pg_dump --format=custom --no-owner "$DATABASE_URL" > /tmp/op.dump'
kubectl -n openproject exec "$POD" -- cat /tmp/op.dump > "$DEST/openproject-db-$(date +%F).dump"
kubectl -n openproject exec "$POD" -- rm -f /tmp/op.dump
# VERIFY: TABLE DATA count should match public tables (~261 on 18.0.3)
pg_restore --list "$DEST"/openproject-db-*.dump | grep -c 'TABLE DATA'
pg_restore --data-only --file /dev/null "$DEST"/openproject-db-*.dump   # must exit 0
sha256sum "$DEST"/openproject-db-*.dump | tee "$DEST/db.sha256"

# Assets — gzip inside the pod; verify tar and checksums (a raw tar stream once came out short)
kubectl -n openproject exec "$POD" -- sh -c 'tar czf - -C /var/openproject/assets .' > "$DEST/openproject-assets-$(date +%F).tar.gz"
tar -tzf "$DEST"/openproject-assets-*.tar.gz > /dev/null
sha256sum "$DEST"/openproject-assets-*.tar.gz | tee "$DEST/assets.sha256"
```

Also save the non-secret Helm baseline (`helm get values --all`, `helm get manifest`)
and record DO daily backups (`doctl databases backups <cluster-id>`).
Rehearse restoring the DB into a scratch PostgreSQL 17 and running the new image
against it before touching production.

**3. Build the new image before the chart bump reaches `main`.**

```bash
# Edit Dockerfile: FROM openproject/openproject:<NEW_VER> (keep the plugin ref pinned;
# ensure the Dockerfile still ends with USER root, has the build-dep apt line,
# and ships no Gemfile.lock).
git checkout -b upgrade/<ver>
git commit -am "Upgrade OpenProject <OLD> -> <NEW>"
git push -u origin upgrade/<ver>
gh workflow run build-image.yml --repo GliaX/openproject --ref upgrade/<ver> -f tag=<NEW_VER>-vtodoN
gh run watch <run-id> --repo GliaX/openproject
# verify the published tag before merging
```

Do NOT push the chart bump to `main` first: `deploy.yml` auto-deploys on push
to `main` and would fail if the image isn't published yet.

**4. Update the chart:** `Chart.yaml` `version` (bump), `appVersion`, and
`values.yaml` `image.tag` → `<NEW_VER>`. Keep the tag unique; `imagePullPolicy`
is `IfNotPresent` (a re-pushed tag won't re-pull).

**5. Deploy:** merge the branch to `main` (deploy.yml runs, concurrency-controlled,
`--atomic --timeout 10m`) — the pod auto-runs `db:migrate` on boot. Watch:

```bash
helm -n openproject history openproject
kubectl -n openproject rollout status deploy/openproject
kubectl -n openproject logs deploy/openproject | grep -iE 'migrat|Database setup|Booting Puma|exited'
curl -sS -o /dev/null -w '%{http_code}\n' https://project.glia.org/
```

If it fails, `helm uninstall openproject` + `helm install openproject . -n openproject` (the assets PVC and the app Secret/Cert survive — see Recovery), **then restore the DB dump if migrations half-ran** — do not simply point the old image at a migrated database. See "Rollback" below.

## 18.0 upgrade notes (17.6.0 -> 18.0.3, 2026-12-22)

- **PostgreSQL / pgvector:** staying on DO PostgreSQL 17.12 is supported. The
  18 migration creates `vector` in `pg_catalog`; the non-superuser app role
  `openproject_glia` is allowed to do this on DO managed PostgreSQL. The AIO
  `PGVERSION=18` startup check only applies to the bundled local DB
  (`DATABASE_URL` empty or `127.0.0.1`); our external DB bypasses it. A DO
  PG17→18 migration is a separate task.
- **Schema / deploy:** 209 -> 356 migrations, 203 -> 261 public tables, max
  migration `20261127145724`; `vector` 0.8.7 installed. Production deploy of
  chart `0.1.2` / app `18.0.3` (revision 20, image digest
  `sha256:9b062449b1a4cd9dc7677775521a6cd5b8d1da11c41d5c705d7f49d8a657d289`)
  completed 2026-12-22. Journals 7811 -> 8216 (+405); `Meetings::SyncJournalsJob`
  logged transient `PG::UniqueViolation` retries while syncing but finished;
  no unfinished GoodJob rows remained. (Rehearsal: 7788 -> 8193.)
- **DB connection fix (2026-12-22):** after the DDL migrations, creating an
  attachment through the API returned HTTP 500
  `ActiveRecord::PreparedStatementCacheExpired: cached plan must not change
  result type`. It came from the DO **transaction-mode connection pool**
  (`:25061/openproject_pool`) holding stale server-side prepared statements;
  restarting the app pod did not clear it. Switched `DATABASE_URL` to the
  **direct endpoint** (`:25060/openproject_glia`) in GitHub + K8s secrets and
  restarted; attachment uploads immediately returned 201 (WP #1488 attachments
  918-920). Connection count was ~37/100 before the switch, so direct
  connections fit easily. If returning to the pool, use session mode or disable
  Rails prepared statements. Also note direct connection avoids this class of
  post-migration cache errors.
- **Status categories:** 18 requires every status to have a category
  (`to_do`, `in_progress`, `closed`). Migration only auto-sets closed statuses.
  On 2026-12-22 the remaining statuses were assigned: To-do = New, In
  specification, Specified, Confirmed, To be scheduled, Scheduled; In progress
  = In progress, Developed, In testing, Tested, Test failed, On hold, First
  article inspection, 10–90 inspection statuses; Closed = Closed, Rejected,
  Final inspection (auto). This also keeps the VTODO export's status mapping
  correct (uncategorized in-progress statuses would export as NEEDS-ACTION).
- **Type variant migration:** 18 created a `created_by_migration` Task variant
  `Task without Approved by ` (variant id 14; **trailing space in DB name**)
  used by **105 projects / 899 Task work packages**. Review it in Work package
  types administration before switching/deleting anything. Lists:
  `~/workspace/glia-server/openproject-task-without-approved-by-2026-12-22.csv`
  and `...-projects-2026-12-22.csv`.
- **GHCR build workflow issue (2026-12-22):** `build-image.yml` built 18.0.3
  successfully but `GITHUB_TOKEN` was denied pushing to `ghcr.io/gliax/openproject`
  (`denied: permission_denied: write_package`). The image was pushed manually
  from the same commit with a `write:packages` token
  (`gh auth token | docker login ghcr.io -u tareko --password-stdin`). Fix the
  package/repo link or add a `GHCR_TOKEN` repo secret to the workflow before
  relying on the Actions build path again.
- **Live verification (2026-12-22):** login 200, API v3 200, attachment #1
  sha256 matched backup, certificate Ready, pod healthy / 0 restarts, all 25
  statuses categorized, no unfinished jobs. Local rehearsal additionally
  verified meeting Markdown export, VTODO export and rollback to 17.6.0-vtodo2.
- **Integrations:** Meetings API durations are now ISO 8601 strings; Nextcloud
  integration requires Nextcloud >=33 and OpenProject Integration app >=3.3.0.
- **Rollback:** 18 migrations are forward-only. Rehearsed 2026-12-22: restore
  the verified DB dump into a fresh DB (as `doadmin` or with extension owners
  handled), restore assets from the tarball if needed, then deploy
  `17.6.0-vtodo2`. The app role has no CREATEDB; use
  `doctl databases connection <cluster-id> --show` for admin credentials.
  Restore into a new database and update `DATABASE_URL` if in doubt; never run
  17.6 against the migrated schema.
- Local rehearsal (2026-12-22) verified: image build + plugin + VTODO patch,
  migration, login/API/attachment sha256, VTODO, meeting Markdown export, and
  full rollback to 17.6.0-vtodo2. Outbound mail was captured by a local
  Mailpit on an internal-only Docker network.

## Troubleshooting (symptom → fix)

| Symptom | Cause | Fix |
|---|---|---|
| `su: Authentication failure` / `Unable to contact postgres` | Image runs as non-root | End Dockerfile with `USER root` (rule 1) |
| `web`/`worker` `exit status 1`, `INSECURE SECRET_KEY_BASE DETECTED` | 17.6+ check; raw SECRET_KEY_BASE = `OVERWRITE_ME` | Set `SECRET_KEY_BASE` env from Secret (rule 2) |
| `OOMKilled` (exit 137), restart loop | memory limit too low | raise `resources.limits.memory` to ≥4Gi (rule 5) |
| Pod `0/1` forever; probe log `HTTP 400` | probe lacks Host header | `httpHeaders: Host: project.glia.org` (rule 3) |
| New pod `Pending: Insufficient memory` during upgrade | RollingUpdate + RWO PVC | `strategy: Recreate` (rule 6) |
| Certificate `Ready=False`, challenge `wrong status code '308'` | ssl-redirect intercepts ACME | `nginx.ingress.kubernetes.io/ssl-redirect: "false"` (rule 4) |
| Certificate `Ready=False`, challenge `wrong status code '404'` | DNS still pointing at old host / not propagated | confirm `dig project.glia.org` = `159.203.50.191`; wait for TTL (3h) |
| `UPGRADE FAILED: another operation … in progress` | concurrent/stuck helm op | see Recovery below |
| `chart file … larger than the maximum file size 5242880` | missing `.helmignore`; big file in tree | keep `.helmignore`; never put backups/binaries in the chart dir |
| Uploads fail at ~1 MB (HTTP 413) | ingress-nginx `client_max_body_size` defaults to `1m`; Ingress has no `proxy-body-size` | set `nginx.ingress.kubernetes.io/proxy-body-size: "100m"` (chart does) |
| Uploads fail below the ingress limit | OpenProject `attachment_max_size` (KB) too low | set `OPENPROJECT_ATTACHMENT_MAX_SIZE` (KB) in the ConfigMap — `102400` = 100 MB |
| Attachment upload returns HTTP 500 `ActiveRecord::PreparedStatementCacheExpired: cached plan must not change result type` | DO **transaction pool** (`:25061/openproject_pool`) has stale prepared statements after schema migrations | use the **direct endpoint** (`:25060/openproject_glia`) in `DATABASE_URL` (done 2026-12-22); or session pool / disable Rails prepared statements |
| New pod `Pending: … untolerated taint node.kubernetes.io/memory-pressure` | node memory overcommitted; kubelet tainted the (pinned) node | chart tolerates the taint (rule 11); **root fix is right-sizing pod memory** — limit is 8Gi on an 8GB node |
| Config/env change has no effect after a deploy | a ConfigMap change doesn't alter the Deployment spec → no rollout | chart's `checksum/config` annotation rolls the pod; else `kubectl rollout restart deploy/openproject` |

## Recovery: stuck/corrupted helm release

```bash
helm -n openproject history openproject      # look for pending-*/failed
helm -n openproject uninstall openproject     # PVC is KEPT (resource-policy), Secret+Cert survive
helm install openproject . -n openproject \
  --set persistence.assets.existingClaim=openproject-assets   # reuse kept PVC
```
The app `Secret` (`openproject-secrets`) and cert-manager `Certificate` are **not** helm-managed, so they survive an uninstall. Only Deployment/Service/Ingress/ConfigMap are recreated.

## Common commands

```bash
# State
kubectl -n openproject get pod,deploy,pvc,ingress,certificate
helm -n openproject list
helm -n openproject history openproject

# Logs / shell
kubectl -n openproject logs deploy/openproject --tail=50
kubectl -n openproject exec -it deploy/openproject -- bash
kubectl -n openproject exec deploy/openproject -- sh -c 'psql "$DATABASE_URL" -c "select version();"'

# CI
gh run list --repo GliaX/openproject --workflow deploy.yml
gh run watch <id> --repo GliaX/openproject

# TLS
kubectl -n openproject get certificate,challenge,order

# Restore assets into the PVC (after a reinstall that lost it)
kubectl -n openproject apply -f - <<EOF        # temp pod on the pinned node
apiVersion: v1
kind: Pod
metadata: {name: assets-migrate, namespace: openproject}
spec:
  nodeSelector: {kubernetes.io/hostname: pool-f971mwbjk-372vs6}
  restartPolicy: Never
  containers:
    - name: a
      image: alpine:3
      command: [sleep, "3600"]
      volumeMounts: [{name: v, mountPath: /mnt/assets}]
  volumes:
    - name: v
      persistentVolumeClaim: {claimName: openproject-assets}
EOF
kubectl -n openproject wait --for=condition=Ready pod/assets-migrate --timeout=120s
kubectl cp ./assets.tar openproject/assets-migrate:/tmp/a.tar
kubectl -n openproject exec assets-migrate -- tar xf /tmp/a.tar -C /mnt/assets
kubectl -n openproject delete pod assets-migrate --wait=false
```

## Secrets & security

- All secrets live in **GitHub Actions repo secrets** → `openproject-secrets` K8s Secret: `DATABASE_URL`, `SECRET_KEY_BASE`, `ENTERPRISE_TOKEN_RB` (the "free enterprise mode" shim, mounted read-only at `/app/app/models/enterprise_token.rb`), `DIGITALOCEAN_ACCESS_TOKEN` (for the deploy workflow's doctl).
- The ghcr image is **public and secret-free** — safe (the enterprise token is mounted via Secret, not baked in). Package visibility is UI-only on GitHub (no API); it was set public once.
- **Past incident (resolved):** a DB dump + assets tarball were accidentally committed to this **public** repo and purged with `git filter-repo` + force-push. The dump was **truncated** (captured only tables A–g) so it exposed **PII** (user/committer emails, GitHub/GitLab identities, document/comment authors) and internal project data, but **no credential secrets** (passwords/oauth/LDAP/storage/webhook/SMTP/2FA tables were past the truncation point). No credential rotation was required; the only cheap defense-in-depth action is rotating the DB user password in `DATABASE_URL`.

## Things to be aware of (environment quirks)

- **DOKS reconciles the CoreDNS ConfigMap** to its managed default — manual edits to the main Corefile get reverted. Don't rely on hand-edited CoreDNS overrides; fix DNS at the source (public record) instead.
- **`doctl` cluster name is `k8s-glia1`** (the kubeconfig *context* is `do-tor1-k8s-glia1`). `doctl kubernetes cluster kubeconfig save k8s-glia1`.
- The cluster's internal resolver caches public DNS with the upstream TTL (3h for glia.org). After a DNS change, allow time before expecting cert-manager self-checks to pass.
- `pip` is blocked by PEP 668 on this workstation; `git-filter-repo` was installed as a standalone script to `~/.local/bin/`.
