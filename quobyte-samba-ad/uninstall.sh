#!/usr/bin/env bash
#
# Quobyte Samba/AD Gateway - uninstall / cleanup script.
#
# Reverses what setup.sh did: leaves the AD domain cleanly, removes the
# container and its volumes, optionally removes the built image, the project
# directory, firewall rules, and (only with explicit separate confirmation)
# Docker Engine itself.
#
# Usage: sudo ./uninstall.sh
#
set -euo pipefail

CONTAINER_NAME="quobyte-samba"
WORKDIR="/opt/quobyte-samba-ad"
IMAGE_NAME="localhost/quobyte-samba-ad:latest"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
c_reset='\033[0m'; c_red='\033[31m'; c_yellow='\033[33m'; c_green='\033[32m'; c_blue='\033[34m'
log_info() { printf "${c_blue}[*]${c_reset} %s\n" "$1"; }
log_ok()   { printf "${c_green}[ok]${c_reset} %s\n" "$1"; }
log_warn() { printf "${c_yellow}[!]${c_reset} %s\n" "$1"; }
log_err()  { printf "${c_red}[x]${c_reset} %s\n" "$1" >&2; }

confirm() {
  local reply
  read -r -p "$1 [y/N]: " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}

die() { log_err "$1"; exit 1; }

# ---------------------------------------------------------------------------
# Root check - re-exec under sudo if needed
# ---------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  log_warn "This script needs root privileges (manages services/containers/packages)."
  exec sudo -E bash "$0" "$@"
fi

echo "==============================================================="
echo " Quobyte Samba/AD Gateway - Uninstall"
echo "==============================================================="
echo

CONTAINER_EXISTS=false
if command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"; then
  CONTAINER_EXISTS=true
fi

if ! $CONTAINER_EXISTS && [[ ! -d "$WORKDIR" ]]; then
  log_warn "No '$CONTAINER_NAME' container and no $WORKDIR found - nothing from setup.sh appears to be installed."
  if ! command -v docker >/dev/null 2>&1; then
    log_info "Docker isn't installed either. Nothing to do."
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# Phase 1: Leave the AD domain cleanly (best-effort)
# ---------------------------------------------------------------------------
if $CONTAINER_EXISTS && docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
  if [[ -f "$WORKDIR/docker-compose.yml" ]]; then
    AD_USER_STORED="$(grep -oP '(?<=AD_ADMIN_USER=).*' "$WORKDIR/docker-compose.yml" || true)"
    AD_PASS_STORED="$(grep -oP '(?<=AD_ADMIN_PASSWORD=).*' "$WORKDIR/docker-compose.yml" || true)"
  else
    AD_USER_STORED=""
    AD_PASS_STORED=""
  fi

  if [[ -n "$AD_USER_STORED" && -n "$AD_PASS_STORED" ]]; then
    if confirm "Leave the AD domain cleanly before removing the container (uses the stored join credentials)"; then
      log_info "Leaving AD domain..."
      if docker exec "$CONTAINER_NAME" bash -c "echo \"\$AD_ADMIN_PASSWORD\" | net ads leave -U \"\$AD_ADMIN_USER\"" >/dev/null 2>&1; then
        log_ok "Left AD domain - machine account removed."
      else
        log_warn "Could not leave AD domain cleanly (network/creds issue). The computer account may be left behind in AD - clean it up manually if needed."
      fi
    fi
  else
    log_warn "Could not find stored AD credentials to leave the domain automatically."
    log_warn "The computer account for this host may be left behind in AD - clean it up manually if needed."
  fi
fi
echo

# ---------------------------------------------------------------------------
# Phase 2: Remove container + volumes
# ---------------------------------------------------------------------------
if $CONTAINER_EXISTS; then
  if confirm "Stop and remove the '$CONTAINER_NAME' container and its data volumes (samba_data, samba_config)"; then
    log_info "Removing container and volumes..."
    if [[ -f "$WORKDIR/docker-compose.yml" ]]; then
      (cd "$WORKDIR" && docker compose down -v) || docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
    else
      docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
    fi
    log_ok "Container and volumes removed."
  else
    log_warn "Skipped - container left running/present."
  fi
