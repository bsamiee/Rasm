# [TAILSCALE]

Tailnet direct-path tuning, Linux forwarding offloads, routing architecture, transfers, service exposure, and fleet governance.

## [01]-[DIRECT_PATHS]

Connections start over DERP (TCP 443) while `magicsock` races discovered endpoints (IPv4, IPv6, LAN, WAN) via DISCO and STUN, then locks onto lowest-RTT direct UDP or a Tailscale Peer Relay. Idle peers hold `Active: false` with empty `CurAddr`, active sessions or live pings alone prove relay usage.

```bash
uv run --locked --script scripts/network.py tailscale --probe [--peers <peer>...]
tailscale ping --c 5 <peer>
tailscale netcheck --format json-line 2>/dev/null \
  | jq '{UDP, IPv4, IPv6, IPv6CanSend, MappingVariesByDestIP, UPnP, PMP, PCP, PreferredDERP, RegionLatency}'
```

Path classification from `tailscale status --json` and `tailscale ping`:
- `Active` false -> idle peer, path unknown until traffic flows or `tailscale ping` probes
- `Active` true with non-empty `CurAddr` -> direct UDP peer-to-peer tunnel
- `Active` true with empty `CurAddr` and non-empty `PeerRelay` -> relayed over Tailscale Peer Relay (UDP)
- `Active` true with empty `CurAddr` and empty `PeerRelay` -> relayed over DERP (`Relay` region, TCP 443)
- `tailscale ping --until-direct=false --c 10 <peer>` -> steady direct RTT after initial DISCO hole-punch pings
- `tailscale ping --tsmp <peer>` vs `--icmp <peer>` -> separates WireGuard tunnel drops from host firewall blocks
- `tailscale debug peer-endpoint-changes <peer>` and `tailscale debug dial-types <host> <port>` -> trace endpoint flapping and dial paths

NAT traversal fixes in priority order when `MappingVariesByDestIP` is true (hard symmetric NAT) or active peers stay on DERP:
1. Native IPv6 -> bypasses IPv4 CGNAT and 5G FWA symmetric NAT when both peers report `IPv6` true and firewalls admit peer UDP
2. Static port forward -> bind UDP `41641` (`PORT="41641"` in `/etc/default/tailscaled` on systemd Linux, `TS_PORT` in containers) on one cone peer
3. Scoped NAT-PMP or PCP -> Trusted VLAN alone when IPv6 and static forwards fail, never UPnP IGD on IoT or Guest (`tailscale debug portmap`)
4. Tailscale Peer Relay -> self-hosted UDP relay for double-NAT pairs where neither side exposes a reachable UDP port

One endpoint-independent (cone) or static-forwarded peer lets a hard-NAT peer establish direct UDP without changing both networks.

Peer Relays replace rate-limited TCP DERP for double-NAT pairs by scaling UDP forwarding across CPU cores via `SO_REUSEPORT` inside owned hosts with a localized failure domain:

```bash
tailscale set --relay-server-port=<port>
tailscale set --relay-server-port=<port> --relay-server-static-endpoints='<public-ip>:<port>'
tailscale debug peer-relay-servers
tailscale debug peer-relay-sessions
```

- Open inbound UDP on `<port>` at relay firewall, then grant sources `tailscale.com/cap/relay` in policy `grants`
- Peer Relay failure falls back to another Peer Relay or DERP for affected sessions alone
- Custom DERP (`derper`) fits networks blocking all outbound UDP, as an unreachable DERP entry splits tailnet reachability

## [02]-[THROUGHPUT]

Linux subnet routers, exit nodes, and high-rate peers gain forwarding throughput from UDP GRO/GSO offloads, `magicsock` socket headroom, and forward-chain MSS clamping. Use `references/tuning.md` for general BDP buffer sizing, BBR with `fq` pacing, and gateway SQM.

