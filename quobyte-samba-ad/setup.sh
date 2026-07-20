#!/usr/bin/env bash
#
# Quobyte Samba/AD Gateway - single-container setup script.
#
# Prepares host prerequisites (Docker, FUSE check, native-Samba conflict check,
# firewall) and deploys one quobyte-samba-ad container joined to your AD domain,
# serving a Quobyte volume over SMB.
#
# Usage: sudo ./setup.sh
#
set -euo pipefail

CONTAINER_NAME="quobyte-samba"
WORKDIR="/opt/quobyte-samba-ad"
SMB_PORTS_TCP=(445 139)
SMB_PORTS_UDP=(137 138)

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
c_reset='\033[0m'; c_red='\033[31m'; c_yellow='\033[33m'; c_green='\033[32m'; c_blue='\033[34m'
log_info() { printf "${c_blue}[*]${c_reset} %s\n" "$1"; }
log_ok()   { printf "${c_green}[ok]${c_reset} %s\n" "$1"; }
log_warn() { printf "${c_yellow}[!]${c_reset} %s\n" "$1"; }
log_err()  { printf "${c_red}[x]${c_reset} %s\n" "$1" >&2; }

confirm() {
  # confirm "question" -> returns 0 for yes
  local reply
  read -r -p "$1 [y/N]: " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}

die() { log_err "$1"; exit 1; }

# ---------------------------------------------------------------------------
# Root check - re-exec under sudo if needed
# ---------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  log_warn "This script needs root privileges (installs packages, manages services/containers)."
  exec sudo -E bash "$0" "$@"
fi

echo "==============================================================="
echo " Quobyte Samba/AD Gateway - Setup"
echo "==============================================================="
echo

# ---------------------------------------------------------------------------
# Phase 1: Preflight checks (read-only, no changes made)
# ---------------------------------------------------------------------------
log_info "Running preflight checks..."

NATIVE_SAMBA_ACTIVE=false
if systemctl is-active --quiet smbd 2>/dev/null || systemctl is-active --quiet nmbd 2>/dev/null || systemctl is-active --quiet winbind 2>/dev/null; then
  NATIVE_SAMBA_ACTIVE=true
  log_warn "Native smbd/nmbd/winbind service(s) are currently active on this host."
  log_warn "They must be stopped and disabled before this container can bind ports 445/139/137/138."
fi

if [[ ! -e /dev/fuse ]]; then
  die "/dev/fuse not found on this host. FUSE is required for the Quobyte client mount inside the container."
fi
log_ok "/dev/fuse present."

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  log_ok "Docker + compose plugin already installed."
  NEED_DOCKER_INSTALL=false
else
  log_info "Docker (or the compose plugin) is not installed yet - will install it."
  NEED_DOCKER_INSTALL=true
fi

# An existing container from a prior run of this script is the one case where
# "something is already holding the SMB ports" is expected and safe to resolve
# automatically (with confirmation) - so resolve it *before* the port check below.
if command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"; then
  log_warn "A container named '$CONTAINER_NAME' already exists (from a previous run)."
  if ! confirm "Remove it and redeploy fresh"; then
    die "Aborted - resolve the existing '$CONTAINER_NAME' container manually and re-run."
  fi
  log_info "Removing existing '$CONTAINER_NAME' container..."
  (cd "$WORKDIR" 2>/dev/null && docker compose down -v) || docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
  log_ok "Existing container removed."
fi

PORTS_BUSY=false
for p in "${SMB_PORTS_TCP[@]}" "${SMB_PORTS_UDP[@]}"; do
  if ss -tulnH 2>/dev/null | awk '{print $5}' | grep -qE ":$p\$"; then
    PORTS_BUSY=true
  fi
done

if $PORTS_BUSY && ! $NATIVE_SAMBA_ACTIVE; then
  log_err "Port 445/139/137/138 is already in use by something other than native Samba."
  log_err "This script only knows how to resolve a conflict caused by smbd/nmbd/winbind, or its own previous container."
  ss -tulnH 2>/dev/null | grep -E ":(445|139|137|138)\b" || true
  die "Free up these ports (or investigate what's using them) before re-running."
fi

echo

# ---------------------------------------------------------------------------
# Phase 2: Interactive prompts
# ---------------------------------------------------------------------------
log_info "Enter the AD and Quobyte details for this gateway."
echo

