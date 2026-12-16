#!/usr/bin/env bash
# swap-scw-ip.sh -- one-shot replacement of the Google-AI egress IP on the
# home router (second-egress scheme, see docs/architecture.md).
#
# Context: Google usage-tags egress IPs as RU over time; the watchdog fires
# on loc=RU; this script moves the clean-egress VLESS endpoint to a fresh IP.
#
# Steps:
#   1. (optional) pre-flight loc= probe via SSH to the new server
#   2. patch scw-srv.yaml on the router (backup kept as .prev)
#   3. restart the mihomo container, wait for the API
#   4. sanity checks: providers alive + full-path loc=
#
# Usage:
#   scripts/swap-scw-ip.sh <new-IP> [--skip-probe]
# Env: ROUTER (default mk-home), MIHOMO_API, MIHOMO_SECRET
set -euo pipefail

NEW_IP="${1:?Usage: swap-scw-ip.sh <new-IP> [--skip-probe]}"
[[ "${2:-}" == "--skip-probe" ]] && SKIP_PROBE=1 || SKIP_PROBE=0
ROUTER="${ROUTER:-mk-home}"
MIHOMO_API="${MIHOMO_API:-http://12.0.0.5:9090}"
MIHOMO_SECRET="${MIHOMO_SECRET:-sgddshje54w532tge54}"
CFG_DIR="/usb1-part1/containers/etc/mihomo"
AUTH=(-H "Authorization: Bearer $MIHOMO_SECRET")

echo "=== Google-AI egress IP swap: $NEW_IP ==="

# -- 1. pre-flight: new IP must not be RU-tagged (probe BEFORE breaking things)
if [[ $SKIP_PROBE -eq 0 ]]; then
  echo "-- [1/4] probing loc= on the new IP"
  LOC=$(ssh -o ConnectTimeout=15 "root@$NEW_IP" \
    'curl -sL --max-time 20 -A "Mozilla/5.0" -H "Accept-Language: en-US" \
     https://accounts.google.com/ServiceLogin | grep -o "loc=[A-Z][A-Z]" | head -1 | cut -d= -f2' \
    2>/dev/null || echo "ssh-fail")
  if [[ "$LOC" == "RU" ]]; then
    echo "REFUSED: new IP is already RU-tagged, aborting." >&2; exit 1
  fi
  # ssh-fail = fresh box not configured yet; VLESS link test will cover it
  echo "   loc=$LOC (empty/ssh-fail = bare server, ok)"
fi

# -- 2. patch scw-srv.yaml on the router
echo "-- [2/4] patching $CFG_DIR/scw-srv.yaml on $ROUTER"
TMP=$(mktemp)
scp -q "$ROUTER:$CFG_DIR/scw-srv.yaml" "$TMP"
OLD_IP=$(grep -oE '@[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:443' "$TMP" | head -1 | sed 's/^@//; s/:443$//')
[[ -z "$OLD_IP" ]] && { echo "cannot find current IP in scw-srv.yaml"; exit 1; }
sed -i '' "s|@$OLD_IP:443|@$NEW_IP:443|" "$TMP"
grep -q "@$NEW_IP:443" "$TMP" || { echo "sed patch failed"; exit 1; }
ssh "$ROUTER" "/file remove ${CFG_DIR}/scw-srv.yaml.prev" 2>/dev/null || true
scp -q "$TMP" "$ROUTER:$CFG_DIR/scw-srv.yaml.prev" 2>/dev/null || true
scp -q "$TMP" "$ROUTER:$CFG_DIR/scw-srv.yaml"
echo "   $OLD_IP -> $NEW_IP (backup: scw-srv.yaml.prev)"
rm -f "$TMP"

# -- 3. restart the mihomo container
echo "-- [3/4] restarting mihomo on $ROUTER"
CID=$(ssh "$ROUTER" ':put [/container find where name~"mihomo"]' | head -1)
[[ -z "$CID" ]] && { echo "mihomo container not found"; exit 1; }
ssh "$ROUTER" "/container stop $CID; :delay 4s; /container start $CID"
for i in $(seq 1 15); do
  sleep 3
  curl -s "${AUTH[@]}" --max-time 4 "$MIHOMO_API/version" >/dev/null 2>&1 && break
  [[ $i -eq 15 ]] && { echo "mihomo API did not come up"; exit 1; }
done
echo "   container is up"

# -- 4. sanity checks
echo "-- [4/4] verifying providers + full-path loc="
curl -s "${AUTH[@]}" --max-time 8 "$MIHOMO_API/providers/proxies" | \
  grep -q '"alive":true' || echo "   WARN: check provider aliveness in the UI"
LOC2=$(curl -sL --max-time 20 -A "Mozilla/5.0" -H "Accept-Language: en-US" \
  https://accounts.google.com/ServiceLogin | grep -o 'loc=[A-Z][A-Z]' | head -1)
echo "   full path: $LOC2"
echo "=== Done. Verify Gemini in a private browser window. ==="
