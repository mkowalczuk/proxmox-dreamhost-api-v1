#!/usr/bin/env bash
# install.sh — Idempotent installer for the DreamHost v1 ACME DNS plugin on Proxmox VE
#
# What this script does:
#   1. Validates that the host is a Proxmox VE node.
#   2. Copies dns_dreamhost_v1.sh into the proxmox-acme dnsapi directory.
#   3. Adds the dreamhost_v1 entry to dns-challenge-schema.json so the plugin
#      appears in the Proxmox Web UI plugin dropdown.
#   4. Installs an apt post-invoke hook so upgrades to libproxmox-acme-plugins
#      re-apply both steps automatically.
#   5. Reloads pvedaemon and pveproxy.
#
# Idempotency: running the script multiple times is safe.

set -euo pipefail

PLUGIN_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/dns_dreamhost_v1.sh"
PLUGIN_DST="/usr/share/proxmox-acme/dnsapi/dns_dreamhost_v1.sh"
SCHEMA_FILE="/usr/share/proxmox-acme/dns-challenge-schema.json"
APT_HOOK="/etc/apt/apt.conf.d/99proxmox-dreamhost-v1"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

info()  { printf "${GREEN}[INFO]${NC}  %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${NC}  %s\n" "$*"; }
error() { printf "${RED}[ERROR]${NC} %s\n" "$*" >&2; }
die()   { error "$*"; exit 1; }

# ── Checks ────────────────────────────────────────────────────────────────────

check_root() {
  [[ "${EUID}" -eq 0 ]] || die "This script must be run as root (sudo ./install.sh)."
}

check_proxmox() {
  [[ -d "/usr/share/proxmox-acme/dnsapi" ]] || \
    die "Directory /usr/share/proxmox-acme/dnsapi not found. Is proxmox-acme installed?"
  [[ -f "${SCHEMA_FILE}" ]] || \
    die "${SCHEMA_FILE} not found. Is libproxmox-acme-plugins installed?"
}

check_plugin_src() {
  [[ -f "${PLUGIN_SRC}" ]] || die "Plugin source not found: ${PLUGIN_SRC}"
}

# ── Step 1: Copy plugin file ──────────────────────────────────────────────────

install_plugin_file() {
  if cmp -s "${PLUGIN_SRC}" "${PLUGIN_DST}" 2>/dev/null; then
    info "Plugin file already up-to-date at ${PLUGIN_DST}"
  else
    install -m 0644 -o root -g root "${PLUGIN_SRC}" "${PLUGIN_DST}"
    info "Installed ${PLUGIN_DST}"
  fi
}

# ── Step 2: Register in dns-challenge-schema.json ─────────────────────────────

register_schema() {
  if grep -q '"dreamhost_v1"' "${SCHEMA_FILE}"; then
    info "'dreamhost_v1' already present in ${SCHEMA_FILE}"
    return 0
  fi

  # Back up once; never overwrite an existing backup.
  local backup="${SCHEMA_FILE}.bak"
  if [[ ! -f "${backup}" ]]; then
    cp "${SCHEMA_FILE}" "${backup}"
    info "Backup created: ${backup}"
  fi

  # Insert the dreamhost_v1 entry immediately after the "dreamhost" line.
  # The entry needs one field: DH_API_V1_TOKEN.
  # Sed pattern: match the line containing "dreamhost": {}, then append after it.
  sed -i '/"dreamhost": {}/a\   "dreamhost_v1": {\n      "fields": {\n         "DH_API_V1_TOKEN": {\n            "description": "DreamHost API v1 Bearer token (scopes: dns:read, dns:write)",\n            "type": "string"\n         }\n      },\n      "name": "DreamHost v1"\n   },' "${SCHEMA_FILE}"

  info "Registered 'dreamhost_v1' in ${SCHEMA_FILE}"
}

# ── Step 3: apt post-invoke hook ──────────────────────────────────────────────

install_apt_hook() {
  local script_path
  script_path="$(realpath "${BASH_SOURCE[0]}")"

  if [[ -f "${APT_HOOK}" ]]; then
    info "apt hook already installed at ${APT_HOOK}"
    return 0
  fi

  cat > "${APT_HOOK}" <<EOF
// Automatically re-apply the DreamHost v1 ACME plugin after upgrades to
// libproxmox-acme-plugins (which ships dns-challenge-schema.json).
DPkg::Post-Invoke {
    "if dpkg -l libproxmox-acme-plugins 2>/dev/null | grep -q '^ii'; then ${script_path} --skip-services 2>&1 | logger -t proxmox-dreamhost-v1; fi";
};
EOF
  info "Installed apt post-invoke hook: ${APT_HOOK}"
}

# ── Step 4: Reload services ───────────────────────────────────────────────────

reload_services() {
  local skip_services="${1:-}"
  if [[ "${skip_services}" == "--skip-services" ]]; then
    return 0
  fi

  for svc in pvedaemon pveproxy; do
    if systemctl is-active --quiet "${svc}"; then
      if systemctl reload-or-restart "${svc}"; then
        info "Restarted ${svc}"
      else
        warn "Failed to restart ${svc} — you may need to restart it manually."
      fi
    else
      warn "${svc} is not running; skipping reload."
    fi
  done
}

# ── Main ──────────────────────────────────────────────────────────────────────

main() {
  local skip_services=""
  for arg in "$@"; do
    [[ "${arg}" == "--skip-services" ]] && skip_services="--skip-services"
  done

  check_root
  check_proxmox
  check_plugin_src

  info "Installing DreamHost v1 ACME plugin…"
  install_plugin_file
  register_schema
  install_apt_hook
  reload_services "${skip_services}"

  echo
  info "Installation complete."
  info "In the Proxmox Web UI: Datacenter → ACME → Challenge Plugins → Add"
  info "  Plugin ID : dreamhost-v1"
  info "  DNS API   : dreamhost_v1"
  info "  API Data  : DH_API_V1_TOKEN=<your_bearer_token>"
}

main "$@"