prompt_required() {
  local __var="$1" __text="$2" __default="${3:-}" __val
  while true; do
    if [[ -n "$__default" ]]; then
      read -r -p "$__text [$__default]: " __val
      __val="${__val:-$__default}"
    else
      read -r -p "$__text: " __val
    fi
    if [[ -n "$__val" ]]; then
      printf -v "$__var" '%s' "$__val"
      break
    fi
    log_warn "This value is required."
  done
}

prompt_optional() {
  local __var="$1" __text="$2" __val
  read -r -p "$__text (optional, press enter to skip): " __val
  printf -v "$__var" '%s' "$__val"
}

prompt_secret() {
  local __var="$1" __text="$2" __val
  while true; do
    read -r -s -p "$__text: " __val; echo
    if [[ -n "$__val" ]]; then
      printf -v "$__var" '%s' "$__val"
      break
    fi
    log_warn "This value is required."
  done
}

prompt_ip() {
  local __var="$1" __text="$2" __val
  local ip_re='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$'
  while true; do
    read -r -p "$__text: " __val
    if [[ "$__val" =~ $ip_re ]]; then
      printf -v "$__var" '%s' "$__val"
      break
    fi
    log_warn "Enter a valid IPv4 address."
  done
}

prompt_required AD_REALM        "AD realm (e.g. CORP.INTERNAL)"
AD_REALM="${AD_REALM^^}"
prompt_required AD_ADMIN_USER   "AD admin username" "administrator"
prompt_secret   AD_ADMIN_PASSWORD "AD admin password"
prompt_ip       AD_DNS_SERVER   "AD DNS server IP"
prompt_required QUOBYTE_REGISTRY "Quobyte registry (DNS name or comma-separated IPs)"
prompt_required QUOBYTE_VOLUME  "Quobyte volume name"
prompt_required SAMBA_SHARE_NAME "Samba share name" "quobyte"
prompt_optional AD_ACCESS_GROUP "Restrict share to AD group (e.g. Quobyte-Share-Access)"

echo
echo "---------------------------------------------------------------"
echo " Summary"
echo "---------------------------------------------------------------"
printf "  %-22s %s\n" "AD realm:"          "$AD_REALM"
printf "  %-22s %s\n" "AD admin user:"     "$AD_ADMIN_USER"
printf "  %-22s %s\n" "AD admin password:" "********"
printf "  %-22s %s\n" "AD DNS server:"     "$AD_DNS_SERVER"
printf "  %-22s %s\n" "Quobyte registry:"  "$QUOBYTE_REGISTRY"
printf "  %-22s %s\n" "Quobyte volume:"    "$QUOBYTE_VOLUME"
printf "  %-22s %s\n" "Share name:"        "$SAMBA_SHARE_NAME"
printf "  %-22s %s\n" "Restricted to group:" "${AD_ACCESS_GROUP:-<none - any domain user>}"
printf "  %-22s %s\n" "Container name:"    "$CONTAINER_NAME"
echo "---------------------------------------------------------------"
echo
confirm "Proceed with setup using these values" || die "Aborted by user."
echo

# ---------------------------------------------------------------------------
# Phase 3: Prerequisites
# ---------------------------------------------------------------------------
if $NEED_DOCKER_INSTALL; then
  log_info "Installing Docker Engine + compose plugin..."
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
  sh /tmp/get-docker.sh
  rm -f /tmp/get-docker.sh
  systemctl enable --now docker
  log_ok "Docker installed."
fi

if $NATIVE_SAMBA_ACTIVE; then
  log_warn "About to stop and disable native smbd/nmbd/winbind on this host."
  confirm "Confirm: stop and disable native Samba now" || die "Aborted - cannot proceed while native Samba holds the SMB ports."
  systemctl stop smbd nmbd winbind 2>/dev/null || true
  systemctl disable smbd nmbd winbind 2>/dev/null || true
  log_ok "Native Samba stopped and disabled."
fi

# Open firewall ports if a firewall manager is active
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log_info "ufw is active - opening Samba ports."
  ufw allow 445/tcp 139/tcp 137/udp 138/udp comment 'Quobyte Samba AD gateway' >/dev/null || true
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
  log_info "firewalld is active - opening Samba ports."
  firewall-cmd --permanent --add-service=samba >/dev/null || true
  firewall-cmd --reload >/dev/null || true
fi

