FROM quay.io/quobyte/quobyte-client:4.7

# Install Samba and AD integration tools
RUN apt-get update && apt-get install -y     samba     winbind     libpam-winbind     libnss-winbind     krb5-user     attr     procps     && rm -rf /var/lib/apt/lists/*

# Copy the custom entrypoint
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Expose Samba ports
EXPOSE 137/udp 138/udp 139/tcp 445/tcp

ENTRYPOINT ["/entrypoint.sh"]
