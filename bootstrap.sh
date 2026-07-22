#!/usr/bin/env bash
#
# bootstrap.sh — provision markitdown-mcp behind Caddy with bearer-token auth.
#
#   Target:  Ubuntu 22.04 / 24.04 LTS (systemd, apt, ufw)
#   Usage:   sudo ./bootstrap.sh <domain> [acme-email]
#   Example: sudo ./bootstrap.sh mcp.example.com simon@fusioneta.com
#
# Idempotent: safe to re-run. The bearer token is generated once and reused on
# subsequent runs unless you pass --rotate-token.
#
# PREREQUISITE: <domain> must already have an A/AAAA record pointing at this
# droplet's public IP. Caddy provisions the TLS cert via an HTTP-01 challenge on
# port 80; if DNS is wrong or not yet propagated, cert issuance fails and the
# site will not serve HTTPS.

set -euo pipefail

# --- configuration -----------------------------------------------------------

VENV_DIR="/opt/markitdown-mcp"
SVC_USER="markitdown"
SVC_NAME="markitdown-mcp"
BIND_HOST="127.0.0.1"          # localhost ONLY — never 0.0.0.0
BIND_PORT="3001"
TOKEN_FILE="/etc/markitdown-mcp/token"
CADDYFILE="/etc/caddy/Caddyfile"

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

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must run as root: sudo $0 <domain> [acme-email]"
[[ -n "$DOMAIN" ]] || die "no domain given. Usage: sudo $0 <domain> [acme-email]"

# Reject the literal placeholder rather than trying to get a cert for it.
if [[ "$DOMAIN" == *"<"* || "$DOMAIN" == *"YOUR_DOMAIN"* ]]; then
    die "'$DOMAIN' looks like a placeholder. Pass your real hostname."
fi

log "Provisioning $SVC_NAME for https://$DOMAIN"

# --- 1. python 3.10+ and the venv -------------------------------------------

log "[1/6] Python and virtualenv"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates debian-keyring debian-archive-keyring apt-transport-https

# Ubuntu 22.04 ships 3.10, 24.04 ships 3.12 — both satisfy the >=3.10 floor.
# Only reach for deadsnakes if the distro python is genuinely too old.
need_deadsnakes=0
if command -v python3 >/dev/null 2>&1; then
    PYV=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')
    if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)'; then
        warn "system python3 is $PYV, need >= 3.10"
        need_deadsnakes=1
    fi
else
    need_deadsnakes=1
fi

if [[ $need_deadsnakes -eq 1 ]]; then
    log "installing python3.11 from deadsnakes"
    apt-get install -y -qq software-properties-common
    add-apt-repository -y ppa:deadsnakes/ppa
    apt-get update -qq
    apt-get install -y -qq python3.11 python3.11-venv python3.11-dev
    PYBIN="$(command -v python3.11)"
else
    apt-get install -y -qq python3-venv python3-dev
    PYBIN="$(command -v python3)"
fi

# markitdown[all] pulls native/media deps; these cover the common converters.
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
    || die "markitdown-mcp binary missing after install — check pip output above"

"$VENV_DIR/bin/pip" show markitdown-mcp | sed -n 's/^Version: /  markitdown-mcp /p'

# --- 2. service user ---------------------------------------------------------

log "[2/6] Dedicated service user '$SVC_USER'"

if ! id -u "$SVC_USER" >/dev/null 2>&1; then
    # --system: no aging/expiry, uid from the system range.
    # --no-create-home + nologin: this account cannot be logged into.
    useradd --system --no-create-home --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$SVC_USER"
    log "created $SVC_USER"
else
    log "$SVC_USER already exists"
fi

# The venv is read-only to the service; root owns it, service user only reads.
chown -R root:root "$VENV_DIR"
chmod -R go-w "$VENV_DIR"

# --- 3. bearer token ---------------------------------------------------------

log "[3/6] Bearer token"

install -d -m 0700 -o root -g root "$(dirname "$TOKEN_FILE")"

if [[ -f "$TOKEN_FILE" && $ROTATE_TOKEN -eq 0 ]]; then
    log "reusing existing token from $TOKEN_FILE (pass --rotate-token to replace)"
else
    [[ -f "$TOKEN_FILE" ]] && warn "rotating token — existing clients will break"
    openssl rand -hex 32 > "$TOKEN_FILE"
    log "generated new 256-bit token"
fi
chmod 0600 "$TOKEN_FILE"
TOKEN="$(cat "$TOKEN_FILE")"

