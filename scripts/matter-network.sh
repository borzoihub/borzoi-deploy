#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────
# Let the Hub learn the route to a Thread network from its border router.
#
#   ./scripts/matter-network.sh            # detect the LAN interface
#   ./scripts/matter-network.sh eth0       # or name it
#
# The Matter sidecar reaches a Thread device (shared from Homey, Apple Home or
# Google Home) over IPv6 through that app's border router. The border router
# announces the Thread prefix as a Route Information Option in its router
# advertisements, and the kernel only installs such a route when, on the LAN
# interface:
#
#   accept_ra=2                     accept RAs even with forwarding on (Docker
#                                   turns forwarding on)
#   accept_ra_rt_info_max_plen=64   accept route info for prefixes up to /64
#                                   (the default 0 ignores the Thread /64)
#
# Both are written to /etc/sysctl.d/90-matter.conf, so they survive a reboot,
# and applied to the running kernel at once. Idempotent: run it as often as you
# like; the file is rewritten only when its content changes (for example when
# the LAN interface changed). Called by setup.sh; run it by hand on a Hub
# installed before Matter support (see docs/matter.md).
#
# Test hooks (not configuration — nothing here reads .env):
#   MATTER_SYSCTL_FILE   where to write the file (default /etc/sysctl.d/90-matter.conf)
#   MATTER_SYSCTL_APPLY  0 = do not apply to the running kernel
# ─────────────────────────────────────────────────────────────────────
set -euo pipefail

MATTER_SYSCTL_FILE="${MATTER_SYSCTL_FILE:-/etc/sysctl.d/90-matter.conf}"
MATTER_SYSCTL_APPLY="${MATTER_SYSCTL_APPLY:-1}"

err()  { echo "ERROR: $*" >&2; }
info() { echo "$*"; }

# Run as root: directly when we are root, else through sudo.
as_root() {
  if [ "$(id -u)" = "0" ]; then "$@"; else sudo "$@"; fi
}

# The interface of the default route. IPv4 first: on a Hub that has not yet
# accepted an RA there may be no IPv6 default route at all — which is exactly
# what this script is about to fix.
detect_lan_iface() {
  local family dev
  for family in -4 -6; do
    dev="$(ip "$family" route show default 2>/dev/null | \
      awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
    if [ -n "$dev" ]; then
      echo "$dev"
      return 0
    fi
  done
  return 1
}

render_conf() {
  local iface="$1"
  cat <<EOF
# Written by borzoi-deploy scripts/matter-network.sh — do not edit; re-run it.
# Lets the Hub learn the route to a Thread network from its border router, so
# the Matter sidecar reaches devices shared from Homey, Apple Home or Google Home.
net.ipv6.conf.${iface}.accept_ra=2
net.ipv6.conf.${iface}.accept_ra_rt_info_max_plen=64
EOF
}

main() {
  local iface="${1:-}"
  if [ -z "$iface" ]; then
    if ! iface="$(detect_lan_iface)"; then
      err "Could not detect the LAN interface (no default route)."
      err "Run again with the interface name: $0 <interface>"
      return 1
    fi
  fi
  # An interface name is used in a sysctl key and a file; refuse anything odd.
  if ! [[ "$iface" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    err "Not an interface name: '$iface'"
    return 1
  fi

  local want
  want="$(render_conf "$iface")"
  if [ -f "$MATTER_SYSCTL_FILE" ] && [ "$(cat "$MATTER_SYSCTL_FILE")" = "$want" ]; then
    info "Matter IPv6 route learning already configured on $iface ($MATTER_SYSCTL_FILE)."
  else
    info "Configuring Matter IPv6 route learning on $iface ($MATTER_SYSCTL_FILE)..."
    if [ -w "$(dirname "$MATTER_SYSCTL_FILE")" ]; then
      printf '%s\n' "$want" > "$MATTER_SYSCTL_FILE"
    else
      printf '%s\n' "$want" | as_root tee "$MATTER_SYSCTL_FILE" >/dev/null
    fi
  fi

  if [ "$MATTER_SYSCTL_APPLY" = "1" ]; then
    # Apply this file only, not `sysctl --system`, which would re-apply every
    # other file too. A kernel without route-info support lacks the second key:
    # warn, do not abort setup — everything but Thread-routed Matter still works.
    if ! as_root sysctl -q -p "$MATTER_SYSCTL_FILE"; then
      err "Could not apply $MATTER_SYSCTL_FILE to the running kernel."
      err "Matter devices on a Thread network may be unreachable until this is fixed."
    fi
  fi
}

# Run only when executed, so a test can source the functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
