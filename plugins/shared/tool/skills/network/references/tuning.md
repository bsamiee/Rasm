# [TUNING]

Tuning covers gateway queues, host stacks, path MTU, resolvers, tailnet paths, and QoS marks, each section naming its reading, setting, and proof.

## [01]-[BUFFERBLOAT]

Loaded latency comes from the queue at the slowest link, on home links the gateway's WAN uplink:
- `bufferbloat` finding -> bottleneck queue, graded by `networkQuality` responsiveness bands (under 200 RPM Low, 200 to 800 Medium, over 800 High)
- Loaded latency (`lud_self_ul_h2_req_resp`) far above `base_rtt` in one direction -> queue in that direction, shaped first
- SQM -> CAKE, else `fq_codel`, shaping each direction at 85 to 95 percent of its idle rate, keeping the queue out of the modem
- Upload shaping comes before download shaping, as upstream queues fill faster on asymmetric links
- Gateway with no SQM (cellular FWA, cable combo) -> bridge or IP passthrough to a router running CAKE, IPv6 passthrough kept
- Gateway with no bridge mode in front of a router -> IPv4 double NAT, breaking UPnP and Tailscale direct paths
- Proof -> `networkQuality -s -c` and `network.py monitor` beside `iperf3 -c <host> -t 30 --bidir` load, before and after

## [02]-[HOST_STACK]

macOS autotunes socket buffers and congestion control, and its stack settings read through `sysctl`:

| [INDEX] | [KEY]                             | [MEANING]                                       |
| :-----: | :-------------------------------- | :---------------------------------------------- |
|  [01]   | `net.inet.tcp.ecn`                | Classic ECN negotiation, `1` enabled            |
|  [02]   | `net.inet.tcp.l4s`                | L4S on outgoing TCP, `0` off                    |
|  [03]   | `net.inet.tcp.accurate_ecn`       | AccECN feedback that L4S reads                  |
|  [04]   | `net.classq.fq_codel.enable_l4s`  | L4S marking in the interface queue              |
|  [05]   | `net.inet.tcp.autorcvbufmax`      | Receive buffer ceiling, bounds single-flow rate |
|  [06]   | `net.inet.tcp.path_mtu_discovery` | PMTUD on TCP, `1` enabled                       |
|  [07]   | `kern.ipc.maxsockbuf`             | Socket buffer ceiling over every protocol       |

- L4S trial -> `networkQuality -s -c -f h3,L4S` beside `-f h3,noL4S` on one path, forcing L4S with no `sysctl` write
- Keys `ecn_initiate_out` and `ecn_negotiate_in` are absent on current macOS, and guides naming them predate `net.inet.tcp.ecn`
- Single-flow throughput under parallel throughput on a high-RTT path -> buffer ceiling, `autorcvbufmax` read against bandwidth times RTT

Linux hosts read `sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_mtu_probing net.core.rmem_max net.core.wmem_max`:
- `net.core.default_qdisc=fq` with `net.ipv4.tcp_congestion_control=bbr` -> BBR paced by `fq`, once `tcp_bbr` loads
- `net.ipv4.tcp_mtu_probing=1` -> PLPMTUD recovers from black-holed ICMP on paths a tunnel shrinks
- `net.core.rmem_max`, `wmem_max`, and the third field of `tcp_rmem` and `tcp_wmem` -> raised to bandwidth times RTT on high-BDP links
- Proof -> `iperf3 -c <host> -J -t 30 -P 4` and `-R` before and after, with `retransmits` and `max_rtt` of each run

## [03]-[MTU]

Path MTU faults stall large transfers while pings and small requests pass, the sign of a tunnel, PPPoE, or cellular hop:
- macOS -> `ping -D -s <size> -c 2 <host>` and `sudo -n ping6 -D -s <size> -c 2 <host>` bisected, 1472 bytes filling 1500 on IPv4 and 1452 on IPv6
- Linux -> `ping -M do -s <size> -c 2 <host>`, and `tracepath -n <host>` printing `pmtu` per hop
- Raw probe -> `sudo -n nping --icmp --df --data-length <size> -c 3 <host>` where `ping` options differ across hosts
- Gateway answering `frag needed` with an MTU, and silent loss below that MTU -> black hole past the gateway, fixed by MSS clamping
- Interface MTU reads through `networksetup -getMTU <device>` and `ip -j link`, and a lowered host MTU hides a fault the router clamp fixes
- Tailscale interfaces run MTU 1280, and transfers through a peer stall where a path under 1280 plus WireGuard overhead drops packets

## [04]-[DNS]

Resolver latency adds to every new connection, and cached and uncached lookups take separate measurements:
- Cached -> `q --format=json <name> A @<resolver>` run twice, the second `time` in nanoseconds being cache latency
- Uncached -> a name no client queried (`<random>.<domain>`) against each resolver, gateway, ISP, and public DoH or DoQ
- Encrypted -> `q <name> A @https://<host>/dns-query --http3`, `@tls://<host>`, and `@quic://<host>` beside plain UDP on one resolver
- Gateway caches answering faster than public resolvers keep their place, and a public resolver replaces them where uncached time wins
- Resolver order on macOS reads through `scutil --dns`, Tailscale's split routes through `tailscale dns status --json`
- `dscacheutil -statistics` fails on current macOS, and `q` timing against each resolver measures cache behavior
- Change -> `networksetup -getdnsservers <service>` read back, `networksetup -setdnsservers <service> <ip>...` written (`Empty` restores DHCP)
- Flush -> `sudo dscacheutil -flushcache` and `sudo killall -HUP mDNSResponder` after each resolver change

## [05]-[TAILNET]

Tailscale peers reach each other directly over UDP or relay through DERP, and relayed paths add RTT and cap throughput:
- `tailscale status --json` peer with `Active` true and empty `CurAddr` -> relayed through the `Relay` region
- `tailscale ping <peer>` -> `via <ip>:<port>` direct, `via DERP(<region>)` relayed, the first pings relaying while NAT traversal runs
- `tailscale netcheck --format json` `MappingVariesByDestIP` true -> hard NAT, fixed by UPnP, NAT-PMP, PCP, or a forwarded UDP 41641
- `IPv6` true on both peers -> direct IPv6 bypasses CGNAT, restored by router IPv6 firewalls admitting the peer's UDP port
- `ExitNodeStatus` non-null -> internet traffic leaves through the exit node, and WAN tests rerun after `tailscale set --exit-node=`
- Linux exit nodes and subnet routers -> `ethtool -K <if> rx-udp-gro-forwarding on rx-gro-list off`, read back through `ethtool -k <if>`
- Proof -> `iperf3 -c <peer tailnet ip> -J -t 20` and `tailscale ping -c 10 <peer>` before and after

## [06]-[QOS]

DSCP and ECN marks reach the far end only where every hop keeps them:
- `iperf3 -c <host> -u -b <rate> --dscp EF -J` measures jitter and loss of a marked UDP flow against an unmarked run
- `sudo -n nping --tcp -p 443 --tos 0xb8 -c 3 <host>` sends EF-marked SYNs, and `tshark` on the far host reads `ip.dsfield.dscp`
