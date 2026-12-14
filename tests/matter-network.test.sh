#!/usr/bin/env bash
# Tests for scripts/matter-network.sh. No root, no network, no real sysctl:
# `ip` is faked on PATH and the file goes to a temp dir.
#
#   bash tests/matter-network.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/matter-network.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILS=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS + 1)); }

# Fake `ip`: prints $FAKE_ROUTE4 / $FAKE_ROUTE6 for `ip -4|-6 route show default`.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/ip" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  -4) printf '%s' "${FAKE_ROUTE4:-}" ;;
  -6) printf '%s' "${FAKE_ROUTE6:-}" ;;
esac
EOF
chmod +x "$TMP/bin/ip"

run() {
  PATH="$TMP/bin:$PATH" MATTER_SYSCTL_FILE="$TMP/90-matter.conf" MATTER_SYSCTL_APPLY=0 \
    bash "$SCRIPT" "$@"
}

# 1. Detects the IPv4 default-route interface and writes both sysctls for it.
export FAKE_ROUTE4="default via 192.168.1.1 dev eth0 proto dhcp src 192.168.1.20 metric 100"
export FAKE_ROUTE6=""
out="$(run)"
if grep -qx 'net.ipv6.conf.eth0.accept_ra=2' "$TMP/90-matter.conf" && \
   grep -qx 'net.ipv6.conf.eth0.accept_ra_rt_info_max_plen=64' "$TMP/90-matter.conf"; then
  pass "writes accept_ra=2 and accept_ra_rt_info_max_plen=64 for the detected interface"
else
  fail "writes both sysctls for eth0 (got: $(cat "$TMP/90-matter.conf" 2>/dev/null))"
fi
case "$out" in *Configuring*) pass "reports a change on first run" ;; *) fail "first run output: $out" ;; esac

# 2. Idempotent: a second run leaves the file untouched.
before="$(stat -c %Y.%i "$TMP/90-matter.conf")"
sleep 1
out="$(run)"
after="$(stat -c %Y.%i "$TMP/90-matter.conf")"
case "$out" in *"already configured"*) pass "second run reports already configured" ;; *) fail "second run output: $out" ;; esac
[ "$before" = "$after" ] && pass "second run does not rewrite the file" || fail "file rewritten on second run"
[ "$(grep -c accept_ra "$TMP/90-matter.conf")" = "2" ] && pass "no duplicate lines" || fail "duplicate lines"

# 3. A changed LAN interface replaces the old one rather than adding to it.
export FAKE_ROUTE4="default via 192.168.1.1 dev wlan0 proto dhcp metric 600"
run >/dev/null
if grep -q 'wlan0.accept_ra=2' "$TMP/90-matter.conf" && ! grep -q eth0 "$TMP/90-matter.conf"; then
  pass "interface change replaces the old interface"
else
  fail "interface change (got: $(cat "$TMP/90-matter.conf"))"
fi

# 4. Falls back to the IPv6 default route when there is no IPv4 one.
export FAKE_ROUTE4=""
export FAKE_ROUTE6="default via fe80::1 dev end0 proto ra metric 1024 pref medium"
run >/dev/null
grep -q 'end0.accept_ra=2' "$TMP/90-matter.conf" && pass "falls back to the IPv6 default route" \
  || fail "IPv6 fallback (got: $(cat "$TMP/90-matter.conf"))"

# 5. An explicit interface wins over detection.
run br-lan >/dev/null
grep -q 'br-lan.accept_ra=2' "$TMP/90-matter.conf" && pass "explicit interface argument" || fail "explicit interface"

# 6. No default route and no argument: fails, leaves the file alone.
export FAKE_ROUTE6=""
cp "$TMP/90-matter.conf" "$TMP/keep"
if run >/dev/null 2>&1; then fail "no route should fail"; else pass "no default route fails"; fi
cmp -s "$TMP/keep" "$TMP/90-matter.conf" && pass "failure leaves the file unchanged" || fail "file changed on failure"

# 7. Refuses a name that is not an interface name.
if run 'eth0;rm' >/dev/null 2>&1; then fail "bad name accepted"; else pass "rejects a bad interface name"; fi

[ "$FAILS" = "0" ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