Linux kernel `6.2+` with Tailscale `1.54+` enables UDP GRO and GSO forwarding across each active IPv4 and IPv6 default-route interface:

```bash
NETDEVS=$( (ip -4 -o route get 8.8.8.8; ip -6 -o route get 2001:4860:4860::8888) 2>/dev/null \
  | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u)
for NETDEV in $NETDEVS; do
  sudo ethtool -K "$NETDEV" rx-udp-gro-forwarding on rx-gro-list off
done
```

Persistence order across Linux network managers, read back through `ethtool -k <nic>`:
- `NetworkManager` enabled (over `networkd-dispatcher`) -> set `ethtool.feature-rx-udp-gro-forwarding on` and `rx-gro-list off` via `nmcli`
- `networkd-dispatcher` enabled -> executable `/etc/networkd-dispatcher/routable.d/50-tailscale` applying `ethtool -K`
- Neither enabled -> `systemd` `Type=oneshot` unit ordered `After=network-online.target`

Kernel parameters and MSS clamping on Linux forwarding hosts:
- `magicsock` requests `7340032` bytes (7 MiB) UDP buffers -> raise `net.core.rmem_max` and `net.core.wmem_max` to at least `7340032`
- Forwarding prerequisites -> enable `net.ipv4.ip_forward=1`, `net.ipv6.conf.all.forwarding=1`, and scale `net.netfilter.nf_conntrack_max`
- `tailscale0` runs MTU `1280` -> clamp TCP MSS on forwarded SYN packets to prevent silent PMTUD black holes against 1500-byte senders
- `wireguard-go` scales with single-core CPU clock speed, favor fast cores on exit nodes and Peer Relays

Forward-chain MSS rules specific to `tailscale0` (use `references/tuning.md` for general router `nftables` MSS clamping):

```nft
oifname "tailscale0" tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu
iifname "tailscale0" tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu
```

Hosts running `iptables` clamp both directions with `iptables -t mangle -A FORWARD -o tailscale0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu` and matching `-i tailscale0`.

Linux `fwmark` and `nftables` coexistence on routers and exit nodes:
- `fwmark` byte 3 (`0xff0000`) -> reserved by Tailscale (`0x40000` subnet route, `0x80000` `tailscaled` bypass), keep custom PBR marks in `0x0000ff`
- `nftables` `accept` ends its own table alone -> default-drop host chains must admit `tailscale0` or `meta mark & 0xff0000 == 0x40000`
- Custom router firewalls -> run `--netfilter-mode=nodivert`, and set `TS_DEBUG_FIREWALL_MODE=nftables` when autodetect selects `iptables`

Throughput and drop verification over tailnet interfaces:
- `iperf3 -c <tailnet-ip> -J -P 4` and `-R` -> separates WireGuard, relay, and offload limits from disk or SSH overhead
- `tailscale metrics print` -> reads `tailscaled_inbound_dropped_packets_total`, `tailscaled_outbound_dropped_packets_total`, and routes
- `tailscale debug capture --o - | tshark --log-level warning -r -` -> streams decrypted tailnet packets directly into `tshark`

## [03]-[ROUTING_AND_DNS]

Subnet routers, 4via6 translators, exit nodes, App Connectors, and Split DNS control how non-tailnet subnets, domains, and internet egress traverse the tailnet.

| [INDEX] | [MECHANISM]            | [SCOPE]                        | [USE]                                             |
| :-----: | :--------------------- | :----------------------------- | :------------------------------------------------ |
|  [01]   | HA subnet routers      | Unique RFC 1918 CIDRs          | Redundant site access with automatic failover     |
|  [02]   | `--snat-subnet-routes` | `false` on Linux subnet router | Preserve real tailnet source IPs on LAN targets   |
|  [03]   | 4via6 subnet routing   | Overlapping RFC 1918 CIDRs     | Unique `fd7a:115c:a1e0:b1a:0:` prefix per site    |
|  [04]   | App Connector          | Selected FQDNs and wildcards   | Route selected domains without full-tunnel tax    |
|  [05]   | Exit node              | All non-LAN internet egress    | Full-tunnel egress on untrusted links or fixed IP |

