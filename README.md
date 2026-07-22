# markitdown-mcp deployment

Provisioning scripts to run [microsoft/markitdown](https://github.com/microsoft/markitdown)'s
`markitdown-mcp` server on an Ubuntu host, behind Caddy with automatic HTTPS and
bearer-token authentication.

Target: **Ubuntu 22.04 / 24.04 LTS** (systemd, apt, ufw). These scripts do not
run on macOS.

## Layout

| File | Purpose |
|---|---|
| `bootstrap.sh` | Idempotent provisioning — Python venv, service user, systemd unit, Caddy, ufw |
| `verify.sh` | Checks the five acceptance criteria after provisioning |
| `bootstrap-nginx.sh` | Same, for a host that **already runs nginx** — no Caddy, no ufw |
| `verify-nginx.sh` | Acceptance checks for the nginx variant |

### Which one do I run?

On a **fresh, dedicated** droplet: `bootstrap.sh`.

On a host **already serving other sites through nginx**: `bootstrap-nginx.sh`.
Running `bootstrap.sh` there will install Caddy, which then cannot bind :80/:443
because nginx holds them, and `ufw --force enable` will allow only 22/80/443 —
firewalling off every other port the box was serving on. Both are hard to
notice until something else goes down.

The nginx variant binds **3004** rather than 3001, gets its cert from certbot
rather than Caddy's ACME, and leaves ufw alone.

> **Gotcha, applies to both:** `markitdown[all]` pulls onnxruntime/BLAS, which
> call `mbind()` at startup. That syscall is in systemd's `@resources` set, so
> `SystemCallFilter=~@resources` kills the process with SIGSYS (`status=31/SYS`)
> in a restart loop that still reports `active` to a naive health check. Both
> scripts re-allow `mbind` specifically and keep the rest of the set denied.

> **Endpoint paths:** MCP is served at `/mcp/` **with** a trailing slash (`/mcp`
> 307s to it, using an absolute `Location` built from the bind address — so a
> reverse proxy needs `proxy_redirect` or clients get handed `127.0.0.1`).
> `/sse` takes **no** trailing slash.

## Prerequisites

1. An Ubuntu droplet you can `sudo` on.
2. A DNS **A record** for your domain already pointing at the droplet's public IP.
   Caddy gets its certificate via an HTTP-01 challenge on port 80 — if DNS isn't
   resolving yet, cert issuance fails and the site won't serve HTTPS.

## Usage

```bash
scp bootstrap.sh verify.sh root@<droplet-ip>:/root/
ssh root@<droplet-ip>

chmod +x bootstrap.sh verify.sh
sudo ./bootstrap.sh mcp.example.com you@example.com
sudo ./verify.sh   mcp.example.com
```

`bootstrap.sh` prints the endpoint URL, the bearer token, and a ready-to-paste
claude.ai connector config when it finishes.

Re-running is safe. The token is generated once and reused; pass
`--rotate-token` to replace it (existing clients will break).

## What gets created

| Path | What |
|---|---|
| `/opt/markitdown-mcp` | Python venv, root-owned, read-only to the service |
| `/etc/markitdown-mcp/token` | The bearer token, `0600` root-only |
| `/etc/systemd/system/markitdown-mcp.service` | The unit |
| `/etc/caddy/Caddyfile` | Reverse proxy + auth gate, `0640` `root:caddy` |

The original Caddyfile is preserved as `/etc/caddy/Caddyfile.orig` on first run.

## Security model

The server listens on `127.0.0.1:3001` only. Nothing but Caddy can reach it, and
ufw allows just 22, 80 and 443 inbound. Caddy rejects any request whose
`Authorization` header is not exactly `Bearer <token>` with a 401, before the
request is proxied.

**Understand what the token does and does not protect.** Upstream is explicit
that markitdown-mcp is intended for local use with trusted agents, and that its
`convert_to_markdown` tool can read any file the server's user can access, or
any data from the network. The token controls *who* can call the server — it
does not constrain *what* a caller can then make it do. Anyone holding it gets,
through your host:

- **Local file read** via `file://` URIs, scoped to the `markitdown` user.
  That user is a no-login system account with no home directory, and the unit
  sets `ProtectHome=true` and `ProtectSystem=strict`.
- **Server-side request forgery** — the ability to make your droplet issue
  outbound requests. The unit sets `IPAddressDeny=169.254.0.0/16` to block the
  cloud metadata endpoint (`169.254.169.254`), which on DigitalOcean exposes
  droplet metadata and any user-data supplied at create time.

`IPAddressDeny` is an **egress** filter and belongs in the systemd unit. Caddy
only sees inbound traffic and cannot restrict where markitdown connects out to.

To also stop the server being used to probe your private network, uncomment the
RFC1918 `IPAddressDeny` lines in `bootstrap.sh` before running it. They're off
by default in case you need to convert documents from internal hosts.

Treat the token as a production credential: it is a bearer credential with no
expiry, so anyone who obtains it has full access until you rotate.

## Connecting from claude.ai

Add as a custom connector (Streamable HTTP):

```json
{
  "type": "url",
  "url": "https://<your-domain>/mcp",
  "name": "markitdown",
  "headers": {
    "Authorization": "Bearer <token>"
  }
}
```

The server also exposes `/sse` for clients that need Server-Sent Events.
