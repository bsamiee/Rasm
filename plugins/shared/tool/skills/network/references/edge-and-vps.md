# [EDGE_AND_VPS]

Remote Linux VPS networking, dual-stack `nftables`, policy routing, kernel WireGuard, reverse proxies, router architectures, and remote verification.

## [01]-[VPS_HOST_AND_NFTABLES]

Linux network manager choice follows host role, as competing managers on one interface cause route and address races:

| [INDEX] | [MANAGER]          | [FIT]                                      | [CONFLICT_GUARD]                                              |
| :-----: | :----------------- | :----------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `systemd-networkd` | Headless VPS, routers, bridges, WireGuard  | Disable `NetworkManager-wait-online`, own virtual links alone |
|  [02]   | `NetworkManager`   | Workstations, Wi-Fi, WWAN, roaming laptops | Set `unmanaged-devices` for bridges and containers            |
|  [03]   | Netplan            | Cloud-init and Ubuntu YAML abstraction     | Select one `renderer`, run `netplan try --timeout 120`        |

Manager coexistence rules:
- Netplan file precedence -> `/run/netplan` shadows `/etc/netplan`, and both shadow `/lib/netplan` on matching filenames
- Unmanaged links in Netplan -> omit virtual or container bridges from Netplan YAML, keeping rendered daemons off virtual links
- Boot stalls -> disable unused `systemd-networkd-wait-online` or `NetworkManager-wait-online` when one manager owns uplinks
- Foreign PBR rules -> set `ManageForeignRoutingPolicyRules=no` in `/etc/systemd/networkd.conf` when `wg-quick`, Tailscale, or `ip rule` own PBR

Dual-stack `table inet` stateful `nftables` enforces default-drop ingress while admitting ICMPv4 PMTUD (Type 3 Code 4, Type 11), RFC 4890 ICMPv6 errors (PTB Type 2), link-local MLD, and hop-limit-verified NDP (Types 133–136):

```nft
#!/usr/sbin/nft -f

table inet host_filter
delete table inet host_filter

table inet host_filter {
    set ssh_v4 { type ipv4_addr; flags dynamic,timeout; timeout 60s; size 65536; }
    set ssh_v6 { type ipv6_addr; flags dynamic,timeout; timeout 60s; size 65536; }

    chain input {
        type filter hook input priority filter; policy drop;

        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop

        icmp type destination-unreachable icmp code frag-needed accept
        icmp type { time-exceeded, parameter-problem } accept
        icmp type echo-request limit rate 10/second burst 20 packets accept

        icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem } accept
        icmpv6 type echo-request limit rate 10/second burst 20 packets accept
        ip6 hoplimit 255 icmpv6 type { nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
        ip6 saddr { ::, fe80::/10 } ip6 hoplimit 1 icmpv6 type { 130, 131, 132, 143 } accept

        ct state new tcp dport 22 update @ssh_v4 { ip saddr limit rate 6/minute burst 10 packets } accept
        ct state new tcp dport 22 update @ssh_v6 { ip6 saddr and ffff:ffff:ffff:ffff:: limit rate 6/minute burst 10 packets } accept
        udp dport 51820 accept
        tcp dport { 80, 443 } accept
        udp dport 443 accept

        counter drop
    }

    chain forward {
        type filter hook forward priority filter; policy drop;

        ct state established,related accept
        ct state invalid drop
        icmp type destination-unreachable icmp code frag-needed accept
        icmpv6 type packet-too-big accept

        iifname "wg0" oifname "<wan-if>" accept
        counter drop
    }

    chain output {
        type filter hook output priority filter; policy accept;
    }
}
```

Firewall reload, forwarding offload, and conntrack rules:
- Table-scoped reload -> open with `table inet host_filter` then `delete table inet host_filter` to avoid wiping Docker or Tailscale tables
- Full ruleset flush -> reserve `flush ruleset` for single-owner hosts with no container or overlay daemon managing sibling tables
- Container firewall isolation -> use `references/virtual-and-containers.md` for Docker and Podman firewall and `nftables` rules
- Forward-chain MSS clamping -> use `references/tuning.md` for router `nftables` TCP SYN MSS clamping on PPPoE and tunnels
- Flowtable fastpath -> `flowtable f { hook ingress priority 0; devices = { <lan>, <wan> }; flags offload; }` with `flow add @f` on TCP and UDP
- Flowtable limits -> inspect `[OFFLOAD]` or `[HW_OFFLOAD]` in `conntrack -L`; offloaded flows bypass SQM and post-offload rules
- Raw `notrack` bypass -> attach `priority raw` (`-300`) `notrack` to high-PPS WireGuard (`udp dport 51820`), DNS, or BGP to cut conntrack locks
- Conntrack sizing -> keep `nf_conntrack_buckets` at `nf_conntrack_max / 4`, audit `conntrack -S`, keep `nf_conntrack_helper=0` with `ct helper`

