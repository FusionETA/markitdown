#!/usr/bin/env bash
#
# bootstrap-nginx.sh — droplet-local variant of bootstrap.sh.
#
# Same service, same hardening, same bearer-token model as the upstream script,
# but adapted to this host, which already runs nginx + certbot for six other
# sites. Differences from bootstrap.sh:
#
#   * nginx instead of Caddy   — nginx already owns :80/:443 here. Installing
#                                Caddy would leave it unable to bind and could
#                                take the live sites down on reload.
#   * port 3004 instead of 3001 — 3001 is WazzOCR's node process.
#   * TLS via certbot --nginx  — matches every other vhost on this box.
#   * no ufw                   — ufw is inactive here and enabling it with only
#                                22/80/443 would firewall off 7200/7301 and the
#                                deploy-webhook ports.
#
#   Usage: sudo ./bootstrap-nginx.sh <domain> [acme-email]
#
# Idempotent. Token generated once and reused unless --rotate-token is passed.

set -euo pipefail

VENV_DIR="/opt/markitdown-mcp"
SVC_USER="markitdown"
SVC_NAME="markitdown-mcp"
BIND_HOST="127.0.0.1"          # localhost ONLY — nginx is the only way in
BIND_PORT="3004"
TOKEN_FILE="/etc/markitdown-mcp/token"

ROTATE_TOKEN=0
ARGS=()
for a in "$@"; do
    case "$a" in
        --rotate-token) ROTATE_TOKEN=1 ;;
        *) ARGS+=("$a") ;;
    esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

DOMAIN="${1:-}"
ACME_EMAIL="${2:-}"
NGINX_SITE="/etc/nginx/sites-available/markitdown-mcp"

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must run as root"
[[ -n "$DOMAIN" ]] || die "no domain given. Usage: sudo $0 <domain> [acme-email]"

log "Provisioning $SVC_NAME for https://$DOMAIN"

# --- 1. python venv ----------------------------------------------------------

log "[1/5] Python and virtualenv"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq

python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' \
    || die "system python3 is older than 3.10 — see upstream bootstrap.sh for the deadsnakes path"
apt-get install -y -qq python3-venv python3-dev
PYBIN="$(command -v python3)"

log "installing conversion system dependencies (ffmpeg, exiftool)"
apt-get install -y -qq ffmpeg libimage-exiftool-perl

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
    log "creating venv at $VENV_DIR"
    "$PYBIN" -m venv "$VENV_DIR"
else
    log "venv already present at $VENV_DIR — reusing"
fi

log "installing markitdown-mcp and markitdown[all] from PyPI"
"$VENV_DIR/bin/pip" install --upgrade --quiet pip wheel
"$VENV_DIR/bin/pip" install --upgrade --quiet markitdown-mcp "markitdown[all]"

[[ -x "$VENV_DIR/bin/markitdown-mcp" ]] \
    || die "markitdown-mcp binary missing after install"

"$VENV_DIR/bin/pip" show markitdown-mcp | sed -n 's/^Version: /  markitdown-mcp /p'

# --- 2. service user ---------------------------------------------------------

log "[2/5] Dedicated service user '$SVC_USER'"

if ! id -u "$SVC_USER" >/dev/null 2>&1; then
    useradd --system --no-create-home --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$SVC_USER"
    log "created $SVC_USER"
else
    log "$SVC_USER already exists"
fi

chown -R root:root "$VENV_DIR"
chmod -R go-w "$VENV_DIR"

# --- 3. bearer token ---------------------------------------------------------

log "[3/5] Bearer token"

install -d -m 0700 -o root -g root "$(dirname "$TOKEN_FILE")"

if [[ -f "$TOKEN_FILE" && $ROTATE_TOKEN -eq 0 ]]; then
    log "reusing existing token from $TOKEN_FILE"
else
    [[ -f "$TOKEN_FILE" ]] && warn "rotating token — existing clients will break"
    openssl rand -hex 32 > "$TOKEN_FILE"
    log "generated new 256-bit token"
