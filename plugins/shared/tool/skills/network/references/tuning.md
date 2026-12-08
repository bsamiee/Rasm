# [TUNING]

Network optimization targets bottleneck queues, WAN forwarding, host transport stacks, path MTU, and DNS resolvers.

Use `references/wifi.md` for Wi-Fi radio and AWDL tuning, and use `references/tailscale.md` for Tailscale direct paths, UDP GRO, and exit nodes.

## [01]-[QUEUE_MANAGEMENT]

Loaded latency grows inside unmanaged FIFO buffers at the slowest link, on home and branch paths an ISP uplink or head-end.

Bufferbloat triage follows responsiveness under saturation:
- `bufferbloat` -> Apple `networkQuality` bands (under `200` RPM Low, `200` to `800` Medium, over `800` High) and loaded-to-idle ratio
- Directional split -> `networkQuality -s -c` splits H2 `lud_self_*` while `dl_responsiveness` and `ul_responsiveness` cover H2 and H3
- Queue algorithm -> CAKE (`sch_cake`) beats `fq_codel` where supported, combining shaping, host fairness, DiffServ tins, and wire framing math
- Fixed-link rate -> shape upload ahead of download to `85`–`95%` of idle rate; verify via `iperf3 -c <host> --bidir -O 3 --get-server-output`

CAKE options (`tc-cake(8)`) govern priority tins, per-host fairness, and asymmetric uplinks:

| [INDEX] | [OPTION]           | [ROLE]                                                                                 |
| :-----: | :----------------- | :------------------------------------------------------------------------------------- |
|  [01]   | `diffserv4`        | Splits Bulk (CS1/LE 6.25%), Best Effort, Video, and Voice into isolated priority tins  |
|  [02]   | `dual-srchost`     | Applies egress fairness by LAN source IP ahead of per-flow queuing                     |
|  [03]   | `dual-dsthost`     | Applies ingress fairness by LAN destination IP ahead of per-flow queuing               |
|  [04]   | `nat`              | Reads conntrack inner LAN addresses before host isolation on NAT WAN interfaces        |
|  [05]   | `wash`             | Clears untrusted inbound DSCP marks to CS0, blocking remote priority hijacking         |
|  [06]   | `ack-filter`       | Drops redundant TCP ACKs on steep asymmetric uplinks, protecting upload from downloads |
|  [07]   | `autorate-ingress` | Passive ingress-only rate estimator, lags sudden drops and leaves egress unshaped      |
|  [08]   | `ingress`          | Counts received drops in downlink IFB shaper accounting, keeping 2+ packets per flow   |

CAKE queue inspection and NAT DSCP recovery:
- Queue telemetry -> read `tc -s qdisc show` per-tin `pk_delay`, `av_delay`, `sp_delay`, ECN `marks` vs `drops`, `ack_drop`, and `way_cols`
- NAT DSCP restore -> save egress DSCP in `ct mark` and restore ahead of IFB via `tc ... action ctinfo dscp 0x0000003f 0x01000000`

Framing compensation aligns shaper accounting with wire bytes, as underestimation leaks bloat on small ACKs and voice frames while slight overestimation costs negligible throughput:

| [INDEX] | [ACCESS_LINK]      | [CAKE_SETTING]                        | [BASIS]                                                                   |
| :-----: | :----------------- | :------------------------------------ | :------------------------------------------------------------------------ |
|  [01]   | DOCSIS cable       | `docsis` (`overhead 18 mpu 64 noatm`) | Matches CMTS Ethernet and FCS metering on 64-byte minimum wire frames     |
|  [02]   | Raw Ethernet       | `ethernet` (`overhead 38 mpu 84`)     | Adds 14B L2, 4B FCS, and 20B preamble/IFG on 84-byte wire floor           |
|  [03]   | VDSL2 PTM bridged  | `bridged-ptm` (`overhead 22 ptm`)     | Covers Ethernet header, FCS, and 64/65-octet PTM framing                  |
|  [04]   | VDSL2 PTM PPPoE    | `pppoe-ptm` (`overhead 30 ptm`)       | Adds 6B PPPoE and 2B PPP encapsulation above PTM Ethernet                 |
|  [05]   | GPON / XGS-PON     | `overhead 44 mpu 64`                  | Covers Ethernet, 802.1Q VLAN (`ether-vlan` +4B), PPPoE (+8B), GEM framing |
|  [06]   | 5G FWA / LTE / LEO | `overhead 44` with `cake-autorate`    | Radio-scheduled rates swing continuously, dynamic rate control dominates  |

