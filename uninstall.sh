#!/usr/bin/env bash
# uninstall.sh — Removes the DreamHost v1 ACME DNS plugin from a Proxmox VE node.
#
# Actions performed:
#   1. Removes dns_dreamhost_v1.sh from the proxmox-acme dnsapi directory.
#   2. Removes the dreamhost_v1 entry from dns-challenge-schema.json
#      (restores from backup if one exists, otherwise removes surgically).
#   3. Removes the apt post-invoke hook.
#   4. Reloads pvedaemon and pveproxy.

set -euo pipefail

PLUGIN_DST="/usr/share/proxmox-acme/dnsapi/dns_dreamhost_v1.sh"
SCHEMA_FILE="/usr/share/proxmox-acme/dns-challenge-schema.json"
APT_HOOK="/etc/apt/apt.conf.d/99proxmox-dreamhost-v1"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

info()  { printf "${GREEN}[INFO]${NC}  %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${NC}  %s\n" "$*"; }
error() { printf "${RED}[ERROR]${NC} %s\n" "$*" >&2; }
die()   { error "$*"; exit 1; }

check_root() {
  [[ "${EUID}" -eq 0 ]] || die "This script must be run as root (sudo ./uninstall.sh)."
}

# ── Step 1: Remove plugin file ────────────────────────────────────────────────

remove_plugin_file() {
  if [[ -f "${PLUGIN_DST}" ]]; then
    rm -f "${PLUGIN_DST}"
    info "Removed ${PLUGIN_DST}"
  else
    info "Plugin file not found at ${PLUGIN_DST} (already removed)."
  fi
}

# ── Step 2: Deregister from dns-challenge-schema.json ────────────────────────

deregister_schema() {
  if [[ ! -f "${SCHEMA_FILE}" ]]; then
    warn "${SCHEMA_FILE} not found — skipping schema deregistration."
    return 0
  fi

  local backup="${SCHEMA_FILE}.bak"
  if [[ -f "${backup}" ]]; then
    cp "${backup}" "${SCHEMA_FILE}"
    info "Restored ${SCHEMA_FILE} from backup."
    return 0
  fi

  if ! grep -q '"dreamhost_v1"' "${SCHEMA_FILE}"; then
    info "'dreamhost_v1' not found in ${SCHEMA_FILE} (already removed)."
    return 0
  fi

  # Remove the dreamhost_v1 block: from the "dreamhost_v1": { line through
  # the closing },  line (the trailing comma form inserted by install.sh).
  sed -i '/"dreamhost_v1": {/,/^   },$/{ /^   },$/{ N; d }; d }' "${SCHEMA_FILE}"
  info "Removed 'dreamhost_v1' from ${SCHEMA_FILE}"
}

# ── Step 3: Remove apt hook ───────────────────────────────────────────────────

remove_apt_hook() {
  if [[ -f "${APT_HOOK}" ]]; then
    rm -f "${APT_HOOK}"
    info "Removed apt hook ${APT_HOOK}"
  else
    info "apt hook not found (already removed)."
  fi
}

# ── Step 4: Reload services ───────────────────────────────────────────────────

reload_services() {
  for svc in pvedaemon pveproxy; do
    if systemctl is-active --quiet "${svc}" 2>/dev/null; then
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
  check_root

  info "Uninstalling DreamHost v1 ACME plugin…"
  remove_plugin_file
  deregister_schema
  remove_apt_hook
  reload_services

  echo
  info "Uninstallation complete."
  warn "If you had ACME accounts configured with this plugin, remove them in"
  warn "Datacenter → ACME → Challenge Plugins before the next certificate renewal."
}

main "$@"
