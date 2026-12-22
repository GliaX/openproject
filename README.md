# openproject

Infrastructure-as-code for Glia's OpenProject deployment at **`project.glia.org`**.

> **Upgrading or troubleshooting?** Read **[OPERATIONS.md](OPERATIONS.md)** first — it has the
> architecture, the upgrade runbook, and the non-obvious gotchas of this setup
> (root user, SECRET_KEY_BASE check, probe Host header, ssl-redirect, Recreate
> strategy, helm recovery, etc.).

This repo packages OpenProject as a thin local Helm chart (Helm-as-Code,
matching `GliaX/helm-erpnext`) and ships a CI pipeline that deploys it to the
Glia DigitalOcean Kubernetes (DOKS) cluster. **Secrets live in GitHub Actions
secrets** — the repo is intentionally public and contains no plaintext secrets.

| | |
|---|---|
| **Release / namespace** | `openproject` / `openproject` |
| **App version (image)** | OpenProject **18.0.3** (`ghcr.io/gliax/openproject:18.0.3-vtodo2`) |
| **Site** | `project.glia.org` |
| **Cluster** | DOKS `do-tor1-k8s-glia1` (ingress `nginx`, issuer `letsencrypt-prod`) |
| **Database** | DigitalOcean managed PostgreSQL (external `DATABASE_URL`) |
| **Customisation** | `openproject-meeting_markdown_export` plugin + iCal VTODO export patch (bundled in the image) |

## Layout

```
openproject/
├── Chart.yaml                    # local thin chart (appVersion 18.0.3)
├── patches/                      # temporary upstream backports baked into the image
├── values.yaml                   # Glia config — SECRET-FREE
├── values.secret.example.yaml    # documents the secret shape (no values)
├── templates/                    # deployment / service / ingress / pvc / configmap
├── Dockerfile                    # upstream image + markdown-export plugin
├── Gemfile.plugins               # plugin declaration (pinned commit)
└── .github/workflows/
    ├── build-image.yml           # builds ghcr.io/gliax/openproject (GITHUB_TOKEN)
    └── deploy.yml                # secrets → K8s Secret → helm upgrade
```

## Secrets (GitHub Actions → Kubernetes)

This repo is **public**, so all secrets are stored as GitHub Actions **repo
secrets** and reconciled into the `openproject-secrets` Kubernetes Secret by
`deploy.yml` at deploy time:

| GitHub secret | K8s Secret key | Used as |
|---|---|---|
| `DATABASE_URL` | `DATABASE_URL` | env `DATABASE_URL` |
| `SECRET_KEY_BASE` | `SECRET_KEY_BASE` | env `OPENPROJECT_SECRET_KEY_BASE` |
| `ENTERPRISE_TOKEN_RB` | `enterprise_token.rb` (file) | mounted at `/app/app/models/enterprise_token.rb` |
| `DIGITALOCEAN_ACCESS_TOKEN` | — (CI only) | `doctl` kubeconfig for deploy |

`enterprise_token.rb` is a third-party "free enterprise mode" shim that
unlocks OpenProject's enterprise features; it is kept out of the public repo
and mounted read-only into the pod from the Secret.

### One-time: set the repo secrets

```bash
gh secret set DATABASE_URL              --repo GliaX/openproject   # postgresql://...
gh secret set SECRET_KEY_BASE           --repo GliaX/openproject
gh secret set ENTERPRISE_TOKEN_RB       --repo GliaX/openproject < enterprise_token.rb
gh secret set DIGITALOCEAN_ACCESS_TOKEN --repo GliaX/openproject
```

## Deploy / upgrade

Pushing to `main` runs `deploy.yml`, which:

1. fetches a short-lived kubeconfig via `doctl`,
2. applies the `openproject-secrets` Secret (idempotent), then
3. runs `helm upgrade --install openproject . -n openproject`.

Manual deploy (with kubeconfig already on PATH):

```bash
helm upgrade --install openproject . --namespace openproject --create-namespace
```

## DNS cutover (once, manual)

`project.glia.org` historically pointed at `auth.emlondon.ca` (the old Docker
host). To serve from the cluster, point the record at the ingress LB
(`office.emlondon.ca`, as all other `*.glia.org` services do). cert-manager
then issues the TLS certificate via `letsencrypt-prod`. Until the cutover, the
Ingress exists but its certificate is pending.

```bash
# After cutover, watch TLS get issued:
kubectl -n openproject get certificate
```

## Backups

Take and **verify** both layers before every upgrade (keep them outside this
public repo, private mode 600):

- **Database:** DO managed PostgreSQL 17.12, database `openproject_glia`.
  `pg_dump --format=custom --no-owner "$DATABASE_URL"` from the pod to a file
  (never trust a pipe without verification); verify `pg_restore --list` table
  count matches `information_schema` and `pg_restore --data-only -f /dev/null`
  exits 0. Rehearse a restore into a scratch DB.
- **Assets:** PVC `openproject-assets` (~470 MB, 421 files). Stream
  `tar czf - -C /var/openproject/assets .` and verify checksums against a
  remote `sha256sum` manifest.
- DO managed database daily automatic backups also exist (secondary net).

See OPERATIONS.md "Upgrading OpenProject" for the exact commands and rollback.

## Image build & version drift

`build-image.yml` rebuilds `ghcr.io/gliax/openproject` from `Dockerfile`
(upstream `openproject/openproject:<ver>` + the pinned plugin commit). The
`FROM` tag is **pinned** to a specific OpenProject release, and the build
converges on the upstream image's own `Gemfile.lock` (no lockfile is shipped in
this repo), so Rails stays at the version OpenProject supports (e.g. 18.0.3 →
Rails 8.1.4.1).

To upgrade: bump the `FROM` tag in `Dockerfile`, `appVersion`/`version` in
`Chart.yaml`, and `image.tag` in `values.yaml` to the new OpenProject version,
**commit on a branch and build/publish the new image tag first** (run
`build-image.yml` against that branch), then merge to `main` so `deploy.yml`
deploys an already-published image. The pod auto-runs `db:migrate` on boot.
Always take and verify a fresh DB + assets backup first (see Backups).