Variable-rate links (cellular 5G FWA, LTE, LEO satellite) swing with cell congestion, handovers, and weather, breaking fixed ceilings:
- `cake-autorate` probes reflectors for OWD and RTT growth above baseline, scaling ingress and egress across per-direction `min`/`base`/`max`
- Built-in `autorate-ingress` adjusts download alone after queue buildup starts, leaving upload bufferbloat unmanaged

L4S (RFC 9330, RFC 9331, RFC 9332) and Low-Latency DOCSIS hold queuing delay near sub-millisecond levels under load:
- L4S combines `ECT(1)` marking (RFC 9331), `DualPI2` Dual-Queue Coupled AQM (RFC 9332, Linux `sch_dualpi2` from 6.17), and AccECN (RFC 9768)
- `tc-dualpi2(8)` knobs -> tune `step_thresh`, `coupling_factor`, `target`, `classic_protection`, and `l4s_ect` (keep `any_ect` off public WAN)
- CableLabs Low-Latency DOCSIS (DOCSIS 3.1 and 4.0) runs Dual-Queue Coupled AQM on CMTS and modems, isolating L4S and NQB flows from bulk queues
- L4S A/B test -> compare `networkQuality -s -c -f h3,L4S` against `-f h3,noL4S` (and `h2,L4S` against `h2,noL4S`) before writing host sysctls
- `ecn_disabled_on_path` -> host sets `net.inet.tcp.ecn=1` while `networkQuality -s -c` `other.ecn_values` reports `ecn_disabled`

## [02]-[WAN_ARCHITECTURE]

Gateway handoff mode, IPv6 translation avoidance, offload tradeoffs, and MSS clamping decide WAN latency before host tuning takes effect:
- Modem-only bridge -> passes public IPv4 and IPv6 Prefix Delegation to the primary router, removing extra NAT state and queue stages
- IP passthrough -> hands WAN addressing to one router where bridge mode is absent, with ISP gateway Wi-Fi, firewall, and filters disabled
- Double NAT -> cascading routers without bridge mode breaks inbound port mapping, duplicates conntrack state, and forces relay paths
- Cellular 464XLAT (RFC 6877) -> CLAT and PLAT (NAT64) add CGNAT queues and 20B IPv6 headers, shrinking IPv4 MTU (`1280` to `1480`)
- `ipv4_v6_gap`, `ipv4_throughput_penalty`, `ipv6_unreachable` -> enable router IPv6 Prefix Delegation or Passthrough to bypass CLAT and PLAT
- Corroboration -> pause any `local_bandwidth_consumer`, verify zero gateway loss, run `diagnose --speed --family-split`, and trace via `trip`

Software queue management and hardware fast-paths are mutually exclusive on shaped flows, as hardware flow offload bypasses kernel qdiscs completely. One qdisc lock serializes each direction, and single-core IPC and clock speed cap classic single-WAN CAKE throughput; Linux 7.0 `cake_mq` (`iproute2 7.0`) scales across multi-TX-queue NICs and CPUs while omitting `autorate-ingress`:

| [INDEX] | [PLATFORM]        | [SHAPER]                      | [OFFLOAD_RULE]                        | [GIGABIT_SIZING]                        |
| :-----: | :---------------- | :---------------------------- | :------------------------------------ | :-------------------------------------- |
|  [01]   | OpenWrt           | Linux `sch_cake`, `fq_codel`  | Disable Software and Hardware Offload | Fast ARM64 near 1 Gbps, x86_64 1–2.5G   |
|  [02]   | OPNsense          | FreeBSD `dummynet` `fq_codel` | Disable NIC TSO and LRO on WAN/LAN    | High single-core x86_64, no native CAKE |
|  [03]   | MikroTik RouterOS | Native `cake`, `fq_codel`     | Exempt shaped WAN from FastTrack      | Fast ARM64 or x86 CHR without FastTrack |
|  [04]   | UniFi Gateway     | Smart Queues (`fq_codel`)     | Disables hardware acceleration on WAN | Cap shaping to gateway Smart Queues     |