Subnet routing rules:
- HA failover -> advertise identical `--advertise-routes` from at least 2 Linux routers and auto-approve via `autoApprovers.routes`
- `--snat-subnet-routes=false` -> requires LAN gateway static return routes for `100.64.0.0/10` and `fd7a:115c:a1e0::/48` to router
- Multi-homed routers without SNAT -> set `net.ipv4.conf.all.rp_filter=2` (loose RPF) to stop asymmetric drops
- `--snat-subnet-routes=false` conflicts with 4via6 and breaks symmetric HA replies unless gateways fail over return routes
- 4via6 prefix derivation -> run `tailscale debug via <site-id> <v4-cidr>` (site ID `0` to `65535`), then advertise and auto-approve

Exit node and App Connector controls:
- `tailscale exit-node list` and `tailscale exit-node suggest` -> rank exit nodes before `tailscale set --exit-node=<node|auto:any>`
- `--exit-node-allow-lan-access` -> keeps LAN targets directly reachable without exit-node hairpins
- App Connectors run on tagged Linux nodes (`tailscale up --advertise-connector --advertise-tags=tag:<name>`) via `nodeAttrs` and `grants` `via`
- `tailscale appc-routes --all`, `--map`, and `-n` -> inspect learned domain IP prefixes and total advertised routes on connector nodes

MagicDNS and Split DNS (`100.100.100.100` and `fd7a:115c:a1e0::53`):
- Tailnet names (`*.ts.net`) resolve locally in memory inside `tailscaled` with zero network round trips
- Restricted Split DNS routes internal domains (`home.arpa`) to private resolvers without tunneling public DNS lookups
- Leave `Override local DNS` off unless all public queries must exit through fixed global resolvers, as overriding breaks captive portals
- Prevent Linux DNS loops by running `systemd-resolved` in stub mode and keeping `100.100.100.100` out of local resolver upstreams
- Inspect live DNS routing and `ExitNodeFilteredSet` via `tailscale dns status --all --json` and `tailscale dns query --json <name> [type]`

## [04]-[TRANSFERS_AND_EXPOSURE]

Transfer selection depends on file size, incrementality, and interactive mounting needs:

| [INDEX] | [METHOD]           | [TRANSPORT]              | [FIT]                                         |
| :-----: | :----------------- | :----------------------- | :-------------------------------------------- |
|  [01]   | `tailscale file`   | Taildrop peer API        | Ad-hoc single-file or stdin pushes            |
|  [02]   | `rsync` over `ssh` | Direct kernel-TUN TCP    | Fastest verified bulk and incremental sync    |
|  [03]   | Taildrive          | WebDAV `100.100.100.100` | Finder and desktop remote volumes over WAN    |
|  [04]   | `rclone`           | Parallel SFTP or WebDAV  | Multi-stream directory sync and remote stores |

Transfer tuning and operational traps:
- Taildrop -> `tailscale file cp <files...> <target>:` (`--targets`, `--name` stdin), received via `tailscale file get <dir>` (`--conflict=rename`)
- Bulk sync -> `rsync -aHXS --info=progress2 -e "ssh -c aes128-gcm@openssh.com -o Compression=no -o IPQoS=throughput" <src> <peer>:<dst>`
- Plain `ssh` over kernel TUN avoids `tailscale ssh` userspace `ProxyCommand` pipe copies
- Omit `rsync -N` (macOS crtimes) on Linux targets, and omit `rsync -z` with SSH `Compression=no` on compressed media
- Taildrive mounts at `http://100.100.100.100:8080` (encrypted in WireGuard, avoiding WAN SMB chatter) via `drive:share`/`drive:access` and `grants`
- GUI Tailscale on macOS rejects `tailscale drive` CLI commands, add shares in Tailscale menu bar Settings or via `tailscale drive share` on Linux