Atomic validation and timed anti-lockout rollback protect remote SSH access during firewall writes:

```bash
{ printf 'table inet host_filter\ndelete table inet host_filter\n'; sudo nft list table inet host_filter; } \
  | sudo tee /etc/nftables.backup.nft >/dev/null
sudo nft -c -f /etc/nftables.conf
sudo systemd-run --unit=nft-rollback --on-active=120 /usr/sbin/nft -f /etc/nftables.backup.nft
sudo nft -f /etc/nftables.conf
# Confirm a fresh SSH session in another terminal, then cancel rollback:
sudo systemctl stop nft-rollback.timer
```

Policy-Based Routing (PBR) separates egress paths on multi-homed VPS hosts, VPN gateways, and dual-WAN routers without altering `main`:

```bash
ip route add default via <gw2> dev <if2> table 200
ip rule add from <src-ip2>/32 lookup 200 pref 1000
ip rule show
```

- Named routing tables -> register table IDs in `/etc/iproute2/rt_tables` or `RouteTable=` in `/etc/systemd/networkd.conf`
- Loose reverse-path filtering -> Linux evaluates `max(conf.all.rp_filter, conf.<if>.rp_filter)`, strict `all=1` overrides `<if>=0`
- Multi-homed asymmetric paths -> set `net.ipv4.conf.all.rp_filter=2` and `net.ipv4.conf.default.rp_filter=2` (RFC 3704 loose mode)
- Marked return validation -> enable `net.ipv4.conf.all.src_valid_mark=1` when `fwmark` PBR routes packets in both directions
- ECMP L4 hashing -> set `net.ipv4.fib_multipath_hash_policy=1` and `net.ipv6.fib_multipath_hash_policy=1` (5-tuple; QUIC Anycast needs CID LB)

## [02]-[WIREGUARD_AND_OVERLAYS]

Overlay selection trades kernel throughput and raw protocol freedom against zero-port CGNAT traversal and managed coordination:

| [INDEX] | [OVERLAY]         | [DATA_PLANE]     | [NAT_TRAVERSAL]          | [PROTOCOLS]     | [FIT]                      |
| :-----: | :---------------- | :--------------- | :----------------------- | :-------------- | :------------------------- |
|  [01]   | Kernel WireGuard  | In-kernel UDP    | Static peer or forward   | Any IPv4/v6/UDP | Site-to-site, VPS, top PPS |
|  [02]   | Tailscale         | `wireguard-go`   | STUN, DISCO, Relay, DERP | Any IPv4/v6/UDP | Host meshes, CGNAT, Grants |
|  [03]   | Cloudflare Tunnel | Outbound QUIC/H2 | Zero open ports          | HTTP, WARP L4   | Web origins behind CGNAT   |

Use `references/tailscale.md` for Tailscale direct paths, Peer Relays, Linux UDP GRO, subnet routers, and Grants.

Kernel WireGuard adds `60 B` over IPv4 (`20` IP, `8` UDP, `32` WireGuard and Poly1305) and `80 B` over IPv6 (`40` IP, `8` UDP, `32` WireGuard):
- Standard Ethernet outer (`1500` MTU) -> set `MTU=1420` for dual-stack outer safety (`1440` fits IPv4-only outer endpoints)
- PPPoE or VLAN outer (`1492` MTU) -> set `MTU=1400` (`1412` exact IPv6-over-PPPoE) to prevent outer fragmentation
- Cellular 464XLAT or nested tunnels -> set `MTU=1280`, universal IPv6 minimum ceiling avoiding PMTUD black holes
- `PersistentKeepalive=25` -> set on NATed or dynamic-IP initiators alone, omitting on static public servers to avoid mobile wakeups
- Loop-free full tunnel -> stamp outer UDP with `fwmark`, steer unmarked traffic to `wg0`, keep LAN routes in `main` via `suppress_prefixlength 0`