MSS clamping (RFC 6691) stops silent TCP stalls across PPPoE (`MTU 1492`), 464XLAT, and tunnels when upstream hops drop ICMP Fragmentation Needed or Packet Too Big messages. Clamping rewrites SYN MSS on the router forward chain to `MTU - 40` (IPv4) and `MTU - 60` (IPv6), giving `1452` and `1432` on PPPoE `1492` and fixing every LAN host without lowering host interface MTU:

```nft
table inet filter {
    chain forward {
        type filter hook forward priority filter; policy accept;
        tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu
    }
}
```

## [03]-[HOST_STACKS]

Single-flow throughput caps at socket buffer bytes divided by RTT, requiring buffers sized to Bandwidth-Delay Product: `BDP = Bandwidth (bps) * RTT (s) / 8`. At `1 Gbps` and `50 ms` RTT, BDP equals `6.25 MB` (`~6 MiB`), where a `4 MiB` ceiling caps single-flow speed near `671 Mbps`, while blind `64 MiB` caps inflate kernel memory across concurrent sockets and bloat unmanaged LAN queues. Single-flow `iperf3` rate trailing `-P 4` parallel rate with zero retransmits isolates a buffer ceiling from link saturation.

Verified macOS 27 `sysctl` keys govern ECN, L4S, autotuning ceilings, and PMTUD:

| [INDEX] | [KEY]                               | [DEFAULT] | [ROLE]                                                                    |
| :-----: | :---------------------------------- | :-------- | :------------------------------------------------------------------------ |
|  [01]   | `net.inet.tcp.ecn`                  | `1`       | Classic RFC 3168 ECN negotiation                                          |
|  [02]   | `net.inet.tcp.ecn_setup_percentage` | `100`     | Share of outbound flows attempting ECN setup                              |
|  [03]   | `net.inet.tcp.l4s`                  | `0`       | Outbound TCP L4S (`ECT(1)`) opt-in, prove gain with `networkQuality`      |
|  [04]   | `net.inet.tcp.accurate_ecn`         | `0`       | AccECN (RFC 9768) TCP feedback read by L4S                                |
|  [05]   | `net.classq.fq_codel.enable_l4s`    | `1`       | L4S marking in interface `fq_codel` (`enable_pacing: 1`, `enable_ecn: 0`) |
|  [06]   | `net.inet.tcp.doautorcvbuf`         | `1`       | Automatic TCP receive buffer scaling                                      |
|  [07]   | `net.inet.tcp.autorcvbufmax`        | `4194304` | Receive autotuning ceiling (4 MiB), bounding high-BDP single-flow rate    |
|  [08]   | `net.inet.tcp.autosndbufmax`        | `4194304` | Send autotuning ceiling (4 MiB)                                           |
|  [09]   | `kern.ipc.maxsockbuf`               | `8388608` | Global socket buffer ceiling (8 MiB) across TCP and UDP                   |
|  [10]   | `net.inet.tcp.path_mtu_discovery`   | `1`       | TCP PMTUD (`pmtud_blackhole_detection: 1`, `pmtud_blackhole_mss: 1200`)   |
|  [11]   | `net.inet.tcp.fastopen`             | `3`       | TCP Fast Open enabled on client and server sockets                        |
|  [12]   | `net.inet.tcp.tso` / `.sack`        | `1` / `1` | TCP Segmentation Offload and Selective Acknowledgment                     |

macOS stack rules:
- Buffer clamping -> macOS clamps `autorcvbufmax` and `autosndbufmax` to `kern.ipc.maxsockbuf`, raising `maxsockbuf` ahead of TCP buffer ceilings
- Absent keys -> `ecn_initiate_out`, `ecn_negotiate_in`, `doautosndbuf`, and `net.inet.tcp.notsent_lowat` do not exist on macOS 27
- Per-socket pacing -> Darwin exposes `TCP_NOTSENT_LOWAT` through `setsockopt`, not a global sysctl
- `tcp_l4s_disabled` -> macOS enables `fq_codel` L4S with `net.inet.tcp.l4s=0`, raising `l4s` and `accurate_ecn` only when `-f L4S` wins

