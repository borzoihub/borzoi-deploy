# Matter sidecar

The Hub is its own Matter controller. An installer shares a device that is
already paired in Homey, Apple Home or Google Home to the Hub with that app's
share code (Settings → Devices → Matter in the Hub's admin UI); the Hub joins
it to its own fabric and reaches it over IPv6 through that app's Thread border
router. The application side — pairing, capabilities, zones, the `matter-link`
probe, and the manual steps for pm2 Hubs — is documented in borzoi-backend
`docs/features/MATTER_DEVICES.md`. This page covers what this bundle runs.

## The `matter` service

| | |
|---|---|
| Image | the backend image (`${REGISTRY}/borzoi-backend`, same tag as `backend`) |
| Start | `BORZOI_MODE=matter` — the image's entrypoint starts the sidecar instead of the API |
| Network | `network_mode: host`, so mDNS and the IPv6 routes to the Thread network reach it |
| Fabric storage | `./data/matter` → `/app/data/matter` (keys and node list, persistent) |
| IPC | `./data/matter-ipc` → `/app/data/matter-ipc`, also mounted by `backend` |
| Restart | `unless-stopped` |

The backend stays on the `borzoi` bridge network and talks to the sidecar over a
websocket on the Unix socket `data/matter-ipc/matter.sock` — never a TCP port.
The path is the backend's config default (`matter.socketPath`); there is no
`.env` key for it. Both containers run as the image's `node` user (uid 1000),
which owns both directories.

If the sidecar is down, everything else on the Hub keeps working and Matter
devices read unavailable; the backend reconnects by itself when the sidecar
comes back. Logs: `docker compose logs -f matter`.

OTA upgrades and `update.sh` recreate `matter` together with `backend`, so both
always run the same image.

## `./data/matter` holds the fabric keys

**Losing `./data/matter` means pairing every Matter device again** — the Hub's
fabric identity and the list of its nodes live nowhere else. Never delete it
when resetting the database, and copy it along with `data/postgres` and `.env`
when moving a Hub to new hardware (see [updating.md](updating.md) and the
README's Backup section). It is not part of the nightly backups; automated
backup of it is not provided yet.

## IPv6 route to the Thread network

A border router announces its Thread prefix as route information in its router
advertisements. The Pi installs that route only when, on its LAN interface,
`accept_ra=2` (accept advertisements even though Docker turns forwarding on)
and `accept_ra_rt_info_max_plen=64` (the default ignores the Thread /64).

`setup.sh` runs `scripts/matter-network.sh`, which detects the LAN interface
(that of the default route), writes both settings to
`/etc/sysctl.d/90-matter.conf` and applies them at once. It is idempotent.

On a Hub installed before Matter support, or after changing from Wi-Fi to
Ethernet, run it by hand:

```bash
cd /opt/borzoi
./scripts/matter-network.sh            # or: ./scripts/matter-network.sh eth0
```

Check: `sysctl net.ipv6.conf.<lan>.accept_ra` reads `2`, and once a border
router is on the network `ip -6 route` lists its Thread prefix `via fe80::…`.
