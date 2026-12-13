This page describes the container's firewall behavior, kill switch, and network access control in detail.

## Traffic Control & Kill Switch

- **Default-deny (egress):** All outbound traffic is blocked unless it goes through the VPN interface, matches `NETWORK` (CIDRs you define), or is directed to NordVPN's API.
- **Bootstrap (pre-VPN):** DNS egress is **blocked**. The container contacts NordVPN's API via **pinned IP addresses** from `NORDVPNAPI_IP` to select a server (no DNS queries before the tunnel is up).
- **Kill switch:** If the VPN drops, traffic remains blocked **except** for destinations within your `NETWORK` CIDRs (e.g., local/LAN ranges you explicitly allowed) and to NordVPN's API.
- **Container routing:** Containers using `network_mode: "service:vpn"` share the VPN container's network namespace and inherit these policies.
- **Inbound (local/LAN only):** No connections from the host or LAN reach the stack **unless you publish ports on the VPN container**. **Public inbound via NordVPN is not supported** (no port forwarding).
- **Gateway forwarding:** [`FORWARD_FROM`](VPN-Gateway-Mode) subnets may route **out through the tunnel** only — the `FORWARD` rules are bound to `tun0`, so nothing is forwarded while the tunnel is down. `GATEWAY_DNS=forward` is the one deliberate exception: it reaches the resolver in `GATEWAY_DNS_SERVER` directly over the uplink.
- **IPv6:** `ip6tables` policies are `DROP` with no exceptions; IPv6 is never routed through the tunnel. On a host where `ip6tables` cannot work, IPv6 is cut off for the container instead (or the container stops). See [IPv6 Configuration](IPv6-Configuration).

## Network Access Control (Exceptions)

- **Local/LAN access (bidirectional, explicit):** Set `NETWORK=192.168.1.0/24` (`;`/`,`-separated CIDRs supported) to allow access to those subnets **regardless of VPN status**. See [Local Network Access](Local-Network-Access).
- **No domain names allowed:** Use IPs in `NETWORK` for any non-VPN access you require.

## Rule Precedence

1. **API access (always):** Allow HTTPS only to the **NordVPN API IPs from `NORDVPNAPI_IP`**. This pinhole is permanent, not bootstrap-only: it is what lets `vpn-reconnect` reach the API to select a new server when the tunnel is dead. Only the container's own API calls use it: the firewall rule matches the dedicated user they are made as, they are sent from the uplink's address, and a policy routing rule takes exactly that traffic out the uplink. Everything else addressed to those IPs — an application sharing the container's network, a `FORWARD_FROM` client — is routed through the tunnel like any other traffic, so a service that happens to share an address with the API is not reached outside the VPN.
2. **Exceptions:** If destination matches `NETWORK` (CIDR), allow (bypass/LAN), regardless of VPN state.
3. **VPN path:** If VPN is **up** and traffic is not an exception, allow only via the VPN interface. Forwarded traffic from `FORWARD_FROM` follows the same rule.
4. **Default-deny:** Otherwise, block.

The exact chain layout, and how the rules are built in stages, is in [Architecture and Internals](Architecture-and-Internals#firewall-build-phases); backend selection (nft vs legacy) is in [Firewall Backends](Firewall-Backends).

## Security Notes

### Kill Switch Limitations

The API pinhole is limited to the user the container's own API calls are made as (the iptables `owner` match), so no other process in the network namespace can use it, with or without a tunnel. On a kernel without the `owner` match the pinhole is by address and port only, and the log says so at startup: there, while **no tunnel interface exists** (before the first connect, or after the VPN process has exited), TCP/443 to the `NORDVPNAPI_IP` addresses is allowed out the uplink for any process in the container's network namespace.

Because `NETWORK` remains open when the VPN is down, this is **not a strict kill switch** if you include broad CIDRs. Keep `NETWORK` as narrow as possible (e.g., just your LAN / management subnets).

**Warning:** Setting `NETWORK=0.0.0.0/0` effectively disables the kill switch entirely — all traffic will bypass the VPN.

### Credential Exposure

Credentials passed via the `USER`, `PASS`, and `TOKEN` environment variables are:
- Visible via `docker inspect` on the container
- Visible in the process environment

To reduce exposure:
- Use a `.env` file with `env_file:` in Docker Compose (keeps credentials out of `docker-compose.yml`)
- Avoid passing credentials directly on the `docker run` command line (visible in process listings)
