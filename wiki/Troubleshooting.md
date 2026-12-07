## Connection Problems

### VPN won't connect

**Symptoms:** Container starts but OpenVPN never establishes a tunnel.

**Check:**
1. **Credentials:** Verify you're using **service credentials** (or a valid access token via `TOKEN`), not regular NordVPN login. See the [Getting Service Credentials](https://github.com/azinchen/nordvpn#getting-service-credentials) section in the README.
2. **Logs:** `docker logs vpn` — look for auth errors or connection timeouts.
3. **API access:** The container needs HTTPS access to NordVPN API IPs during bootstrap. If running behind a corporate proxy/firewall, ensure TCP/443 to the `NORDVPNAPI_IP` addresses is allowed.
4. **TUN device:** Ensure `--device /dev/net/tun` is set and the device exists on the host.

### Connection drops frequently

**Fix:** Use health monitoring and aggressive reconnection:
```yaml
environment:
  - CHECK_CONNECTION_CRON=*/5 * * * *
  - CHECK_CONNECTION_URL=https://1.1.1.1
  - OPENVPN_OPTS=--ping-exit 180
  - RECREATE_VPN_CRON=0 */6 * * *
```

See [Automatic Reconnection](Automatic-Reconnection#connection-health-monitoring) for details.

### VPN appears running but traffic is blocked

**Symptoms:** tun0 exists but no traffic flows. Container started without errors.

**Check:**
1. **Connection timeout:** The container waits up to 60 seconds for tun0 to appear. If OpenVPN is slow to connect, it may proceed before the tunnel is fully established. Check logs for `Initialization Sequence Completed`.
2. **Firewall rules:** `docker exec vpn iptables -L OUTPUT -n -v` — verify tun0 ACCEPT rule exists.
3. **Diagnostics:** `docker exec vpn /usr/local/bin/network-diagnostic`

## Networking Problems

### Containers behind VPN have no network

**Symptoms:** `docker exec app curl https://example.com` fails.

**Check:**
1. **VPN is up:** `docker exec vpn ip link show tun0` — if tun0 doesn't exist, the VPN isn't connected.
2. **DNS:** `docker exec app cat /etc/resolv.conf` — the nameservers should be the tunnel resolvers pushed by OpenVPN (NordVPN's `103.86.96.100` / `103.86.99.100`) or your [`DNS`](Custom-DNS) override, not Docker's `127.0.0.11`.
3. **Firewall:** `docker exec vpn iptables -L -n` — verify OUTPUT chain allows traffic via tun0.

### Can't access containers from LAN

**Symptoms:** Can't reach published ports from your host or other LAN machines.

**Fix:** Set `NETWORK` to include your LAN CIDR:
```bash
-e NETWORK=192.168.1.0/24
```

Docker subnets are **not** auto-allowed. If inter-container communication is needed, include Docker's subnet too.

### Only some NETWORK subnets are reachable

**Symptoms:** With multiple CIDRs in `NETWORK` (or `FORWARD_FROM`), only the first one works; `docker exec vpn ip route` is missing routes for the others.

**Cause:** Older releases did not trim whitespace in list values, so `NETWORK="10.10.0.0/16; 10.20.0.0/16"` (note the space after `;`) silently skipped every value after the first separator. Current images ignore whitespace around separators and log a warning when a route cannot be added.

**Fix:** Update to the latest image, or remove the spaces after `;`/`,`.

### DNS leaks

**Symptoms:** DNS queries go through your ISP instead of the VPN tunnel.

**Check:**
1. Run diagnostics: `docker exec vpn /usr/local/bin/network-diagnostic`
2. Look at the DNS section — nameservers should be the VPN-provided resolvers or your [`DNS`](Custom-DNS) override
3. If using IPv6, it may bypass the VPN. See [IPv6 Configuration](IPv6-Configuration)

### NETWORK setting defeats the kill switch

**Symptoms:** Traffic leaks when VPN is down.

**Cause:** `NETWORK` CIDRs are always allowed, regardless of VPN state. If you set `NETWORK=0.0.0.0/0`, **all traffic bypasses the VPN**.

**Fix:** Keep `NETWORK` as narrow as possible — only include your LAN subnet and any Docker networks that need direct access. See [Security Model](Security-Model#kill-switch-limitations).

### Gateway clients (`FORWARD_FROM`) have no connectivity

**Symptoms:** Containers routed through this one with `FORWARD_FROM` cannot reach the internet, while the VPN container itself can.

**Check:**
1. **IP forwarding:** `net.ipv4.ip_forward=1` must be set on the VPN container (`--sysctl` / `sysctls:`) **and** on the downstream container.
2. **Source addresses:** downstream traffic must arrive already SNATed into a `FORWARD_FROM` CIDR. `docker exec vpn iptables -L FORWARD -n -v` should show the packet counter rising on the `-s <cidr> -o tun0` rule.
3. **Client DNS:** with `GATEWAY_DNS` set, look for `[INIT-FIREWALL] Intercepting client DNS:` at startup. A `GATEWAY_DNS=... ignored: FORWARD_FROM is not set` warning means interception is off.
4. **Fatal settings:** an invalid `GATEWAY_DNS`, `TTL_SET` or `TTL_INC` value stops the container with a `CRITICAL ERROR` log line instead of running with the topology exposed.

See [VPN Gateway Mode](VPN-Gateway-Mode).

## Firewall & Permissions

### iptables errors on container start

**Symptoms:** Errors like `iptables: No chain/target/match by that name` or `Permission denied`.

**Check:**
1. **NET_ADMIN capability:** Ensure `--cap-add=NET_ADMIN` is set.
2. **Kernel compatibility:** The container auto-detects nft vs legacy. Check logs for `[ENTRYPOINT] Using iptables backend:` to see which was selected.
3. **Host iptables modules:** Some minimal hosts (e.g., certain NAS devices) may lack required kernel modules — see [NAS](NAS).

## Technologies

### `TECHNOLOGY=... is no longer supported` (XOR)

NordVPN retired its OpenVPN XOR (obfuscated) servers and XOR support was removed from this image, so the container stops at startup when an XOR technology is configured. Set `TECHNOLOGY` to `openvpn_udp` or `openvpn_tcp` and remove `GROUP=legacy_obfuscated_servers` and `XOR_KEY`. See [Technologies](Technologies#xor-obfuscation-removed).

### No servers found with Dedicated IP technology

**Check:**
- Verify `GROUP=legacy_dedicated_ip` is set
- Check that NordVPN has dedicated servers in your selected `COUNTRY` — try without `COUNTRY` first

### `Connection reset` in a loop with `openvpn_tcp`

NordVPN stopped serving OpenVPN on TCP 443 on most servers. Images that still default to that port loop on `Connection reset, restarting`. Update to a release that uses ports 1231–1234, or set `PORT=1231`. A `PORT=443` left in your configuration causes the same loop — remove it. See [Technologies](Technologies#ports).

### Connection fails with PORT set

Some servers don't accept all declared ports. If `PORT` is set and the connection fails, try a different port or remove `PORT` to use the default ports (1231–1234).

## Scheduling

### Cron jobs not running

**Symptoms:** `RECREATE_VPN_CRON` or `CHECK_CONNECTION_CRON` is set but the scheduled task never fires.

**Check:**
1. **Syntax:** Ensure valid cron format (5 fields: minute hour day month weekday). An invalid expression is reported in the log at start (`is not a cron expression`) and its schedule is not active.
2. **Logs:** Look for `[INIT-SETUPCRON]` lines at startup — they show the parsed schedule in human-readable format.
3. **Crontab:** Verify the job was written: `docker exec vpn cat /var/spool/cron/crontabs/root`

## Diagnostics

### Built-in Network Diagnostics

Enable automatic diagnostics on every VPN connection:

```bash
-e NETWORK_DIAGNOSTIC_ENABLED=true
```

Or run manually:

```bash
docker exec vpn /usr/local/bin/network-diagnostic          # full diagnostics
docker exec vpn /usr/local/bin/network-diagnostic --basic   # IP + location only
```

The diagnostic tool checks: public IP and geolocation, OpenVPN connection status, network interfaces, firewall rules, DNS nameservers, IP routing table, and kernel version.

### Reading Container Logs

```bash
docker logs vpn              # full logs
docker logs -f vpn           # follow in real-time
docker logs --tail 50 vpn    # last 50 lines
```

Key log messages:

| Log message | Meaning |
|------------|---------|
| `[ENTRYPOINT] Using iptables backend: ...` | Firewall backend selected |
| `[VPN-CONFIG] Selected server: ...` | Selected VPN server |
| `Initialization Sequence Completed` | OpenVPN connected successfully |
| `[VPN-HEALTHCHECK] All connection attempts failed, triggering VPN reconnection` | Health check triggered reconnection |
| `[VPN-RECONNECT] Starting VPN reconnection` | Service restarting |
| `[INIT-CREATEAUTH] CRITICAL ERROR: Could not fetch service credentials with TOKEN` | `TOKEN` is invalid or expired — generate a new one |
| `[INIT-FIREWALL] CRITICAL ERROR: ...` | Invalid `GATEWAY_DNS`, `TTL_SET` or `TTL_INC` value; the container sleeps instead of starting |
| `[INIT-FIREWALL] [WARNING] TTL_SET=... is not available: the host kernel cannot rewrite the TTL` | The host kernel has no TTL target (e.g. Synology 4.4); `TTL_SET` / `TTL_INC` is skipped, the container connects without it |
| `[SERVICE-NORDVPN] Using pre-selected config staged by reconnect` | Normal during a rotation — the new server was chosen while the old tunnel was still up |

### Inspecting the Container

```bash
docker exec vpn ip link show tun0            # check if VPN tunnel exists
docker exec vpn ip route                     # view routing table
docker exec vpn iptables -L -n -v            # check iptables rules
docker exec vpn cat /run/xt/nordvpn.ovpn     # view OpenVPN config
docker exec vpn cat /run/xt/openvpn-extra.conf  # options generated from OPENVPN_OPTS / DNS
docker exec vpn cat /run/xt/status.json      # selected server as JSON
docker exec vpn env | sort                   # check environment
```

The meaning of every file under `/run/xt/` is listed in [Architecture and Internals](Architecture-and-Internals#state-files).
