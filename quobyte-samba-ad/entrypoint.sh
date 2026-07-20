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
# Note: we don't 'exec' here because we want to keep the container running and manage services.
# But we need to keep the process running. mount.quobyte -f is good for that.
# However, if we want to monitor samba too, we might need a loop.
echo "${QUOBYTE_REGISTRY}/${QUOBYTE_VOLUME}"
/usr/bin/mount.quobyte -f \
    -d "${QUOBYTE_LOG_LEVEL:-INFO}" \
    "${QUOBYTE_REGISTRY}/${QUOBYTE_VOLUME}" \
    "${QUOBYTE_MOUNT_POINT}"
