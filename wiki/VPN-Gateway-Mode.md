By default the container only routes **its own** traffic (and that of containers sharing its network namespace) through the VPN. **Gateway mode** lets the container act as a router for *other* containers that keep their own network namespace — for example a VPN server (ocserv, WireGuard, SoftEther…) whose clients should exit through NordVPN.

This is the opposite of [`NETWORK`](Local-Network-Access): `NETWORK` lets traffic **bypass** the tunnel to reach your LAN, while `FORWARD_FROM` lets downstream traffic **route out through** the tunnel.

## What `FORWARD_FROM` Does

When `FORWARD_FROM` is set, the `init-firewall` script, for each CIDR:

1. Adds `FORWARD -s <cidr> -o tun0 -j ACCEPT` — lets that subnet's traffic leave through the tunnel.
2. Adds the matching `tun0 → <cidr>` `ESTABLISHED,RELATED` return rule.

The existing `POSTROUTING -o tun0 -j MASQUERADE` rule then NATs the forwarded packets onto the tunnel, so no extra NAT is needed.

Only the **`FORWARD`** chain is opened — `INPUT`/`OUTPUT` stay locked by the kill switch, and the rules reference `tun0`. If the tunnel drops, they cannot match, so **downstream traffic is dropped rather than leaked**.

## Requirements

