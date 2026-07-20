# Quobyte Samba AD Container

This container mounts a Quobyte volume and shares it via Samba after joining an Active Directory domain.

## Requirements

### Host Requirements
- **FUSE:** The host must have `/dev/fuse` available and the FUSE kernel module loaded.
- **Security:** SELinux should be set to `Permissive` or `Disabled`, or appropriate policies must be applied to allow FUSE mounts and Samba execution.
- **Firewall:** Open ports 445/tcp, 139/tcp, and 137,138/udp if `firewalld` or `iptables` is active on the host.
- **DNS:** The container mounts must be able to resolve the Active Directory domain. Ensure the AD DNS server is reachable from the host.
- **Runtime:** A container engine (Docker or Podman) with support for `privileged` mode.

### Application Requirements
- Access to an Active Directory domain.
- A Quobyte registry and volume.

## Usage

1. Edit docker-compose.yml:
   Set your AD credentials and Quobyte registry/volume details.

2. Build and Start:
   podman-compose up -d --build
   (Note: Use docker-compose if you are using Docker instead of Podman.)

3. Verify:
   Check the logs to see if the AD join was successful and the volume was mounted:
   podman-compose logs -f

## Configuration Environment Variables
- AD_REALM: The full AD realm (e.g., CORP.EXAMPLE.COM).
- AD_ADMIN_USER: AD user with permission to join the domain.
- AD_ADMIN_PASSWORD: Password for the AD admin user.
- QUOBYTE_REGISTRY: The Quobyte registry address.
- QUOBYTE_VOLUME: The name of the Quobyte volume to share.
- SAMBA_SHARE_NAME: The name of the share (default: quobyte).

## Security Note
Joining AD requires credentials. This container joins the domain on the first run. For production, consider using a pre-created machine account and a keytab file.
