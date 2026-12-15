| `matter` | `${REGISTRY}/borzoi-backend:...` (`BORZOI_MODE=matter`) | Matter controller sidecar on the **host** network; talks to `backend` over the Unix socket in `data/matter-ipc` ([matter.md](matter.md)) | `unless-stopped` |
# Architecture

## Component overview

```
┌──────────────────────────── Raspberry Pi ────────────────────────────┐
│                                                                       │
│  ┌─────────┐   ┌──────────┐   ┌──────────┐   ┌─────────────────┐    │
│  │  nginx  │──▶│ backend  │──▶│ postgres │   │    frontend     │    │
│  │  :80    │   │  :3100   │   │  :5432   │   │  (one-shot)     │    │
│  │         │   │          │   │ timescale│   │  copies static  │    │
│  └────┬────┘   └──────────┘   └──────────┘   │  → shared vol   │    │
│       │                                       └────────┬────────┘    │
│       │  serves static files from shared volume        │             │
│       └────────────────────────────────────────────────┘             │
│                                                                       │
│  Pulled from GHCR:     ${REGISTRY}/borzoi-backend:${BACKEND_TAG}     │
│                        ${REGISTRY}/borzoi-frontend:${FRONTEND_TAG}   │
│                                                                       │
└───────────────────────────────────────────────────────────────────────┘
                            ▲
                            │
                  registry pull token
                       (shared PAT)
                            │
                            ▼
                     ┌─────────────┐
                     │   ghcr.io   │
                     │  /borzoihub │
                     └─────────────┘
```

## Containers

| Service | Image | Role | Restart |
|---|---|---|---|
| `postgres` | `timescale/timescaledb:2.17.2-pg16` | Storage (entities + TimescaleDB hypertables) | `unless-stopped` |
| `backend` | `${REGISTRY}/borzoi-backend:...` | Node.js API on :3100, runs migrations + bootstrap-admin at startup | `unless-stopped` |
| `frontend` | `${REGISTRY}/borzoi-frontend:...` | One-shot: copies compiled Angular output into the shared `frontend-static` volume, exits 0 | `no` |
| `nginx` | `nginx:1.30-alpine` | Reverse proxy on `127.0.0.1:8080`. Serves `/` from the shared volume, proxies `/api/*` and `/sso` → backend | `unless-stopped` |
| `updater` | `borzoi-updater:local` (built from `./updater`, never pushed) | OTA sidecar: watches `data/upgrade/request.json`, runs backup → pull → up through the Docker socket ([updating.md](updating.md)) | `unless-stopped` |
| `db-backup` | `ghcr.io/digistrada/theworks-db-backup` | Nightly `pg_dump` to Voltini's S3 bucket. Only with `COMPOSE_PROFILES=cloud-backup` ([connection-key.md](connection-key.md#cloud-backups)) | `unless-stopped` |

Startup ordering is expressed via compose `depends_on`:

```
postgres (healthy)
  ├─▶ backend starts
  └─▶ db-backup starts (cloud-backup profile only)
frontend one-shot runs (completes successfully)
  └─▶ nginx starts
```

The `migrate` step that used to exist as a separate container was folded into backend boot — `initMigrations()` runs before `initBootstrapAdmin()`.

## Credentials model

**The Pi holds no long-lived cloud credential.** No AWS key, no per-customer IAM
user, nothing that grants standing access to anything. It holds one credential
for *Voltini central* and exchanges it, per use, for short-lived access scoped to
this installation alone.

### Connection key — one per Hub

- **Stored**: `VOLTINI_HUB_SECRET` in `/opt/borzoi/.env`, mode 600
- **Used by**: the deploy/infra layer only — the `db-backup` container, for
  backup uploads. That is the whole list; it is **not** used for image pulls
  (see below)
- **Scope**: exchanged for S3 credentials confined to
  `s3://<bucket>/<installation-id>/*`