[[ ${#TOKEN} -eq 64 ]] || die "token in $TOKEN_FILE is malformed (expected 64 hex chars)"

# --- 4. systemd unit ---------------------------------------------------------

log "[4/6] systemd unit"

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
# markitdown's convert_to_markdown will read any file the service user can
# reach and fetch arbitrary network URIs. These directives shrink that blast
# radius; they are load-bearing, not decoration.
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
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

# Block egress to link-local, which is where DigitalOcean's metadata service
# lives (169.254.169.254). Without this, anyone holding the bearer token can
# ask the server to fetch droplet metadata and any user-data baked in at
# create time. This is an EGRESS filter and must live here, not in Caddy.
IPAddressDeny=169.254.0.0/16
IPAddressDeny=fe80::/10

# Uncomment to additionally block all RFC1918 space, preventing the server
# from being used to probe your VPC. Leave commented if you need it to fetch
# from internal hosts.
#IPAddressDeny=10.0.0.0/8
#IPAddressDeny=172.16.0.0/12
#IPAddressDeny=192.168.0.0/16

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable "$SVC_NAME" >/dev/null        # survives reboot
systemctl restart "$SVC_NAME"

sleep 3
systemctl is-active --quiet "$SVC_NAME" \
    || { journalctl -u "$SVC_NAME" -n 40 --no-pager; die "$SVC_NAME failed to start"; }
log "$SVC_NAME is active and enabled"

# --- 5. caddy ----------------------------------------------------------------

log "[5/6] Caddy reverse proxy"

if ! command -v caddy >/dev/null 2>&1; then
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
        > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -qq
    apt-get install -y -qq caddy
else
    log "caddy already installed"
fi

[[ -f "$CADDYFILE" && ! -f "${CADDYFILE}.orig" ]] && cp "$CADDYFILE" "${CADDYFILE}.orig"

cat > "$CADDYFILE" <<CADDY
# Managed by bootstrap.sh — regenerated on each run.
$( [[ -n "$ACME_EMAIL" ]] && printf '{\n\temail %s\n}\n' "$ACME_EMAIL" )
${DOMAIN} {
	# Reject anything not presenting the exact bearer token, BEFORE the
	# request is proxied. 'not header' matches when the header is absent,
	# empty, or any value other than the one below.
	@unauthorized not header Authorization "Bearer ${TOKEN}"
	respond @unauthorized "Unauthorized" 401 {
		close
	}

	reverse_proxy ${BIND_HOST}:${BIND_PORT} {
		# Streamable HTTP and SSE are long-lived streaming responses.
		# Without disabling response buffering, replies stall.
		flush_interval -1
	}

	header {
		Strict-Transport-Security "max-age=31536000; includeSubDomains"
		X-Content-Type-Options "nosniff"
		-Server
	}

	log {
		output file /var/log/caddy/access.log
		# Do not log the Authorization header into access logs.
		format json
	}
}
CADDY

# Caddyfile holds the token in cleartext — keep it off world-readable mode.
chown root:caddy "$CADDYFILE"
chmod 0640 "$CADDYFILE"
install -d -m 0755 -o caddy -g caddy /var/log/caddy

caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null \
    || die "Caddyfile failed validation"

systemctl enable caddy >/dev/null
systemctl reload caddy 2>/dev/null || systemctl restart caddy
log "caddy configured for $DOMAIN"

# --- 6. firewall -------------------------------------------------------------

log "[6/6] Firewall"

apt-get install -y -qq ufw

# Allow SSH BEFORE enabling, or enabling ufw over an SSH session locks you out.
ufw allow 22/tcp   >/dev/null
ufw allow 80/tcp   >/dev/null
ufw allow 443/tcp  >/dev/null
ufw default deny incoming  >/dev/null
ufw default allow outgoing >/dev/null
ufw --force enable >/dev/null

log "ufw active — 22, 80, 443 only"
ufw status verbose | sed 's/^/  /'

# --- summary -----------------------------------------------------------------

cat <<SUMMARY

────────────────────────────────────────────────────────────────────
 Provisioning complete.
────────────────────────────────────────────────────────────────────

  MCP endpoint   https://${DOMAIN}/mcp
  SSE endpoint   https://${DOMAIN}/sse
  Bearer token   ${TOKEN}

  Token is stored at ${TOKEN_FILE} (root-only, 0600).
  Rotate with:  sudo $0 ${DOMAIN} --rotate-token

  claude.ai custom connector config:

  {
    "type": "url",
    "url": "https://${DOMAIN}/mcp",
    "name": "markitdown",
    "headers": {
      "Authorization": "Bearer ${TOKEN}"
    }
  }

  Now run ./verify.sh ${DOMAIN} to confirm all five checks.

────────────────────────────────────────────────────────────────────
SUMMARY