Service exposure (`serve` vs `funnel`) and Tailscale SSH:
- `tailscale serve --bg <target>` publishes localhost ports, `unix:<socket>`, or `https+insecure://<host>:<port>` inside the tailnet with auto TLS
- `tailscale serve` takes `--https`, `--http`, `--tcp`, `--tls-terminated-tcp`, `--proxy-protocol`, `--set-path`, `--accept-app-caps`, `--service`
- `tailscale service list` inspects virtual `--service=svc:<name>` endpoints accessible to the host
- `tailscale funnel` exposes targets publicly, omit `"funnel"` from `nodeAttrs` to block Funnel tailnet-wide and run `tailscale funnel reset` to clear
- Tailscale SSH (`tailscale set --ssh`) authenticates via WireGuard identity and verifies host keys automatically without static authorized keys
- Tailscale SSH requires both a network `grants` rule on `tcp:22` and a matching top-level `ssh` rule
- Set `action: "check"` with `checkPeriod` on privileged `ssh` rules (`root`, prod tags), `users: ["autogroup:nonroot"]` and `acceptEnv` elsewhere

## [05]-[GOVERNANCE_AND_AUDIT]

Tailnet policy uses default-deny `grants` (replacing `acls`), tag-based infrastructure ownership, Tailnet Lock signing, and live API preview before writes.

| [INDEX] | [CAPABILITY]                   | [POLICY_SECTION]  | [PURPOSE]                                           |
| :-----: | :----------------------------- | :---------------- | :-------------------------------------------------- |
|  [01]   | `ip` (`tcp:443`, `udp:53`)     | `grants`          | Layer 3 and 4 allow rules with optional `via` route |
|  [02]   | `tailscale.com/cap/relay`      | `grants[].app`    | Grant `src` peers access to `dst` Peer Relays       |
|  [03]   | `tailscale.com/cap/drive`      | `grants[].app`    | Scope Taildrive `shares` and `ro` or `rw` access    |
|  [04]   | `tailscale.com/app-connectors` | `nodeAttrs[].app` | Bind connector tags to routed `domains`             |
|  [05]   | `ssh` (`accept` or `check`)    | Top-level `ssh`   | Grant Tailscale SSH identities and OS users         |

```json
{
  "tagOwners": { "tag:infra": ["autogroup:admin"], "tag:relay": ["autogroup:admin"], "tag:connector": ["autogroup:admin"] },
  "autoApprovers": {
    "exitNode": ["tag:infra"],
    "routes": {
      "0.0.0.0/0": ["tag:connector"],
      "::/0": ["tag:connector"],
      "fd7a:115c:a1e0:b1a:0:7:a01:100/120": ["tag:infra"]
    }
  },
  "nodeAttrs": [
    { "target": ["autogroup:member"], "attr": ["drive:share", "drive:access"] },
    { "target": ["autogroup:member"], "app": { "tailscale.com/app-connectors": [{ "name": "Apps", "connectors": ["tag:connector"], "domains": ["*.example.com"] }] } }
  ],
  "grants": [
    { "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["*"] },
    { "src": ["autogroup:member"], "dst": ["tag:infra"], "ip": ["tcp:22", "tcp:443"] },
    { "src": ["autogroup:member"], "dst": ["tag:relay"], "app": { "tailscale.com/cap/relay": [] } },
    { "src": ["autogroup:member"], "dst": ["tag:infra"], "app": { "tailscale.com/cap/drive": [{ "shares": ["media"], "access": "rw" }] } },
    { "src": ["autogroup:member"], "dst": ["autogroup:internet"], "via": ["tag:connector"], "ip": ["tcp:443"] },
    { "src": ["autogroup:member"], "dst": ["autogroup:internet"], "via": ["tag:infra"], "ip": ["*"] }
  ],
  "ssh": [
    { "action": "check", "checkPeriod": "12h", "src": ["autogroup:admin"], "dst": ["tag:infra"], "users": ["autogroup:nonroot", "root"] }
  ]
}
```

