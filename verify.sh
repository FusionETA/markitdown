#!/usr/bin/env bash
#
# verify.sh — check the five acceptance criteria after bootstrap.sh.
#
#   Usage: sudo ./verify.sh <domain>
#
# Run this ON the droplet. One external check (port 3001 from the internet)
# genuinely cannot be done from the box itself; it is called out at the end.

set -uo pipefail

DOMAIN="${1:-}"
[[ -n "$DOMAIN" ]] || { echo "Usage: sudo $0 <domain>"; exit 1; }
[[ $EUID -eq 0 ]]  || { echo "must run as root (needs to read the token file)"; exit 1; }

TOKEN_FILE="/etc/markitdown-mcp/token"
[[ -r "$TOKEN_FILE" ]] || { echo "no token at $TOKEN_FILE — run bootstrap.sh first"; exit 1; }
TOKEN="$(cat "$TOKEN_FILE")"

PASS=0; FAIL=0
ok()   { printf '  \033[1;32mPASS\033[0m  %s\n' "$*"; PASS=$((PASS+1)); }
bad()  { printf '  \033[1;31mFAIL\033[0m  %s\n' "$*"; FAIL=$((FAIL+1)); }
head_() { printf '\n\033[1;34m%s\033[0m\n' "$*"; }

# --- 1. unauthenticated request is rejected ----------------------------------

head_ "1. Unauthenticated request returns 401"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://${DOMAIN}/mcp")
[[ "$CODE" == "401" ]] && ok "no header        -> $CODE" || bad "no header        -> $CODE (expected 401)"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
    -H "Authorization: Bearer wrong-token" "https://${DOMAIN}/mcp")
[[ "$CODE" == "401" ]] && ok "wrong token      -> $CODE" || bad "wrong token      -> $CODE (expected 401)"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
    -H "Authorization: $TOKEN" "https://${DOMAIN}/mcp")
[[ "$CODE" == "401" ]] && ok "missing 'Bearer' -> $CODE" || bad "missing 'Bearer' -> $CODE (expected 401)"

# --- 2. authenticated MCP handshake succeeds ---------------------------------

head_ "2. Authenticated MCP initialize returns a valid response"

# Streamable HTTP requires the client to accept both content types; the server
# picks which one to answer with.
BODY=$(curl -s --max-time 20 -X POST "https://${DOMAIN}/mcp" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"verify","version":"1.0"}}}')

if grep -q '"result"' <<<"$BODY" && grep -q 'serverInfo\|protocolVersion' <<<"$BODY"; then
    ok "initialize handshake returned a JSON-RPC result"
    printf '        %s\n' "$(head -c 220 <<<"$BODY")"
else
    bad "initialize did not return a usable result"
    printf '        response: %s\n' "$(head -c 400 <<<"$BODY")"
fi

# --- 3. service is running ---------------------------------------------------

head_ "3. Service is running"

if systemctl is-active --quiet markitdown-mcp; then
    ok "markitdown-mcp active"
    systemctl status markitdown-mcp --no-pager -n 0 | sed -n '1,4p' | sed 's/^/        /'
else
    bad "markitdown-mcp is NOT active"
fi

systemctl is-active --quiet caddy && ok "caddy active" || bad "caddy is NOT active"

# --- 4. survives reboot ------------------------------------------------------

head_ "4. Enabled at boot"

for u in markitdown-mcp caddy; do
    S=$(systemctl is-enabled "$u" 2>/dev/null)
    [[ "$S" == "enabled" ]] && ok "$u -> $S" || bad "$u -> $S (expected enabled)"
done

# --- 5. port 3001 is not exposed ---------------------------------------------

head_ "5. Port 3001 is localhost-only"

LISTEN=$(ss -tlnp 2>/dev/null | grep ':3001' || true)
if [[ -z "$LISTEN" ]]; then
    bad "nothing listening on 3001"
elif grep -qE '0\.0\.0\.0:3001|\[::\]:3001|\*:3001' <<<"$LISTEN"; then
    bad "3001 bound to a public interface!"
    printf '        %s\n' "$LISTEN"
else
    ok "bound to loopback only"
    printf '        %s\n' "$(sed 's/^[[:space:]]*//' <<<"$LISTEN")"
fi

if ufw status | grep -q '3001'; then
    bad "ufw has a rule mentioning 3001 — should not exist"
else
    ok "no ufw rule opens 3001"
fi

head_ "   ufw ruleset"
ufw status verbose | sed 's/^/        /'

# Try reaching 3001 over the droplet's own public IP. This leaves the box and
# comes back via the public interface, so a refusal here is meaningful.
PUBIP=$(curl -s --max-time 10 https://api.ipify.org || true)
if [[ -n "$PUBIP" ]]; then
    head_ "   Probing ${PUBIP}:3001 from outside the loopback"
    if timeout 8 bash -c "</dev/tcp/${PUBIP}/3001" 2>/dev/null; then
        bad "3001 ACCEPTED a connection on the public IP"
    else
        ok "3001 refused on public IP ${PUBIP}"
    fi
fi

# --- result ------------------------------------------------------------------

printf '\n────────────────────────────────────────────\n'
printf '  %d passed, %d failed\n' "$PASS" "$FAIL"
printf '────────────────────────────────────────────\n'
cat <<'NOTE'

  One check cannot be made from this machine: confirming that 3001 is
  filtered as seen from the public internet. Run this from your laptop:

      nc -zv -w 5 <droplet-ip> 3001     # expect: refused / timed out
      curl -sS -o /dev/null -w '%{http_code}\n' https://<domain>/mcp   # expect: 401

NOTE

exit $(( FAIL > 0 ? 1 : 0 ))
