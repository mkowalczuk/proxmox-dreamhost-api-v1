# proxmox-dreamhost-api-v1

An [acme.sh](https://github.com/acmesh-official/acme.sh)-compatible DNS API plugin for Proxmox VE that uses the **DreamHost REST API v1** (`api.dreamhost.com/v1`) with scoped Bearer tokens.

## Overview & Why This Exists

DreamHost deprecated their legacy query-string API (`api.dreamhost.com?cmd=…&key=…`) in 2026. Existing legacy API keys no longer work, and the legacy key management page has been moved to a "Legacy API Keys" section of the panel with no path to creating new ones.

Proxmox VE's built-in `dreamhost` ACME plugin targets that deprecated API, so certificate renewal on PVE nodes now fails out of the box. This plugin replaces it.

DreamHost's **v1 REST API** supports scoped Bearer tokens with per-operation permissions. This plugin requires only `dns:read` and `dns:write` scopes, limiting the blast radius of a compromised token. It is a drop-in replacement: same acme.sh plugin interface, same Proxmox UI workflow, different API and token format.

## Prerequisites

| Requirement | Notes |
|---|---|
| Proxmox VE 7.x or 8.x | `proxmox-acme` must be installed |
| DreamHost API v1 token | Create one at <https://panel.dreamhost.com/?tree=api.dashboard> |
| Token scopes | `dns:read` and `dns:write` |
| Root access on the PVE node | The installer copies files to system paths |

## Quick Installation

```bash
git clone https://github.com/mkowalczuk/proxmox-dreamhost-api-v1.git
cd proxmox-dreamhost-api-v1
sudo ./install.sh
```

The installer:
1. Copies `dns_dreamhost_v1.sh` to `/usr/share/proxmox-acme/dnsapi/`.
2. Adds the `dreamhost_v1` entry to `/usr/share/proxmox-acme/dns-challenge-schema.json` so the plugin appears in the Proxmox Web UI dropdown.
3. Installs an apt post-invoke hook (`/etc/apt/apt.conf.d/99proxmox-dreamhost-v1`) that re-applies both steps automatically whenever `libproxmox-acme-plugins` is upgraded — so a PVE package update won't silently break certificate renewal.
4. Reloads `pvedaemon` and `pveproxy` so the new plugin appears in the UI immediately.

The script is idempotent: re-running it is safe.

## Proxmox Web UI Configuration

Navigate to **Datacenter → ACME → Challenge Plugins → Add** and fill in:

| Field | Value |
|---|---|
| **Plugin ID** | `dreamhost-v1` |
| **DNS API** | `dreamhost_v1` |
| **API Data** | `DH_API_V1_TOKEN=your_bearer_token_here` |

Click **Add** to save.

Then assign the plugin to an ACME account under **Datacenter → ACME → Accounts**, and attach it to the domain entries of your PVE node under **Node → Certificates → ACME**.

## Command-Line / acme.sh Usage

If you use acme.sh directly (outside of Proxmox):

```bash
export DH_API_V1_TOKEN="your_bearer_token_here"
acme.sh --issue \
  --dns dns_dreamhost_v1 \
  -d pve.example.com \
  -d "*.pve.example.com"
```

The token is persisted in your acme.sh account configuration after the first run.

## Ordering a Certificate via pvenode

```bash
pvenode acme cert order
```

Watch progress:

```bash
journalctl -fu pvedaemon | grep -i acme
```

## Troubleshooting

| Symptom | Fix |
|---|---|
| Plugin not visible in UI after install | Run `systemctl restart pvedaemon pveproxy` manually |
| `DH_API_V1_TOKEN is not set` | Set `DH_API_V1_TOKEN` in the ACME plugin's **API Data** field |
| `Could not find a hosted zone` | Ensure the domain is managed by this DreamHost account; check the token has `dns:read` scope |
| `task … ended with status 'failure'` | The DreamHost API rejected the DNS change; verify the token has `dns:write` scope and the record is not protected |
| Plugin overwritten after `apt upgrade` | Confirm the apt hook is in place: `cat /etc/apt/apt.conf.d/99proxmox-dreamhost-v1` |
| Duplicate TXT records accumulate | A previous run may have left a stale record; remove it in the DreamHost panel |

### Manual test without Proxmox

```bash
# Source acme.sh helpers (adjust path as needed).
. /usr/share/proxmox-acme/acme.sh --source-only 2>/dev/null || \
. ~/.acme.sh/acme.sh --source-only

export DH_API_V1_TOKEN="your_token"
. /usr/share/proxmox-acme/dnsapi/dns_dreamhost_v1.sh

dns_dreamhost_v1_add "_acme-challenge.pve.example.com" "testvalue123"
# Verify: dig TXT _acme-challenge.pve.example.com
dns_dreamhost_v1_rm  "_acme-challenge.pve.example.com" "testvalue123"
```

## Uninstallation

```bash
sudo ./uninstall.sh
```

This removes the plugin file, the apt hook, and the `dreamhost_v1` registration from `DNSChallenge.pm` (restoring from the backup made during installation).

## How It Works

1. **Zone discovery** — strips leading DNS labels from the requested FQDN, querying `GET /v1/dns/{candidate}` at each step, until the DreamHost API returns a valid zone (200 OK with a `data` array) or returns `domain_not_found`.
2. **Record creation** — `POST /v1/dns/{zone}` with `{"records":[{"name":"<relname>","type":"TXT","fields":{"content":"<token>"}}]}`. The API returns a `taskId` immediately (HTTP 202).
3. **Task polling** — polls `GET /v1/tasks/{taskId}` every 2 seconds (up to 60 seconds) until the status is `success`, `failure`, `died`, `killed`, or `canceled`.
4. **Record removal** — first GETs existing TXT records to find the exact canonical `value` field (required by the DreamHost DELETE endpoint), then sends `DELETE /v1/dns/{zone}` with `{"record":{"name":"<relname>","type":"TXT","value":"<canonical>"}}` and polls the task.

## License

MIT — see [LICENSE](LICENSE).