- **Enable IPv4 forwarding** on the container: `--sysctl net.ipv4.ip_forward=1`.
- **Downstream traffic must arrive already SNATed** into one of the `FORWARD_FROM` CIDRs (i.e. masqueraded to the downstream container's address on the shared docker network). That way the gateway needs **no return route** to the downstream client subnet — replies come back to an address it already knows.

## Multiple Subnets

`FORWARD_FROM` takes CIDRs separated by `;` or `,` (whitespace around separators is ignored), just like `NETWORK`:

```bash
-e FORWARD_FROM="172.28.0.0/24;10.30.0.0/24;192.168.50.0/24"
```

## Docker Compose Example: ocserv (OpenConnect) server

This routes an [ocserv](https://github.com/azinchen/ocserv-server) OpenConnect/AnyConnect server's clients out through NordVPN. The `azinchen/ocserv-server` image takes a **`VPN_GATEWAY`** variable, so it SNATs its own VPN clients into the shared docker network and policy-routes them to the gateway for you — no manual `ip route`/`ip rule` needed on the downstream container.

```yaml
networks:
  vpnnet:
    ipam:
      config:
        - subnet: 172.28.0.0/24

services:
  vpn:
    image: azinchen/nordvpn:latest
    container_name: ocserv-nordvpn
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun
    sysctls:
      - net.ipv4.ip_forward=1                # required: forward downstream traffic
    environment:
      - USER=service_username
      - PASS=service_password
      - COUNTRY=Netherlands
      - FORWARD_FROM=172.28.0.0/24           # the docker net ocserv SNATs into
    networks:
      vpnnet:
        ipv4_address: 172.28.0.2             # static, so ocserv can route to it
    restart: unless-stopped

  ocserv:
    image: azinchen/ocserv-server:latest
    container_name: ocserv-server
    depends_on:
      - vpn
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun                         # ocserv is a userspace VPN server, so it DOES need TUN
    sysctls:
      - net.ipv4.ip_forward=1                # required on the downstream too
    ports:
      - "8443:443/tcp"                       # published normally on ocserv itself
    environment:
      - VPN_SUBNET=10.20.0.0/24              # address pool handed to OpenConnect clients
      - VPN_GATEWAY=172.28.0.2               # route those clients out via the nordvpn gateway
      - IPV6_FORWARD=0                       # upstream is IPv4-only: disable IPv6 to avoid leaks
      - IPV6_NAT=0
    networks:
      vpnnet:
        ipv4_address: 172.28.0.3
    restart: unless-stopped
```

Flow: an OpenConnect client gets an address from `10.20.0.0/24` → `ocserv` masquerades it to its own `172.28.0.3` (inside the `FORWARD_FROM` net) and policy-routes it to `172.28.0.2` → `nordvpn` forwards it out the tunnel and masquerades it onto `tun0`. Replies return the same way. The client's public IP is then the NordVPN exit, and if the tunnel drops the kill switch blocks the forwarded traffic too.

> **Both containers need `net.ipv4.ip_forward=1`** (set above via `sysctls`).

## Downstream containers without a built-in gateway option

`azinchen/ocserv-server` handles routing via `VPN_GATEWAY`. For a generic downstream container that has no such option, route **only the client subnet** out through the gateway with a policy rule, keeping the container's default route on the docker bridge.

Do **not** simply point the downstream's **default route** at the gateway — it breaks the downstream's own published ports: an inbound connection is `DNAT`ed in, but its reply would follow the default route into the tunnel and exit with the wrong source IP, so the client drops it.

```sh
# on the downstream container; 172.28.0.2 = this nordvpn gateway
ip route replace default via 172.28.0.2 table 100
ip rule add from 10.20.0.0/24 lookup 100 priority 1000
```

The routing decision happens before the downstream container's own SNAT, so the `from 10.20.0.0/24` match works; client traffic goes to the gateway, while the listener's replies and the container's own traffic stay on the bridge.

## Client DNS (`GATEWAY_DNS`)

By default the gateway does nothing about downstream DNS — clients must bring their own resolver and their queries route out the tunnel like any other traffic. `GATEWAY_DNS` (ported from the sibling [openconnect-client](https://github.com/azinchen/openconnect-client) image) intercepts port-53 traffic from the `FORWARD_FROM` CIDRs instead:

- **`redirect`** — client DNS is DNAT-ed to the first tunnel resolver (server-pushed, or [`DNS`](Custom-DNS) when set) and travels through the tunnel. The DNAT target is refreshed on every (re)connect by the OpenVPN up script. Clients with hardcoded resolvers are captured too; queries aimed at an address local to the gateway's own netns pass untouched, so a co-located resolver stays reachable.
- **`local`** — **all** client port-53 traffic is DNAT-ed to the gateway itself, for a co-located resolver (AdGuard Home, Pi-hole, unbound) running in `network_mode: service:vpn`. The resolver's upstream traffic follows the tunnel and kill switch automatically.
- **`forward`** — **all** client port-53 traffic is DNAT-ed to `GATEWAY_DNS_SERVER`, reached **directly over the uplink, not through the tunnel** — e.g. an AdGuard Home on your LAN. The gateway pins a host route and masquerades the hairpinned queries so this keeps working while the tunnel owns the default route. `GATEWAY_DNS_SERVER` may list several IPv4 resolvers (`;`/`,`-separated); at startup each is probed with a DNS query and the first one that answers is used, so a listed backup resolver takes over automatically when the primary is down at boot.
- **`off`** (default) — no interception.

All modes are plain iptables NAT — no DNS daemon runs in the image. Interception only applies to `FORWARD_FROM` sources; if `FORWARD_FROM` is unset, `GATEWAY_DNS` is ignored with a warning. With the tunnel down, redirected queries are dropped by the kill switch (nothing leaks), except in `forward` mode, where the external resolver is deliberately reached outside the tunnel.

## TTL Tuning (`TTL_SET` / `TTL_INC`)

Every node in a multi-hop VPN cascade is an IP router: it decrements the TTL and shows up as a distinct `traceroute` hop. A client trace through an ocserv gate and this gateway therefore lists every internal hop and private subnet — the cascade depth is a fingerprint. Two optional variables, shared with the sibling [ocserv-server](https://github.com/azinchen/ocserv-server), [openconnect-client](https://github.com/azinchen/openconnect-client) and [nordvpn-wg](https://github.com/azinchen/nordvpn-wg) images, control it:

| Variable | Value | What it does |
|---|---|---|
| `TTL_SET` | `1`–`255` | Forces the TTL of everything leaving through `tun0` to this value. |
| `TTL_INC` | `1`–`255` | Adds this value to the TTL of traffic arriving on `eth0`. `1` per hidden node is all that is ever needed. |

Both are unset by default, and an unset variable adds no rule at all. In this image the rules always bind to `eth0` (ingress, `TTL_INC`) and `tun0` (egress, `TTL_SET`).

```yaml
# terminal nordvpn egress - normalize the value the VPN exit sees
environment:
  - TTL_SET=64

# gateway behind an ocserv gate - make this hop invisible in client traces
environment:
  - FORWARD_FROM=172.28.0.0/24
  - TTL_INC=1
```

How they behave:

- **`TTL_SET`** is applied in `mangle POSTROUTING`, **after** the kernel's forward decrement and its "TTL expired" check. The VPN exit and the destination see a TTL counted from this value regardless of how many hops the packet crossed before. Every traceroute probe that survives this container leaves with a fresh TTL and reaches the destination, so all hops **behind** it (the NordVPN server, the internet path) collapse out of the trace; the container itself stays visible.
- **`TTL_INC`** is applied in `mangle PREROUTING`, **before** that check. A probe that should have expired here is forwarded instead, and the next hop answers in this container's place.
- Both may be set together: `TTL_INC` decides whether this container is visible, `TTL_SET` decides the value the next hop sees.

Notes:

- `TTL_SET` matches **everything** leaving through `tun0`: forwarded `FORWARD_FROM` clients, containers sharing the network namespace (`network_mode: service:vpn`) and the container's own traffic. A `traceroute` run from any of them shows nothing between the gateway and the destination — expected, but remember it when debugging; unset the variable to trace the real path.
- `TTL_INC` only matters for forwarded traffic. Without `FORWARD_FROM` nothing is forwarded, so it is ignored with a warning.
- Only the **inner** packet is rewritten. The encrypted OpenVPN packet on `eth0` carries the container's own TTL, so this changes what the VPN exit and the destination see, not what your ISP sees.
- IPv4 only: IPv6 is dropped and never forwarded by this image, so there is no hop-limit rule.
- Must be an integer `1`–`255`. An invalid value **stops the container** with a `CRITICAL ERROR` log line rather than silently running with the topology exposed.
- Needs the kernel's TTL target (`xt_HL`, kernel option `NETFILTER_XT_TARGET_HL`), loaded on demand from the **host** kernel; a container cannot add it. Some vendor kernels are built without it — Synology's 4.4 kernel is one. There the option is skipped: the log says `[WARNING] TTL_SET=64 is not available: the host kernel cannot rewrite the TTL ...`, and the container connects and works without the rewrite, so the hops stay visible in a client trace. The kill switch does not depend on these rules.
- The rules are installed once at boot and match interfaces by name, so they survive reconnects and server switches untouched.

Inspect them live:

```bash
docker exec vpn iptables -t mangle -S
```

## Security Notes

- **Keep `FORWARD_FROM` as narrow as possible** — every listed CIDR may route out through the tunnel.
- Forwarding is gated on `tun0`, so the kill switch still applies: no tunnel, no forwarding.
- This does **not** open any inbound ports on the gateway; publish the downstream service's ports on the downstream container.