Linux hosts inspect live per-link qdiscs via `tc -j -s qdisc show`, as `default_qdisc` leaves existing interfaces unchanged, beside `sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_notsent_lowat net.ipv4.tcp_moderate_rcvbuf net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem`:
- BBR with `fq` -> mainline `tcp_bbr` includes BBRv1 while BBRv3 stays out-of-tree; pair `tcp_congestion_control=bbr` with `default_qdisc=fq`
- `net.ipv4.tcp_mtu_probing=1` -> activates RFC 4821 PLPMTUD on black-holed paths where intermediate firewalls drop ICMP
- `net.ipv4.tcp_slow_start_after_idle=0` -> retains learned `cwnd` across idle gaps on persistent HTTP/2, RPC, and SSH connections
- `net.ipv4.tcp_notsent_lowat=16384` (up to `65536`) -> caps unsent write-queue bytes, keeping `fq`/BBR pacing and HTTP/2 priority responsive
- TCP buffer ceilings -> pair `tcp_rmem`/`tcp_wmem` max near `2 * BDP` (`16777216` at 1G/60 ms) with `rmem_max`/`wmem_max` and `tcp_moderate_rcvbuf=1`
- NIC rings and steering -> inspect `ethtool -g/-c <if>` (`-G` bounces link); scale queues across CPUs via RSS, RPS/RFS (`rps_flow_cnt`), and XPS
- SoftIRQ saturation -> read `/proc/net/softnet_stat` hex columns 2 (`dropped`, `netdev_max_backlog`) and 3 (`time_squeeze`, raise `netdev_budget`)
- Live TCP limiters -> `ss -tinm` shows `rwnd_limited`, `sndbuf_limited`, `app_limited`, `dsack_dups`, `reord_seen`; `nstat -az` reads SNMP drops

QUIC, HTTP/3, TLS 1.3, and Happy Eyeballs rules:
- QUIC UDP floor -> QUIC (RFC 9000) ignores `tcp_rmem`/`tcp_wmem`; raise Linux `rmem_max` and `wmem_max` to `7500000`+ bytes to avoid drops
- Linux UDP accounting -> Linux doubles `SO_RCVBUF` internally for metadata, sizing user-space QUIC buffers from `rmem_max`/`wmem_max`
- UDP GSO and GRO -> kernel segmentation and receive batching remove per-packet syscall bottlenecks on Linux; test `iperf3 -c <host> -u --gsro`
- QUIC ECN and DPLPMTUD -> QUIC negotiates ECN and RFC 8899 MTU without ICMP; verify UDP 443 via `curl-impersonate --http3-only`
- QUIC handshake check -> `openssl s_client -quic -alpn h3 -connect <h>:443 -brief </dev/null` prints QUICv1, cipher, and verification
- Hybrid PQ split -> `X25519MLKEM768` (`1216B`) splits ClientHello; bisect `-groups X25519MLKEM768` vs `X25519` via `openssl s_client -brief`
- Transparent TLS proxy -> proxies block UDP 443, reject TLS 1.3 0-RTT, or re-sign certs (`openssl x509 -noout -issuer`)
- Happy Eyeballs v2 (RFC 8305) -> waits `50 ms` for `AAAA`, tries IPv6 ahead of IPv4, and masks IPv6 PMTUD stalls behind `250 ms` fallback
- Happy Eyeballs v3 (`draft-ietf-happy-happyeyeballs-v3`) -> uses `SVCB`/`HTTPS` to race HTTP/3 and ECH beside TCP, spotted via `time_connect`

## [04]-[MTU_AND_QOS]