Native `systemd-networkd` `.netdev` and `.network` units replace `wg-quick` shell hooks on Linux servers and routers, surviving reloads with PBR:

```ini
# /etc/systemd/network/50-wg0.netdev
[NetDev]
Name=wg0
Kind=wireguard
MTUBytes=1420

[WireGuard]
PrivateKeyFile=/etc/systemd/network/wg0.key
ListenPort=51820
FirewallMark=51820
RouteTable=off

[WireGuardPeer]
PublicKey=<peer-public-key>
PresharedKeyFile=/etc/systemd/network/wg0.psk
Endpoint=<peer-host>:51820
AllowedIPs=0.0.0.0/0, ::/0
PersistentKeepalive=25
```

```ini
# /etc/systemd/network/50-wg0.network
[Match]
Name=wg0

[Network]
Address=10.200.0.2/24
Address=fd12:3456:789a:200::2/64

[Route]
Destination=0.0.0.0/0
Table=51820

[Route]
Destination=::/0
Table=51820

[RoutingPolicyRule]
Family=both
Table=main
SuppressPrefixLength=0
Priority=100

[RoutingPolicyRule]
Family=both
FirewallMark=51820
InvertRule=yes
Table=51820
Priority=200
```

- Dual-stack PBR rules -> set `Family=both` in `[RoutingPolicyRule]`, as omitted `To=` and `From=` default to `ipv4` alone and leak IPv6
- Key file permissions -> set `wg0.key` and `wg0.psk` to `root:systemd-network` `0640`, or load credential `network.wireguard.private.wg0`
- Split-horizon DNS vs NAT hairpinning -> resolve internal names to LAN or tunnel IPs locally, keeping flows off WAN NAT and preserving client IPs
- TunnelVision kill-switch -> `SuppressPrefixLength=0` leaks DHCP Option 121 `/1` routes; drop `oifname != "wg0" meta mark != 51820` outside LAN
- Multi-hop return pinning -> save `fwmark` in `postrouting` (`ct mark set meta mark`) and restore in `prerouting` (`meta mark set ct mark`)

## [03]-[INGRESS_AND_PROXIES]

Reverse proxy choice depends on automated ACME and ECH workflows, L4 passthrough needs, and dynamic control-plane requirements:

| [INDEX] | [PROXY] | [HTTP3_QUIC]                  | [PROXY_V2]                                      | [FIT]                       |
| :-----: | :------ | :---------------------------- | :---------------------------------------------- | :-------------------------- |
|  [01]   | Caddy   | Default UDP 443, `Alt-Svc`    | `listener_wrappers { proxy_protocol; tls }`     | Auto ACME DNS-01, ARI, ECH  |
|  [02]   | Nginx   | `listen 443 quic reuseport`   | `listen ... proxy_protocol`, `set_real_ip_from` | High-concurrency L7 origins |
|  [03]   | HAProxy | `bind quic4@:443 ... alpn h3` | `accept-proxy` frontend, `send-proxy-v2` server | L4 SNI passthrough, HA LB   |
|  [04]   | Envoy   | UDP `quic_options` listener   | `envoy.filters.listener.proxy_protocol`         | Dynamic xDS, gRPC, mesh     |

TLS 1.3, ECH, ACME DNS-01, and OCSP-free certificate rules:
- OCSP retirement -> Let's Encrypt dropped OCSP URLs in May 2025 and ended OCSP responders in August 2025; use CRLs and remove `ssl_stapling`
- Short-lived certs and ARI -> ACME `shortlived` profile issues 6-day certs (renewing every 2–3 days), paired with daily ARI (RFC 9773) polling
- Encrypted Client Hello (ECH) -> encrypts inner SNI using public `HTTPS` DNS RR keys (Caddy global `dns` and `ech`, or Cloudflare proxy ECH)
- Private-service ACME DNS-01 -> issue `*.internal.<domain>` via DNS-01 TXT without opening port 80, paired with split-horizon private DNS
- Non-public namespaces -> public CAs reject `home.arpa` and `.internal`; serve local ACME via `step-ca` or Caddy `issuer internal`
- Nginx QUIC `reuseport` -> set `reuseport` once per IP and port across server blocks, advertising `Alt-Svc: h3=":443"; ma=86400`

