This image **applies an IPv6 firewall** when `ip6tables` works in the container: `INPUT`/`FORWARD`/`OUTPUT` default to `DROP`, with no exceptions. IPv6 is never routed through the tunnel.

## Hosts without a usable `ip6tables`

On some hosts the container gets IPv6 but `ip6tables` cannot work in it: the kernel's `ip6_tables` module is not loaded and a container cannot load it (seen on NAS units with 4.4 kernels). The IPv4 kill switch does not cover IPv6, so the container cuts IPv6 off in another way at start. The first method that works is used:

| Method | Log line | Needs |
|--------|----------|-------|
| `disable_ipv6` sysctl | `IPv6 switched off for the container (sysctl)` | a writable `/proc/sys` (privileged containers) |
| Routing policy rule that prohibits every IPv6 lookup except the local table | `IPv6 blocked for the container with a routing rule` | `NET_ADMIN` (always present) |
| Removing the IPv6 addresses and routes | `IPv6 addresses and routes removed from the container` | `NET_ADMIN` |

Loopback (`::1`) keeps working. If none of them works while IPv6 is enabled, the container logs a `CRITICAL ERROR` and stops before anything connects. The options below remove IPv6 before the container starts and are still the cleanest setup.


If your Docker runtime assigns IPv6 addresses and you want to avoid IPv6 leaks, choose **one** of the following options.

## Option A — Disable IPv6 for the Docker daemon/network (recommended)

- **Daemon-wide:** set `"ipv6": false` in Docker's `daemon.json` and restart Docker.
- **Per-network:** create the network with `--ipv6=false`.

## Option B — Disable IPv6 per container via runtime sysctls

Pass sysctls at **run** time (works even when `/proc/sys` is read-only inside the container):

```bash
docker run -d --cap-add=NET_ADMIN --device /dev/net/tun --name vpn \
           --sysctl net.ipv6.conf.all.disable_ipv6=1 \
           --sysctl net.ipv6.conf.default.disable_ipv6=1 \
           --sysctl net.ipv6.conf.eth0.disable_ipv6=1 \
           azinchen/nordvpn
```

**docker-compose:**

```yaml
services:
  vpn:
    image: azinchen/nordvpn
    sysctls:
      net.ipv6.conf.all.disable_ipv6: "1"
      net.ipv6.conf.default.disable_ipv6: "1"
      net.ipv6.conf.eth0.disable_ipv6: "1"
```

## Option C — Disable IPv6 on the host

Use host sysctls or OS network settings to turn off IPv6 globally.

## How to Verify IPv6 Is Off

Inside the container:

```bash
cat /proc/net/if_inet6            # no output means no IPv6 addresses
ip -6 addr show dev eth0          # should show "Device not found" or no inet6 lines
ip6tables -S 2>/dev/null || true  # may be empty/unavailable
```

> **Note:** Containers that share this container's network (`--net=container:vpn`) are covered by the same firewall or, on hosts without `ip6tables`, by the same block.