echo

# ---------------------------------------------------------------------------
# Phase 4: Write project files and deploy
# ---------------------------------------------------------------------------
log_info "Writing project files to $WORKDIR ..."
mkdir -p "$WORKDIR"

cat > "$WORKDIR/Dockerfile" <<'EOF'
FROM quay.io/quobyte/quobyte-client:4.7

# Install Samba and AD integration tools
RUN apt-get update && apt-get install -y \
    samba \
    winbind \
    libpam-winbind \
    libnss-winbind \
    krb5-user \
    attr \
    procps \
    && rm -rf /var/lib/apt/lists/*

# Copy the custom entrypoint
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Expose Samba ports
EXPOSE 137/udp 138/udp 139/tcp 445/tcp

ENTRYPOINT ["/entrypoint.sh"]
EOF

cat > "$WORKDIR/entrypoint.sh" <<'EOF'
#!/bin/bash
set -e

# Default values
AD_REALM=${AD_REALM^^} # Uppercase
AD_DOMAIN_SHORT=${AD_DOMAIN_SHORT:-${AD_REALM%%.*}}
AD_NETBIOS_NAME=${AD_NETBIOS_NAME:-$(hostname -s | cut -c1-15)}
QUOBYTE_MOUNT_POINT=${QUOBYTE_MOUNT_POINT:-/quobyte}
SAMBA_SHARE_NAME=${SAMBA_SHARE_NAME:-quobyte}

echo "Configuring Kerberos..."
cat > /etc/krb5.conf <<KEOF
[libdefaults]
    default_realm = ${AD_REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = true
KEOF

echo "Configuring Samba..."
cat > /etc/samba/smb.conf <<SEOF
[global]
   workgroup = ${AD_DOMAIN_SHORT}
   security = ADS
   realm = ${AD_REALM}
   netbios name = ${AD_NETBIOS_NAME}

   winbind refresh tickets = Yes
   vfs objects = acl_xattr
   map acl inherit = Yes
   store dos attributes = Yes

   # Use winbind for id mapping
   idmap config * : backend = tdb
   idmap config * : range = 3000-7999
   idmap config ${AD_DOMAIN_SHORT} : backend = rid
   idmap config ${AD_DOMAIN_SHORT} : range = 10000-999999

   template shell = /bin/bash
   template homedir = /home/%U

   # Performance/Logging
   log level = 1
   max log size = 1000
   logging = syslog

[${SAMBA_SHARE_NAME}]
   path = ${QUOBYTE_MOUNT_POINT}
   read only = no
   guest ok = no
   browsable = yes
SEOF

if [[ -n "${AD_ACCESS_GROUP:-}" ]]; then
  echo "   valid users = @\"${AD_DOMAIN_SHORT}\\${AD_ACCESS_GROUP}\"" >> /etc/samba/smb.conf
fi

echo "Updating nsswitch.conf..."
sed -i 's/^passwd:.*$/passwd:         files winbind/' /etc/nsswitch.conf
sed -i 's/^group:.*$/group:          files winbind/' /etc/nsswitch.conf

# Check if we are already joined
if ! net ads testjoin > /dev/null 2>&1; then
    if [[ -n "$AD_ADMIN_USER" && -n "$AD_ADMIN_PASSWORD" ]]; then
        echo "Joining AD domain ${AD_REALM}..."
        echo "$AD_ADMIN_PASSWORD" | net ads join -U "$AD_ADMIN_USER"
    else
        echo "ERROR: Not joined to AD and AD_ADMIN_USER/AD_ADMIN_PASSWORD not provided."
        exit 1
    fi
else
    echo "Already joined to AD domain."
fi

echo "Starting Winbind..."
winbindd -D

echo "Starting Samba (nmbd)..."
nmbd -D

echo "Starting Samba (smbd)..."
smbd -D

echo "Mounting Quobyte..."
mkdir -p "${QUOBYTE_MOUNT_POINT}"
echo "${QUOBYTE_REGISTRY}/${QUOBYTE_VOLUME}"
/usr/bin/mount.quobyte -f \
    -d "${QUOBYTE_LOG_LEVEL:-INFO}" \
    "${QUOBYTE_REGISTRY}/${QUOBYTE_VOLUME}" \
    "${QUOBYTE_MOUNT_POINT}"
EOF
chmod +x "$WORKDIR/entrypoint.sh"

cat > "$WORKDIR/docker-compose.yml" <<EOF
services:
  quobyte-samba:
    image: localhost/quobyte-samba-ad:latest
    build: .
    container_name: ${CONTAINER_NAME}
    privileged: true
    devices:
      - /dev/fuse:/dev/fuse
    network_mode: host
    dns:
      - ${AD_DNS_SERVER}
    ulimits:
      nofile:
        soft: 16384
        hard: 16384
    environment:
      - QUOBYTE_REGISTRY=${QUOBYTE_REGISTRY}
      - AD_REALM=${AD_REALM}
      - AD_ADMIN_USER=${AD_ADMIN_USER}
      - AD_ADMIN_PASSWORD=${AD_ADMIN_PASSWORD}
      - QUOBYTE_VOLUME=${QUOBYTE_VOLUME}
      - SAMBA_SHARE_NAME=${SAMBA_SHARE_NAME}
      - AD_ACCESS_GROUP=${AD_ACCESS_GROUP}
    volumes:
      - samba_data:/var/lib/samba
      - samba_config:/etc/samba
    restart: always
volumes:
  samba_data:
  samba_config:
EOF
chmod 600 "$WORKDIR/docker-compose.yml"  # contains AD_ADMIN_PASSWORD

log_ok "Project files written."
echo

log_info "Building container image (this can take a minute)..."
(cd "$WORKDIR" && docker compose build)
log_ok "Image built."

log_info "Starting container..."
(cd "$WORKDIR" && docker compose up -d)
log_ok "Container started."
echo

# ---------------------------------------------------------------------------
# Phase 5: Verification
# ---------------------------------------------------------------------------
log_info "Verifying AD join (retrying for up to 90s, a first-attempt failure followed by an automatic retry is normal)..."
JOINED=false
for i in $(seq 1 18); do
  if docker exec "$CONTAINER_NAME" net ads testjoin >/dev/null 2>&1; then
    JOINED=true
    break
  fi
  sleep 5
done

if ! $JOINED; then
  log_err "AD join did not succeed within 90s. Recent container logs:"
  docker logs --tail 40 "$CONTAINER_NAME" || true
  die "Setup failed - resolve the AD join issue above and re-run."
fi
log_ok "AD join confirmed (net ads testjoin)."

if docker exec "$CONTAINER_NAME" wbinfo -t >/dev/null 2>&1; then
  log_ok "Winbind trust check passed."
else
  log_warn "Winbind trust check failed - domain auth may not be working yet, check 'docker logs $CONTAINER_NAME'."
fi

if docker exec "$CONTAINER_NAME" mountpoint -q /quobyte 2>/dev/null; then
  log_ok "Quobyte volume mounted."
else
  log_warn "Could not confirm Quobyte mount - check 'docker logs $CONTAINER_NAME'."
fi

# ---------------------------------------------------------------------------
# Phase 6: Summary
# ---------------------------------------------------------------------------
GATEWAY_HOST="$(hostname -s)"
REALM_LOWER="${AD_REALM,,}"

echo
echo "==============================================================="
echo " Setup complete"
echo "==============================================================="
echo "  Share (UNC):    \\\\${GATEWAY_HOST}.${REALM_LOWER}\\${SAMBA_SHARE_NAME}"
echo "  Access:         ${AD_ACCESS_GROUP:+members of ${AD_REALM%%.*}\\${AD_ACCESS_GROUP} only}${AD_ACCESS_GROUP:-any authenticated ${AD_REALM%%.*} domain user}"
echo
echo "  Windows:   net use Z: \\\\${GATEWAY_HOST}.${REALM_LOWER}\\${SAMBA_SHARE_NAME} /persistent:yes"
echo "  Linux:     mount -t cifs //${GATEWAY_HOST}.${REALM_LOWER}/${SAMBA_SHARE_NAME} /mnt/quobyte -o sec=krb5,multiuser"
echo "  macOS:     mount_smbfs //${AD_REALM%%.*}\\;username@${GATEWAY_HOST}.${REALM_LOWER}/${SAMBA_SHARE_NAME} /Volumes/quobyte"
echo
echo "  Logs:      docker logs -f $CONTAINER_NAME"
echo "  Config:    $WORKDIR/docker-compose.yml (mode 600 - contains AD_ADMIN_PASSWORD)"
echo "==============================================================="