```caddyfile
{
    dns <provider> {env.DNS_API_TOKEN}
    ech <public-host>
    servers {
        listener_wrappers {
            proxy_protocol {
                allow 10.200.0.1/32 fd12:3456:789a:200::1/128
                fallback_policy reject
            }
            tls
        }
    }
}

*.internal.<domain> {
    tls {
        issuer acme {
            profile shortlived
        }
    }
    reverse_proxy 127.0.0.1:8080
}
```

PROXY protocol v2 and ingress model boundaries:
- PROXY v2 ordering -> place `proxy_protocol` before `tls` on listeners to read binary L3/L4 headers ahead of TLS handshake bytes
- Mandatory proxy allowlist -> restrict `allow` or `set_real_ip_from` to trusted proxy IPs and reject untrusted peers to stop IP spoofing
- QUIC caveat -> TCP PROXY protocol wraps L4 TCP/TLS passthrough hops (VPS HAProxy -> WireGuard -> LAN); HTTP/3 terminates at public ingress
- Cloudflare Authenticated Origin Pulls -> enforces mTLS (`ssl_client_certificate`, `ssl_verify_client on`) on public origins, ignored on Tunnels
- Cloudflare Tunnel (`cloudflared`) -> opens outbound QUIC (no TCP HoL) or HTTP/2 to Cloudflare POPs with zero open ports, within HTTP limits
- Direct VPS ingress over WireGuard -> keeps end-to-end TLS via SNI passthrough and PROXY v2, supporting arbitrary TCP and UDP protocols

Dual-stack IPv6-first origin checks confirm both families serve matching HTTP/3 and TLS responses, binding `[::]:443` and `0.0.0.0:443` when `ipv6only=on`:

```bash
curl-impersonate -6 -s -o /dev/null -w '%{json}\n' --http3-only https://<host>/
curl-impersonate -4 -s -o /dev/null -w '%{json}\n' --http3-only https://<host>/
q --format=json <host> A AAAA HTTPS
```

## [04]-[ROUTER_BLUEPRINTS]

Router platforms map VLANs, stateful firewalls, VPNs, DNS, HA, and SQM onto distinct primitives:

| [INDEX] | [PLATFORM]       | [L2_VLANS]               | [FIREWALL]                         | [VPN_AND_DNS]            | [HA_AND_SQM]               |
| :-----: | :--------------- | :----------------------- | :--------------------------------- | :----------------------- | :------------------------- |
|  [01]   | OpenWrt          | DSA `br-lan` bridge VLAN | `firewall4` (`fw4`, `nftables`)    | WG, `dnsmasq`/Unbound    | CAKE, `cake-autorate`      |
|  [02]   | OPNsense         | 802.1Q on LAGG or NIC    | FreeBSD `pf`, floating, aliases    | `if_wg`, Unbound, Kea    | CARP, Kea HA, `fq_codel`   |
|  [03]   | MikroTik ROS 7   | Bridge `vlan-filtering`  | `/ip` and `/ipv6 filter`, `mangle` | WG, built-in or Unbound  | VRRP, CAKE off `fasttrack` |
|  [04]   | UniFi Network 9+ | PoE trunks (Native+tag)  | Zone-Based (6 core + custom)       | WG, Teleport, Site Magic | Shadow HA, Smart Queues    |

Use `references/tuning.md` for CAKE parameters, framing overhead, shaper sizing, and MSS clamping, and use `references/lan.md` for VLAN zone policies, addressing tiers, and L2 first-hop defense.

Platform setup traps:
- OpenWrt -> define `bridge-vlan` ports (`u*` untagged, `t` tagged), inspect `fw4 print`, place hooks in `/etc/nftables.d/`, disable HW offload
- OPNsense DHCP -> Kea replaces EOL ISC DHCP with native Control Agent HA and static Unbound DNS; pair Dnsmasq or RFC 2136 for dynamic DNS
- OPNsense HA -> bind WireGuard and OpenVPN services to CARP VHIDs, failing tunnels over with virtual IPs
- MikroTik L3HW -> `l3-hw-offloading=yes` bypasses CPU; mark shaped flows in `mangle` and add `connection-mark=!<mark>` on `fasttrack-connection`
- UniFi Zone-Based Firewall -> place `IoT` and `Camera` in custom zones outside `Internal`, `External`, `Gateway`, `VPN`, `Hotspot`, `DMZ`
- Linux VRRP HA -> cloud VPS links lack multicast; configure `keepalived` with `unicast_peer`, `nopreempt`, and `conntrackd` state sync