else
  log_info "No '$CONTAINER_NAME' container found."
fi
echo

# ---------------------------------------------------------------------------
# Phase 3: Remove built image
# ---------------------------------------------------------------------------
if command -v docker >/dev/null 2>&1 && docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
  if confirm "Remove the built image ($IMAGE_NAME)"; then
    docker rmi "$IMAGE_NAME" >/dev/null 2>&1 && log_ok "Image removed." || log_warn "Could not remove image (still in use?)."
  fi
fi
echo

# ---------------------------------------------------------------------------
# Phase 4: Remove project directory (contains the AD password - wipe it)
# ---------------------------------------------------------------------------
if [[ -d "$WORKDIR" ]]; then
  if confirm "Delete the project directory $WORKDIR (Dockerfile, entrypoint.sh, docker-compose.yml - the latter contains the AD admin password)"; then
    if [[ -f "$WORKDIR/docker-compose.yml" ]] && command -v shred >/dev/null 2>&1; then
      shred -u "$WORKDIR/docker-compose.yml" 2>/dev/null || rm -f "$WORKDIR/docker-compose.yml"
    fi
    rm -rf "$WORKDIR"
    log_ok "Project directory removed."
  fi
fi
echo

# ---------------------------------------------------------------------------
# Phase 5: Revert firewall rules opened by setup.sh
# ---------------------------------------------------------------------------
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  if confirm "Remove the Samba firewall rules setup.sh added to ufw (445/139/137/138)"; then
    ufw delete allow 445/tcp 2>/dev/null || true
    ufw delete allow 139/tcp 2>/dev/null || true
    ufw delete allow 137/udp 2>/dev/null || true
    ufw delete allow 138/udp 2>/dev/null || true
    log_ok "ufw rules removed."
  fi
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
  if confirm "Remove the Samba firewall service rule setup.sh added to firewalld"; then
    firewall-cmd --permanent --remove-service=samba >/dev/null || true
    firewall-cmd --reload >/dev/null || true
    log_ok "firewalld rule removed."
  fi
fi
echo

# ---------------------------------------------------------------------------
# Phase 6: Uninstall Docker Engine (host-wide - separate, stronger confirmation)
# ---------------------------------------------------------------------------
if command -v docker >/dev/null 2>&1; then
  log_warn "Docker Engine is host-wide software. Removing it affects ANY other containers or services"
  log_warn "on this host that use Docker, not just this gateway."
  OTHER_CONTAINERS="$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -vx "$CONTAINER_NAME" || true)"
  if [[ -n "$OTHER_CONTAINERS" ]]; then
    log_warn "Other containers currently exist on this host:"
    echo "$OTHER_CONTAINERS" | sed 's/^/      - /'
  fi
  if confirm "Uninstall Docker Engine and the compose plugin from this host"; then
    . /etc/os-release 2>/dev/null || true
    if command -v apt-get >/dev/null 2>&1; then
      apt-get purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1 || true
      apt-get autoremove -y >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      dnf remove -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
      yum remove -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1 || true
    else
      log_warn "Unrecognized package manager - remove the Docker packages manually."
    fi
    log_ok "Docker packages removed."

    if confirm "Also delete ALL Docker data (/var/lib/docker, /var/lib/containerd) - this destroys every image/volume/network on this host, not just this gateway's"; then
      rm -rf /var/lib/docker /var/lib/containerd
      log_ok "Docker data directories removed."
    else
      log_info "Left /var/lib/docker and /var/lib/containerd in place."
    fi
  else
    log_info "Docker left installed."
  fi
fi
echo

echo "==============================================================="
echo " Uninstall complete"
echo "==============================================================="
log_info "Native smbd/nmbd/winbind (if they were disabled by setup.sh) were left disabled."
log_info "Re-enable them manually only if you're intentionally moving away from the containerized gateway."
echo "==============================================================="