fi
chmod 0600 "$TOKEN_FILE"
TOKEN="$(cat "$TOKEN_FILE")"
[[ ${#TOKEN} -eq 64 ]] || die "token in $TOKEN_FILE is malformed"

# --- 4. systemd unit ---------------------------------------------------------

log "[4/5] systemd unit"

cat > "/etc/systemd/system/${SVC_NAME}.service" <<UNIT
[Unit]
Description=MarkItDown MCP server (Streamable HTTP, localhost only)
Documentation=https://github.com/microsoft/markitdown
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
ExecStart=${VENV_DIR}/bin/markitdown-mcp --http --host ${BIND_HOST} --port ${BIND_PORT}
Restart=always
RestartSec=3

# --- hardening ---
# convert_to_markdown reads any file this user can reach and fetches arbitrary
# network URIs. These directives are load-bearing, not decoration.
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictSUIDSGID=true
RestrictNamespaces=true
RestrictRealtime=true
LockPersonality=true
RemoveIPC=true
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @resources
# markitdown[all] pulls onnxruntime/BLAS, which call mbind() to set NUMA memory
# policy at startup. mbind is in @resources, so denying the whole set kills the
# process with SIGSYS (status=31/SYS) in a restart loop. Re-allow just mbind —
# the rest of @resources (sched_setaffinity, set_mempolicy, nice, ...) stays
# denied. Verified by bisecting the filter on this host.
SystemCallFilter=mbind
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

# Block egress to link-local — DigitalOcean's metadata service (169.254.169.254)
# lives there and exposes droplet metadata plus any create-time user-data.
# EGRESS filter: must live here, nginx only sees inbound.
IPAddressDeny=169.254.0.0/16
IPAddressDeny=fe80::/10

# Uncomment to also block RFC1918 and stop the server probing the private
# network. Left off so it can still reach the other services on this box.
#IPAddressDeny=10.0.0.0/8
#IPAddressDeny=172.16.0.0/12
#IPAddressDeny=192.168.0.0/16

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable "$SVC_NAME" >/dev/null
systemctl restart "$SVC_NAME"

# Poll for the port rather than sleeping once: with Restart=always, a process
# that crashes a second after start still reads as "active" to a single early
# check, and the unit sits in a restart loop looking healthy.
for _ in $(seq 1 20); do
    sleep 1
    ss -tln 2>/dev/null | grep -q "${BIND_HOST}:${BIND_PORT}" && break
done
ss -tln 2>/dev/null | grep -q "${BIND_HOST}:${BIND_PORT}" \
    || { journalctl -u "$SVC_NAME" -n 40 --no-pager; die "$SVC_NAME is not listening on ${BIND_HOST}:${BIND_PORT}"; }
log "$SVC_NAME is active and listening on ${BIND_HOST}:${BIND_PORT}"

# --- 5. nginx vhost ----------------------------------------------------------

log "[5/5] nginx reverse proxy"

# HTTP-only to start. certbot --nginx rewrites this block in place, adding the
# 443 listener and the 80->443 redirect, exactly as it did for the other sites.
# Re-runs must not clobber certbot's edits, so only write if absent.
if [[ -f "$NGINX_SITE" ]]; then
    log "$NGINX_SITE already exists — refreshing token gate only"
    # Replace just the token line, leaving certbot's TLS directives intact.
    sed -i -E "s|^(\s*if \(\\\$http_authorization != \")Bearer [0-9a-f]{64}(\"\).*)|\1Bearer ${TOKEN}\2|" "$NGINX_SITE"
else
    cat > "$NGINX_SITE" <<NGINX
# Managed by bootstrap-nginx.sh. TLS directives below are added by certbot.
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    client_max_body_size 50M;

    location / {
        # Reject anything not presenting the exact bearer token, before the
        # request is proxied. Covers absent, empty and wrong values.
        if (\$http_authorization != "Bearer ${TOKEN}") { return 401; }

        proxy_pass http://${BIND_HOST}:${BIND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # The app 307s /mcp -> /mcp/ with an absolute Location built from the
        # bind address. Without this, clients are handed http://127.0.0.1:3004/
        # and the redirect is both broken and a leak of the internal address.
        proxy_redirect http://${BIND_HOST}:${BIND_PORT}/ \$scheme://\$host/;

        # Streamable HTTP and SSE are long-lived streaming responses; buffering
        # them stalls the reply.
        proxy_buffering off;
        chunked_transfer_encoding off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }

    add_header X-Content-Type-Options "nosniff" always;
}
NGINX
    ln -sfn "$NGINX_SITE" /etc/nginx/sites-enabled/markitdown-mcp
fi

# The vhost holds the token in cleartext. nginx reads its config as root.
chown root:root "$NGINX_SITE"
chmod 0640 "$NGINX_SITE"

nginx -t || die "nginx config test failed — NOT reloading, live sites untouched"
systemctl reload nginx
log "nginx reloaded, vhost live for $DOMAIN"

# --- TLS ---------------------------------------------------------------------

if [[ -d "/etc/letsencrypt/live/${DOMAIN}" ]]; then
    log "certificate already present for $DOMAIN"
elif getent hosts "$DOMAIN" >/dev/null 2>&1; then
    log "requesting certificate via certbot --nginx"
    CERTBOT_EMAIL_ARGS=(--register-unsafely-without-email)
    [[ -n "$ACME_EMAIL" ]] && CERTBOT_EMAIL_ARGS=(--email "$ACME_EMAIL")
    certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --redirect \
        "${CERTBOT_EMAIL_ARGS[@]}" \
        || warn "certbot failed — service is up on HTTP, re-run once DNS resolves"
else
    warn "$DOMAIN does not resolve yet — skipping certbot."
    warn "Add an A record for $DOMAIN, then re-run: sudo certbot --nginx -d $DOMAIN"
fi

cat <<SUMMARY

────────────────────────────────────────────────────────────────────
 Provisioning complete.
────────────────────────────────────────────────────────────────────

  MCP endpoint   https://${DOMAIN}/mcp/   (trailing slash — /mcp 307s to it)
  SSE endpoint   https://${DOMAIN}/sse    (no trailing slash)
  Listening on   ${BIND_HOST}:${BIND_PORT} (localhost only)
  Bearer token   ${TOKEN}

  Token stored at ${TOKEN_FILE} (root-only, 0600).
  Rotate with:  sudo $0 ${DOMAIN} --rotate-token

  claude.ai custom connector config:

  {
    "type": "url",
    "url": "https://${DOMAIN}/mcp/",
    "name": "markitdown",
    "headers": {
      "Authorization": "Bearer ${TOKEN}"
    }
  }

────────────────────────────────────────────────────────────────────
SUMMARY
