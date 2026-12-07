# NAS (Synology, QNAP and others)

The image runs on NAS units, including those with old vendor kernels such as Synology DSM on 4.4. Such kernels are built without parts that a Linux distribution has: nftables, a usable `ip6tables` and several netfilter modules. The image detects that at start and adapts; there is nothing NAS-specific to configure.

## What you need

| Requirement | Why |
|-------------|-----|
| `--cap-add=NET_ADMIN` and `--device /dev/net/tun` | as on any host: OpenVPN's `tun0` is a TUN device |
| the `tun` module loaded on the host | a container cannot load kernel modules. If `/dev/net/tun` is missing on the NAS, load it once per boot as root (Synology: Control Panel → Task Scheduler → Triggered Task → Boot-up): `modprobe tun` (or `insmod /lib/modules/tun.ko`) |

## Docker Compose

For Synology **Container Manager** (Project → Create, paste the file) or `docker compose` over SSH:

```yaml
services:
  vpn:
    image: azinchen/nordvpn:latest
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun
    environment:
      - TOKEN=your_nordvpn_token_here
      - NETWORK=192.168.1.0/24          # your LAN, to reach the apps' web UIs
    ports:
      - "8080:8080"                     # the app's port, published on the vpn container
    restart: unless-stopped

  app:
    image: lscr.io/linuxserver/qbittorrent:latest
    network_mode: "service:vpn"
    depends_on:
      - vpn
    restart: unless-stopped
```

## What the image handles by itself

| On a NAS kernel without… | The image… | Log line |
|---|---|---|
| nftables | uses the legacy iptables backend | `Using iptables backend: iptables-legacy` |
| a usable `ip6tables` | cuts IPv6 off for the container instead of firewalling it ([details](IPv6-Configuration)) | `No usable ip6tables on this host` |
| the TTL target | skips `TTL_SET` / `TTL_INC` with a warning, the rest works ([details](VPN-Gateway-Mode#ttl-tuning-ttl_set--ttl_inc)) | `TTL_SET=... is not available: the host kernel cannot rewrite the TTL` |

`docker exec vpn network-diagnostic` shows the active backend.

## Tested

Every change to the image is tested on a Docker host with a NAS-like 4.4 kernel: legacy iptables only, and without the netfilter modules a NAS vendor kernel lacks. The tests cover the connection, the kill switch, local network access, gateway mode, reconnects and IPv6.

## Troubleshooting

See [Troubleshooting](Troubleshooting#firewall--permissions).