Ownership, autogroups, and host hardening:
- Tag servers, subnet routers, NAS, exit nodes, Peer Relays, and App Connectors via `--advertise-tags=tag:<role>` to decouple services from users
- Disable key expiry on tagged infrastructure alone and keep key expiry enabled on user laptops and phones
- Scope policy with `autogroup:member`, `autogroup:self`, `autogroup:tagged`, `autogroup:internet` (`via`), and `autogroup:nonroot`
- `autogroup:danger-all` admits external and shared nodes outside the tailnet, keep rules scoped to tailnet groups and tags
- Tailnet Lock (`tailscale lock status --json`, `init`, `sign`, `revoke-keys`) signs node keys locally against control-plane compromise
- Linux `--stateful-filtering` drops unsolicited inbound forwarded packets on routers and exit nodes, test Docker or netfilter rules before toggling
- `--shields-up` blocks incoming tailnet connections on roaming or untrusted hosts while preserving outbound tailnet access
- Provision headless nodes via OAuth clients (`--client-secret=file:<path>`) or single-use and ephemeral auth keys (`--auth-key=file:<path>`)
- Container nodes persist `TS_STATE_DIR` with `/dev/net/tun` and `NET_ADMIN`, reserving `TS_USERSPACE=true` for hosts lacking kernel TUN

Declarative audit, validation, and policy preview:

```bash
uv run --locked --script scripts/network.py tailscale --probe --api
tailscale get --json
tailscale get --set-flags
tscli list devices --all -o json
tscli list routes --device <node-id> -o json
tscli list keys --all -o json
tscli get dns configuration -o json
tscli get policy --json
tscli get policy validate --file <policy>.hujson
tscli get policy preview --current --type ipport --value '<tailnet-ip>:<port>'
```

Finding codes from `network.py tailscale`, `diagnose`, and `audit`:

| [INDEX] | [CODE]                        | [MEANING]                                | [ACTION]                                         |
| :-----: | :---------------------------- | :--------------------------------------- | :----------------------------------------------- |
|  [01]   | `tailscale_exit_node_active`  | Internet traffic exits via exit node     | Run `tailscale set --exit-node=` before WAN test |
|  [02]   | `tailscale_hard_nat_no_ipv6`  | Symmetric NAT with no IPv6 bypass        | Enable IPv6, static UDP `41641`, or Peer Relay   |
|  [03]   | `tailscale_derp_relay`        | Active or probed peer stuck on DERP      | Run `tailscale ping`, fix UDP path or Peer Relay |
|  [04]   | `tailscale_funnel_exposed`    | Local service published to internet      | Confirm exposure or run `tailscale funnel reset` |
|  [05]   | `tailscale_ssh_enabled`       | Host runs Tailscale SSH server           | Audit `grants` `tcp:22` and top-level `ssh`      |
|  [06]   | `tailscale_health_warning`    | Daemon reports active health warnings    | Read `tailscale status`, fix UDP buffers or NAT  |
|  [07]   | `tailscale_packet_drops`      | Inbound drops or outbound send errors    | Check `tailscale metrics print`, buffers, MSS    |
|  [08]   | `tailscale_key_expiring`      | Node key expired or near expiry          | Sign in user node or tag persistent infra        |
|  [09]   | `tailscale_unapproved_routes` | Advertised routes pending approval       | Approve route or add `autoApprovers.routes`      |
|  [10]   | `tailscale_legacy_acls`       | Policy uses deprecated `acls` syntax     | Replace `acls` with `grants` and validate policy |
|  [11]   | `tailscale_permissive_policy` | Wildcard grant or `autogroup:danger-all` | Scope `grants` to `autogroup:member` and tags    |
