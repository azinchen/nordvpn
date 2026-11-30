This container uses OpenVPN exclusively. The `TECHNOLOGY` environment variable selects the protocol variant. Non-OpenVPN technologies (WireGuard, IKEv2, SOCKS, HTTP Proxy) are **not supported**.

## Supported Technologies

| Value | Protocol | Default Ports | Requires `GROUP`? |
|-------|----------|---------------|-------------------|
| `openvpn_udp` | UDP | 1231–1234 | No |
| `openvpn_tcp` | TCP | 1231–1234 | No |
| `openvpn_dedicated_udp` | UDP | 1231–1234 | Yes |
| `openvpn_dedicated_tcp` | TCP | 1231–1234 | Yes |

The default is `openvpn_udp`.

You can also use the human-readable names from the NordVPN API (e.g., `OpenVPN UDP`, `OpenVPN TCP`). The full list is in [Technologies List](Technologies-List).

## Standard OpenVPN (`openvpn_udp` / `openvpn_tcp`)

The default mode. Connects to NordVPN's standard server fleet on ports 1231–1234, the ports in NordVPN's official OpenVPN configuration files.

```yaml
environment:
  - TECHNOLOGY=openvpn_udp   # or openvpn_tcp
```

UDP is faster (less overhead); TCP is more reliable on restrictive networks that block UDP.

## Ports

By default the generated config lists the server on ports **1231, 1232, 1233 and 1234** — for UDP and TCP alike — and OpenVPN picks one at random, falling through to the others if it cannot connect. These are the ports NordVPN publishes in its official `.ovpn` files, and the firewall opens a pinhole for each of them.

> **Changed defaults:** earlier releases used UDP 1194 and TCP 443. NordVPN no longer lists those ports, and TCP 443 is now reset on most servers (it is used by NordWhisper there). If your network only lets specific outbound ports through, allow 1231–1234.

### Custom port selection

To force a single port, set the `PORT` environment variable:

```yaml
environment:
  - TECHNOLOGY=openvpn_tcp
  - PORT=1231
```

The port must be one the server actually listens on, otherwise the connection will fail.

## Dedicated IP (`openvpn_dedicated_udp` / `openvpn_dedicated_tcp`)

For NordVPN accounts with the [Dedicated IP add-on](https://nordvpn.com/features/dedicated-ip/). Requires the [`legacy_dedicated_ip`](Server-Groups#dedicated-ip-legacy_dedicated_ip) group:

```yaml
environment:
  - TECHNOLOGY=openvpn_dedicated_tcp
  - GROUP=legacy_dedicated_ip
```

> **Note:** The API returns Dedicated IP servers regardless of your subscription status, but you need an active Dedicated IP add-on for your NordVPN account to successfully authenticate and use these servers.

## XOR obfuscation (removed)

Earlier releases built OpenVPN with the Tunnelblick XOR patches and supported NordVPN's obfuscated servers through `openvpn_xor_udp` / `openvpn_xor_tcp`. NordVPN has retired its OpenVPN XOR servers — obfuscation now runs on its proprietary NordWhisper protocol, which is not OpenVPN-based and cannot be used with this image — so XOR support was removed:

- `TECHNOLOGY=openvpn_xor_udp` / `openvpn_xor_tcp` (or their API names and IDs) stops the container at startup with a `CRITICAL ERROR` in the log. Switch to `openvpn_udp` or `openvpn_tcp`.
- `GROUP=legacy_obfuscated_servers` no longer has any servers — remove it.
- `XOR_KEY` is ignored — remove it.

## Unsupported Technologies

The NordVPN API lists several other OpenVPN technology identifiers that have **no servers assigned** and will not work:

| Identifier | Status |
|------------|--------|
| `openvpn_xor_udp` | No servers — rejected at startup (see above) |
| `openvpn_xor_tcp` | No servers — rejected at startup (see above) |
| `openvpn_udp_v6` | No servers |
| `openvpn_tcp_v6` | No servers |
| `openvpn_udp_tls_crypt` | No servers |
| `openvpn_tcp_tls_crypt` | No servers |

Non-OpenVPN technologies (`ikev2`, `wireguard_udp`, `socks`, `proxy`, `nordwhisper`, etc.) are not compatible with this container.