Ordered build sequence across `Local LAN <-> Router <-> Remote VPS` prevents lockout and unroutable intermediate states:
1. Out-of-band access -> reserve an untagged router admin port or console and hold an active VPS SSH session before firewall or VLAN writes
2. Router L2 and L3 base -> configure bridge or passthrough WAN, VLAN trunks, dual-stack GUA and ULA prefixes, DHCP/SLAAC, and local DNS
3. Router firewall and SQM -> apply zone rules, forward-chain MSS clamping, and WAN SQM offload exclusions, proving zone allow and block paths
4. VPS host and `nftables` -> stabilize `systemd-networkd` or Netplan, apply stack sysctls, load dual-stack `nftables` under `systemd-run` rollback
5. Site-to-site WireGuard -> link router and VPS with matched MTU, `fwmark` PBR, and `rp_filter=2`, confirming bidirectional loop-free reachability
6. Public ingress and DNS -> configure reverse proxy (HTTP/3, TLS 1.3, DNS-01, PROXY v2 or AOP/Tunnel), `A`/`AAAA`/`HTTPS`, split-horizon DNS
7. End-to-end verification -> prove IPv4 and IPv6 HTTP/3 parity, confirm real client IPs in origin logs, capture `network.py remote <ssh-host>`

## [05]-[REMOTE_VERIFICATION]

`network.py remote <ssh-host>` runs one pipelined non-interactive `ssh -o BatchMode=yes` read-only probe over Linux VPS hosts, VMs, and routers (`ip`, `tc`, `ethtool`, `sysctl`, `ss`, `/proc/net/dev`, `/proc/net/softnet_stat`, `nf_conntrack`, `nft`/`ufw`, and `tailscale` when present):

```bash
uv run --no-config --locked --script scripts/network.py remote <ssh-host>
```

Finding codes (`layer="linux"` for `[01]`–`[07]`, `layer="host_security"` for `[08]`) route directly to corrective settings:

| [INDEX] | [CODE]                     | [MEANING]                         | [FIX]                                                          |
| :-----: | :------------------------- | :-------------------------------- | :------------------------------------------------------------- |
|  [01]   | `linux_no_bbr`             | TCP congestion control not `bbr`  | Set `tcp_congestion_control=bbr` (`references/tuning.md`)      |
|  [02]   | `linux_no_fq_pacing`       | Egress qdisc lacks `fq` pacing    | Set `default_qdisc=fq` and link qdisc (`references/tuning.md`) |
|  [03]   | `linux_udp_gro_off`        | Default NIC disables UDP GRO      | Enable `rx-udp-gro-forwarding` (`references/tailscale.md`)     |
|  [04]   | `linux_udp_buf_small`      | `rmem_max`/`wmem_max` below min   | Raise QUIC/WG socket ceilings (`references/tuning.md`)         |
|  [05]   | `linux_no_plpmtud`         | `tcp_mtu_probing` is `0`          | Set `net.ipv4.tcp_mtu_probing=1` (`references/tuning.md`)      |
|  [06]   | `linux_softnet_drops`      | `softnet_stat` dropped `> 0`      | Tune `netdev_max_backlog`, budget (`references/tuning.md`)     |
|  [07]   | `linux_conntrack_pressure` | `count/max >= 0.8` or ratio `> 8` | Scale `nf_conntrack_max` and `buckets` (`max / 4`)             |
|  [08]   | `linux_wildcard_listeners` | Unexpected `0.0.0.0`/`[::]` bind  | Rebind daemons to loopback or tunnel, lock `nftables`          |

Direct readback commands confirm runtime state on Linux VPS hosts and routers after edits:
- Firewall rules and counters -> `sudo nft list ruleset`
- Conntrack pressure and offload -> `sudo conntrack -S` and `sudo conntrack -L`
- Policy routing and PBR tables -> `ip rule show` and `ip route show table <id>`
- Reverse-path filter state -> `sysctl net.ipv4.conf.all.rp_filter net.ipv4.conf.all.src_valid_mark`
- Kernel WireGuard handshakes and endpoints -> `sudo wg show`
- Declarative network manager state -> `networkctl status` or `nmcli device status`
- Listening sockets and owning PIDs -> `sudo ss -tulnp`