- **Cost of leakage**: that Hub's own backups. Block it in the portal and it
  stops working immediately, affecting no other site.

Never read from `borzoi-backend/src`. The architecture permits this credential
precisely because it stays in the deploy layer, and a CI check over that source
tree enforces it. Full design:
[connection-key.md](connection-key.md).

### Registry pull token — shared, permanent

`GHCR_USER` / `GHCR_TOKEN` in `.env`: a classic PAT with `read:packages` on the
`voltini-autobot` machine account, identical on every Pi. This is the only
credential that pulls images.

It was meant to be transitional, replaced per Hub by a token brokered through
the connection key. That is impossible: GHCR accepts a classic PAT or an Actions
`GITHUB_TOKEN` and nothing else, so the broker's registry half was removed on
2026-07-31 rather than left in place solving nothing. See
[connection-key.md](connection-key.md).

Leaking it lets an attacker pull the images. Note that the backend image
contains **`src/` — the full TypeScript source** (kept so the migration step
can run under `tsx`), so this is source disclosure, not just binaries. It
carries no credentials: the `.npmrc` is a BuildKit secret removed in the same
layer, `.env` is excluded by `.dockerignore`, and no config file is baked in.

It is the one credential a single stolen Pi exposes fleet-wide, and there is no
mechanism to narrow that. Rotating means updating every Hub.

## What lives on the Pi

```
/opt/borzoi/
├── .env                       # generated by setup.sh, mode 600
├── docker-compose.yml         # from the git repo
├── install.sh / setup.sh / update.sh   # from the git repo
├── scripts/                   # db-backup, set-hub-secret, reset-admin-password, updater
├── updater/                   # Dockerfile for the OTA sidecar
├── nginx/templates/           # nginx config templates (envsubst)
└── data/
    ├── postgres/              # TimescaleDB data (bind mount)
    ├── backups/               # local nightly pg_dumps (scripts/db-backup.sh, cron 02:00)
    ├── matter/                # Matter fabric keys + node list — losing it means re-pairing every Matter device
    ├── matter-ipc/            # Unix socket between backend and the matter sidecar
    └── upgrade/               # OTA request/status files shared by backend and updater
```

TLS is terminated externally by Cloudflare Tunnel (see [cloudflare-tunnel.md](cloudflare-tunnel.md)). No Let's Encrypt / certbot files live on the Pi.

Outside `/opt/borzoi`:

- `~/.docker/config.json` — the `ghcr.io` login written by `docker login`

That file is the whole of the Pi's registry auth — no credential-helper binary
is installed. No source code, no developer tokens and no personal GitHub
accounts are ever on the Pi.

## Backend boot sequence

```
initConfig           load config
initDatabase         connect to postgres
voltini JWKS init    central's signing keys, for SSO tokens
initExpress          listen on :3100 (/api/health/ready answers not-ready until migrations finish)
initSmart            homey / homeassistant clients
initCache
initMigrations       run pending typeorm migrations
initBootstrapAdmin   create admin from env if user table empty
initHubEventServices
initFlowTempRegulation  start recurring regulation loop (no-ops until configured)
initIngestion (×4)   start polling/sync loops (no-op until configured; skipped in slave mode)
initScheduler        start 60s tick loop (no-ops until configured)
initZoneRunner       radiator zone loop
```

Steps after `initMigrations` degrade gracefully: they log "waiting for required settings" and no-op until the configuration is provided via the UI. See `borzoi-backend/src/server.ts` `start()`.

## Per-tick config reload

The scheduler, flow-temp regulator, and ingestion services read their configuration from the settings table on every tick — not at `start()`. This means any setting edited through the UI takes effect within 60 seconds with no restart required.

Exceptions where a restart is still needed:
- Hardware ID changes (e.g. you swap the EV charger and the new unit has a different Homey device ID)
- `.env` changes (DB password, connection key, JWT secret) — these are read once on boot

See the backend's `src/services/scheduler.service.ts` `loadTickConfig()` method for the implementation.
