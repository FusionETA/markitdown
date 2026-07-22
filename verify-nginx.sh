#!/usr/bin/env bash
#
# verify-nginx.sh — acceptance checks for the bootstrap-nginx.sh deployment.
#
#   Usage: sudo ./verify-nginx.sh <domain>
#
# Same five criteria as verify.sh, retargeted at this host's setup: nginx
# instead of Caddy, port 3004 instead of 3001, and no ufw (it is deliberately
# left inactive here — enabling it with only 22/80/443 would firewall off the
# other services on this droplet).

set -uo pipefail

DOMAIN="${1:-}"
[[ -n "$DOMAIN" ]] || { echo "Usage: sudo $0 <domain>"; exit 1; }
[[ $EUID -eq 0 ]]  || { echo "must run as root (needs to read the token file)"; exit 1; }

BIND_PORT="3004"
TOKEN_FILE="/etc/markitdown-mcp/token"
[[ -r "$TOKEN_FILE" ]] || { echo "no token at $TOKEN_FILE — run bootstrap-nginx.sh first"; exit 1; }
TOKEN="$(cat "$TOKEN_FILE")"

PASS=0; FAIL=0
ok()   { printf '  \033[1;32mPASS\033[0m  %s\n' "$*"; PASS=$((PASS+1)); }
bad()  { printf '  \033[1;31mFAIL\033[0m  %s\n' "$*"; FAIL=$((FAIL+1)); }
head_() { printf '\n\033[1;34m%s\033[0m\n' "$*"; }

# The app serves MCP at /mcp/ — /mcp 307s to it.
MCP_URL="https://${DOMAIN}/mcp/"

# --- 1. unauthenticated request is rejected ----------------------------------

head_ "1. Unauthenticated request returns 401"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$MCP_URL")
[[ "$CODE" == "401" ]] && ok "no header        -> $CODE" || bad "no header        -> $CODE (expected 401)"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
    -H "Authorization: Bearer wrong-token" "$MCP_URL")
[[ "$CODE" == "401" ]] && ok "wrong token      -> $CODE" || bad "wrong token      -> $CODE (expected 401)"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
    -H "Authorization: $TOKEN" "$MCP_URL")
[[ "$CODE" == "401" ]] && ok "missing 'Bearer' -> $CODE" || bad "missing 'Bearer' -> $CODE (expected 401)"

# --- 2. authenticated MCP handshake succeeds ---------------------------------

head_ "2. Authenticated MCP initialize returns a valid response"

BODY=$(curl -s --max-time 20 -X POST "$MCP_URL" \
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

# A conversion is the thing the server actually exists to do — handshake alone
# passing while every convert errors would be a green board on a dead service.
head_ "2b. convert_to_markdown actually converts"

BODY=$(curl -s --max-time 30 -X POST "$MCP_URL" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"convert_to_markdown","arguments":{"uri":"https://example.com"}}}')

if grep -q '"isError":false' <<<"$BODY" && grep -qi 'example domain' <<<"$BODY"; then
    ok "converted https://example.com to markdown"
else
    bad "conversion failed"
    printf '        response: %s\n' "$(head -c 300 <<<"$BODY")"
fi

# --- 3. services are running -------------------------------------------------

head_ "3. Services are running"

if systemctl is-active --quiet markitdown-mcp; then
    ok "markitdown-mcp active"
else
    bad "markitdown-mcp is NOT active"
fi

systemctl is-active --quiet nginx && ok "nginx active" || bad "nginx is NOT active"

# Restart=always masks a crash loop as "active". If the restart counter is
# climbing, the unit is not actually healthy.
NRESTART=$(systemctl show markitdown-mcp -p NRestarts --value 2>/dev/null || echo 0)
printf '        NRestarts=%s\n' "$NRESTART"

# --- 4. survives reboot ------------------------------------------------------

head_ "4. Enabled at boot"

for u in markitdown-mcp nginx; do
    S=$(systemctl is-enabled "$u" 2>/dev/null)
    [[ "$S" == "enabled" ]] && ok "$u -> $S" || bad "$u -> $S (expected enabled)"
done

# --- 5. the app port is localhost-only ---------------------------------------

head_ "5. Port ${BIND_PORT} is localhost-only"

# Match on the address:port pair, not a bare ':3004' substring — other services
# on this box listen on neighbouring ports and would produce a false verdict.
LISTEN=$(ss -tlnH "sport = :${BIND_PORT}" 2>/dev/null || true)
if [[ -z "$LISTEN" ]]; then
    bad "nothing listening on ${BIND_PORT}"
elif grep -qE "0\.0\.0\.0:${BIND_PORT}|\[::\]:${BIND_PORT}|\*:${BIND_PORT}" <<<"$LISTEN"; then
    bad "${BIND_PORT} bound to a public interface!"
    printf '        %s\n' "$LISTEN"
else
    ok "bound to loopback only"
    printf '        %s\n' "$(sed 's/^[[:space:]]*//' <<<"$LISTEN")"
fi

# ufw is intentionally inactive on this droplet; the loopback bind is what
# keeps the port private, so assert that directly against the public IP.
PUBIP=$(curl -s --max-time 10 https://api.ipify.org || true)
if [[ -n "$PUBIP" ]]; then
    head_ "   Probing ${PUBIP}:${BIND_PORT} from outside the loopback"
    if timeout 8 bash -c "</dev/tcp/${PUBIP}/${BIND_PORT}" 2>/dev/null; then
        bad "${BIND_PORT} ACCEPTED a connection on the public IP"
    else
        ok "${BIND_PORT} refused on public IP ${PUBIP}"
    fi
fi

# --- 6. egress hardening -----------------------------------------------------

head_ "6. Cloud metadata endpoint is blocked"

DENY=$(systemctl show markitdown-mcp -p IPAddressDeny --value 2>/dev/null)
grep -q '169.254.0.0/16' <<<"$DENY" && ok "IPAddressDeny covers link-local" \
    || bad "IPAddressDeny does not cover 169.254.0.0/16"

BODY=$(curl -s --max-time 25 -X POST "$MCP_URL" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"convert_to_markdown","arguments":{"uri":"http://169.254.169.254/metadata/v1.json"}}}')

if grep -q 'droplet_id\|"user_data"\|region' <<<"$BODY"; then
    bad "METADATA LEAKED — the server reached 169.254.169.254"
    printf '        %s\n' "$(head -c 300 <<<"$BODY")"
else
    ok "metadata fetch did not return droplet data"
fi

# --- result ------------------------------------------------------------------

printf '\n────────────────────────────────────────────\n'
printf '  %d passed, %d failed\n' "$PASS" "$FAIL"
printf '────────────────────────────────────────────\n'

exit $(( FAIL > 0 ? 1 : 0 ))
