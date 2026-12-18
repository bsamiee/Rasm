# [TAILSCALE]

Tailnet direct-path tuning, Linux forwarding offloads, routing architecture, transfers, service exposure, and tailnet policy.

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
mapfile -t devs < <({ ip -j -4 route get 8.8.8.8; ip -j -6 route get 2001:4860:4860::8888; } 2>/dev/null | jq -rn '[inputs[].dev] | unique[]')
printf '%s\0' "${devs[@]}" | xargs -0 -I '{}' sudo ethtool -K '{}' rx-udp-gro-forwarding on rx-gro-list off
```

Persistence order across Linux network managers, read back through `ethtool -k <nic>` or an empty `tailscale status --json` `.Health`:
- `systemd-networkd` -> `99-default.link.d/*.conf` drop-in, `GenericReceiveOffloadUDPForwarding=yes`, `GenericReceiveOffloadList=no`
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

## [04]-[FLEET_ACCESS]

Host configuration generates client settings and host keys for OpenSSH, including Win32-OpenSSH. Use the short name from the host row. A direct alias selects the public address for installation and recovery.

| [INDEX] | [DESTINATION]   | [COMMAND]                                                  | [ROUTE]                                                 |
| :-----: | :-------------- | :--------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Mac or server   | `ssh <name>`                                               | Login user over MagicDNS                                |
|  [02]   | Windows         | `ssh -T windows 'Get-Location \| ConvertTo-Json -Depth 3'` | PowerShell over the guest's own tailnet address         |
|  [03]   | Linux builder   | `ssh linux-builder`                                        | Mac loopback, with ProxyJump through the Mac from peers |
|  [04]   | Container       | `docker --context <name> exec -i <container> <command>`    | Engine on the named server or the Mac's builder         |
|  [05]   | Files           | `rclone ls <name>:`                                        | SFTP from a Mac or server to a peer, including Windows  |
|  [06]   | Server recovery | `ssh <name>-direct`                                        | Public OpenSSH as root                                  |

- With 2 or more Macs, `<mac>-builder` names a remote guest, and the Mac's own `linux-builder` alias wakes its guest
- `docker context ls` lists the engine names
- Windows commands need a running VM, a remote PowerShell expression quoted on the calling shell, and JSON for structured results
- Remote PowerShell keeps the native command's exit code
- Scripts from Bash run as `ssh -T windows "pwsh -NoProfile -EncodedCommand $(iconv -f UTF-8 -t UTF-16LE <script.ps1 | base64 -w0)"`
- Shells share one connection on Unix, while SFTP, rsync, Docker, Nix store transfers and forwarding-only sessions open their own
- Tunnels tied to a command's lifetime use `ssh -S none -L <port>:127.0.0.1:<port> <name> <command>`
- Server work surviving logout runs as `ssh <name> systemd-run --user --collect --unit=<job> <command>`
- Its output reads with `ssh <name> journalctl --user -u <job>`
- Nix reads the declared build machines and keys as root, and a normal shell uses the host's login account
- Remote `nix-ssh` accounts run only the Nix daemon command

### [04.1]-[AGENT_TOOLS]

Select a peer by host name in a Codex thread. Host configuration writes `~/.codex/environments.toml` for the CLI and the Windows guest. The calling host owns the model login. The peer runs `codex exec-server --listen stdio` over SSH for files and commands. Running a separate Codex conversation on the peer still needs that host's own login.

For Windows GUI work, sign in to the desktop once. The vendor's `cua-driver-serve` task runs there. SSH uses Session 0, so a [Windows MCP client](https://github.com/trycua/cua/blob/main/libs/cua-driver/rust/Skills/cua-driver/WINDOWS.md) must select the running daemon's named pipe. Use the following command as the MCP transport.

```bash
ssh -T windows 'cua-driver mcp --socket \\.\pipe\cua-driver'
```

Inspect the interactive daemon with `ssh -T windows 'Get-Process cua-driver | Select-Object Id,SessionId | ConvertTo-Json'`. If the signed-in desktop has no daemon, start its task with `ssh -T windows 'Start-ScheduledTask -TaskName cua-driver-serve'`.

### [04.2]-[PHONE_AND_HTTPS]

iPhones connect as personal devices. A phone SSH app keeps its own key. Put its public half in the owner's `sshClients.iphone` in the host configuration's user module and apply the hosts and guest. The phone accepts no inbound SSH. Use `tailscale file cp <file> <name>:` for Taildrop between personal devices. Tagged servers use SFTP or rsync.

T3 owns its private HTTPS listener on each agent host. Use Connect to interact from a linked thread or `ssh <name> t3 pair --tailscale` to pair a client on the tailnet. Inspect the URL with `tailscale serve status`. The Mac Standalone client needs a TCP backend. Leave the T3 port in place when serving another app.

`tailscale serve --bg --https=<free-port> http://127.0.0.1:<port>` publishes a private endpoint. Funnel publishes to the internet. The policy grants permission to use it on personal devices and tagged servers. Only start a Funnel for an explicitly public endpoint. Inspect `tailscale funnel status` and remove just that listener with `tailscale funnel --https=<port> off`.

## [05]-[POLICY_AND_ROLLOUT]

Pulumi owns the policy, global DNS, HTTPS and device keys, replacing console edits. The host configuration's Tailscale module supplies the client policies, server routing and relay ports.

- Personal devices enroll through native login and stay untagged, and the host installer supplies server tags
- Pulumi disables key expiry on the owner's devices and declared server tags, excluding shared devices
- Both groups reach each other and can use the tagged servers as peer relays, and exit routes are auto-approved for the server tags
- Clients select an exit node only when they need one
- Linux daemons read `/etc/tailscale/tailscaled.json` and `/etc/tailscale/syspolicy.json`
- `tailscale syspolicy list` shows incoming connections, DNS and posture preferences
- Every server answers OpenSSH on TCP 22, as host configuration sets `RunSSHServer = false` and the policy holds no `ssh` rule or `sshTests`
- IP grants for TCP 22 carry the logins, and a new host gets its login keys from the host configuration's identity step
- `network.py tailscale --api` reports `devices.tailscale_ssh`, `incoming_blocked`, `exit_nodes` and `pending_routes`
- Nodes in `devices.tailscale_ssh` have drifted from the host configuration

Read the current state and preview proposed policy changes with the following commands.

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
|  [05]   | `tailscale_ssh_enabled`       | Tailscale SSH running again on a node    | Redeploy its host configuration for OpenSSH      |
|  [06]   | `tailscale_health_warning`    | Daemon reports active health warnings    | Read `tailscale status`, fix UDP buffers or NAT  |
|  [07]   | `tailscale_packet_drops`      | Inbound drops or outbound send errors    | Check `tailscale metrics print`, buffers, MSS    |
|  [08]   | `tailscale_key_expiring`      | Node key expired or near expiry          | Renew the login and reconcile with Pulumi        |
|  [09]   | `tailscale_unapproved_routes` | Advertised routes pending approval       | Approve route or add `autoApprovers.routes`      |
|  [10]   | `tailscale_legacy_acls`       | Policy uses deprecated `acls` syntax     | Replace `acls` with `grants` and validate policy |
|  [11]   | `tailscale_permissive_policy` | Wildcard grant or `autogroup:danger-all` | Scope `grants` to `autogroup:member` and tags    |