Path MTU black holes stall bulk transfers while small pings and TLS handshakes pass:
- IPv4 on macOS -> `ping -D -s <size> -c 2 <host>`, unprivileged, `1472` data bytes filling `1500` MTU (20B IPv4, 8B ICMP)
- IPv6 on macOS -> `sudo -n ping6 -D -s <size> -c 2 <host>`, `1452` bytes filling `1500` MTU (40B IPv6, 8B ICMPv6); unprivileged fails `IPV6_DONTFRAG`
- Linux bisect -> `ping -M do -s <size> -c 2 <host>` and `tracepath -n <host>` reading per-hop `pmtu`
- Cross-host probe -> `sudo -n nping --icmp --df --data-length <size> -c 3 <host>`, or `iperf3 -c <host> --dont-fragment` for IPv4 PMTUD under load
- Upstream MTU black hole -> router MSS clamping fixes silent drops below gateway MTU in place of lowering host MTU (`networksetup -getMTU`)
- IPv6 extension drops -> public transit drops fragments and extension headers (RFC 9098); cap EDNS0 at `1232B` and QUIC Initial at `1200B`
- `interface_errors` deltas -> sample both link ends before and after load (`netstat -bn -I <if>` macOS; `ip -j -s link`, `ethtool -S <if>` Linux)
- Physical vs MTU counters -> input CRCs or runts signal cable, optic, or duplex mismatch against auto-negotiation; giants mark MTU mismatch
- Drop counters -> input drops indicate host CPU or ring pressure; output drops indicate egress congestion or QoS pressure, not cabling

DSCP and ECN markings work end to end only where transit routers preserve IP header bits:
- Marked UDP test -> `iperf3 -c <host> -u -b <rate> --dscp EF -J` compared against an unmarked run under identical load
- Linux ICMP TOS echo -> `fping -O 0xb8 --print-tos -c 5 <host>` on Linux alone; macOS rejects `IP_RECVTOS` with bogus TOS
- Wire-level check -> send `sudo -n nping --tcp -p 443 --tos 0xb8 -c 3 <host>` and inspect peer DSCP/ECN; use `references/capture.md` for dissection

## [05]-[DNS]

Encrypted transports, service-binding records, and local caching cut connection setup latency across every new flow:
- DoQ (RFC 9250) -> eliminates TCP head-of-line blocking and supports 0-RTT resumption over UDP 853
- DoH3 (RFC 8484 over HTTP/3 RFC 9114) -> runs QUIC DNS over UDP 443 where port 853 is filtered
- DDR (RFC 9462) -> auto-discovers encrypted endpoints on a local IP resolver via `q SVCB _dns.resolver.arpa @<resolver>`
- `HTTPS` / `SVCB` RR (type 65, RFC 9460) -> delivers `alpn="h3,h2"`, ECH keys, and IP hints (`q HTTPS <domain> @<resolver>`) without extra RTT

Local resolver architecture trades recursive control against managed Anycast caches:
- Unbound -> enable `prefetch`, `prefetch-key`, `serve-expired` (RFC 8767), `aggressive-nsec` (RFC 8198), and `qname-minimisation` for fast DNSSEC
- AdGuard Home -> enable `cache_optimistic` (RFC 8767 stale-while-revalidate) and forward upstream to local Unbound or DoQ/DoH3 resolvers
- NextDNS and Control D -> shift filtering and caching to global Anycast POPs, removing local daemon upkeep at the cost of WAN cache-hit RTT
- EDNS Client Subnet (ECS, RFC 7871) -> improves CDN locality for distant resolvers while sharing client prefix; test with `q --subnet=<prefix>`
- Secondary DNS trap -> setting public DNS as secondary DHCP resolver breaks filtering and `home.arpa`; HA requires a second local resolver
- Encrypted bypass -> browser DoH (UDP/TCP 443) and hardcoded IoT port 53 or 853 traffic bypass DHCP DNS unless enforced at the gateway

Measuring cache-hit, upstream, and transport latency isolates `slow_local_dns`, as `dscacheutil -statistics` fails on macOS 27:
- Cache-hit -> run `q --format=json <name> A @<resolver>` twice, reading the second `time` (nanoseconds) as pure cache latency
- Uncached upstream -> query a random uncached label (`<nonce>.<domain>`) against gateway, local recursive, ISP, and public resolvers
- Transport comparison -> compare `@quic://`, `@https://... --http3`, `@tls://`, and UDP; pass `--reuse-conn=false` for cold handshakes
- Resolver switch on macOS -> read `scutil --dns` and `networksetup -getdnsservers <svc>`, write `-setdnsservers <svc> <ip>...` (`Empty` for DHCP)
- Cache flush on macOS -> run `dscacheutil -flushcache` (unprivileged) and `sudo killall -HUP mDNSResponder` after each resolver write
- Linux DoT readback -> set `DNS=<ip>#<sni>` and `DNSOverTLS=yes` in `systemd-resolved`, verified via `resolvectl status` and `resolvectl query`
