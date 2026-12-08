# [CAPTURE]

Packet capture with macOS process attribution, TCP and ECN wire forensics, TLS 1.3 and QUIC decryption, control-plane inspection, and active probes.

## [01]-[PKTAP_CAPTURE]

Non-Apple `tshark` builds link upstream `libpcap` and drop Apple `pktap` headers, so macOS captures run through Apple `/usr/sbin/tcpdump`, which writes Darwin Process Info blocks into `pcapng` for `tshark` dissection:

```bash
sudo -n /usr/sbin/tcpdump -i pktap,<device> -G <secs> -W 1 -w <scratch>/<capture>.pcapng
tshark --log-level warning -n -r <scratch>/<capture>.pcapng -T fields \
  -e frame.darwin.process_info.pname -e frame.darwin.process_info.epname -e frame.darwin.process_info.pid \
  -e frame.p2p_dir -e ip.dst -e ipv6.dst -e dns.qry.name -e tls.handshake.extensions_server_name \
  -e frame.darwin.flags.re -e frame.darwin.drop.reason -e frame.len
```

Rolling ring buffers isolate intermittent stalls without filling disk:

```bash
# macOS pktap ring buffer (decimal MB per file, overwrites oldest until SIGINT)
sudo -n /usr/sbin/tcpdump -i pktap,<device> -C 50 -W 5 -w <scratch>/ring.pcapng

# Linux or non-pktap dumpcap ring buffer (KiB per file)
tshark --log-level warning -i <device> -b filesize:51200 -b files:5 -w <scratch>/ring.pcapng

# Streaming fixed packet count with no scratch file
sudo -n /usr/sbin/tcpdump -i pktap,<device> -c 200 -w - \
  | tshark --log-level warning -n -r - -T fields -e frame.darwin.process_info.pname -e frame.darwin.process_info.pid \
    -e frame.p2p_dir -e ip.dst -e ipv6.dst -e _ws.col.Protocol -e frame.len
```

Capture and metadata rules:
- `-i pktap,all` captures every macOS interface, loopback and `utun` tunnels included; `-i pktap,<device>` writes Darwin `pcapng` without `-k`
- `-Q '<expr>'` filters `pktap` metadata in kernel with boolean operators over `proc`, `pid`, `eproc`, `epid`, `if`, `svc`, `dir`, and `dlt`
- `-G <secs> -W 1` stops Apple `tcpdump` after one slice with exit 0; `-G` with `-W` above 1 needs a `strftime` token in `-w`
- `-C <MB> -W <n>` runs a rolling decimal-MB ring buffer until `SIGINT`, overwriting the oldest file
- `tshark --log-level warning` silences GLib `JSON Dictionary` notices while preserving filter errors; `-n` disables DNS lookup stalls
- Capture buffers use KiB in `tcpdump -B 4096` (4 MiB) and MiB in `tshark -B 4`; `-s 0` keeps full frames, and stderr confirms zero kernel drops
- Linux capture-only NICs disable offloads (`sudo ethtool -K <if> gro off lro off tso off gso off rx off tx off`) so super-frames keep wire boundaries
- `-T json --no-duplicate-keys --json-compact` prevents key overwrites, `-T ek` emits NDJSON, and `-j`/`-J <proto>` prunes layers
- `capinfos -T -c -u -x -y -o <f>` summarizes packets, duration, rates, and time order (`-T -m` CSV); `reordercap <in> <out>` fixes `False` order
- `editcap -A <start> -B <stop> <in> <out>` slices a window, `-s <bytes>` strips packet bodies, `-d` drops duplicates, `-c`/`-i` splits large files
- `mergecap -w <out> <in>...` joins multi-host captures, and `tshark --log-level warning -r <in> -Y '<expr>' -w <out>` writes a filtered slice
- Scratch captures and TLS key logs go once dissection finishes

Darwin `pcapng` fields:
- `frame.darwin.process_info.pname` and `.pid` -> owning process name and PID, never `pktap.procname`
- `frame.darwin.process_info.epname` and `.epid` -> effective client behind broker daemons (`nsurlsessiond`, `mDNSResponder`)
- `frame.p2p_dir` -> `0` outbound, `1` inbound
- `frame.darwin.flags.re` -> `1` on kernel retransmits, `.nf` new flow, `.wk` wake, `.ka` keep-alive, `.ch` Nexus channel, `.so` BSD socket
- `frame.darwin.flow_id` and `frame.darwin.sc` -> kernel flow identifier and QoS service class
- `frame.darwin.drop.reason`, `.component`, and `.func` -> kernel packet drop cause and subsystem

## [02]-[TCP_AND_ECN]

Wire analysis distinguishes packet loss, delay spikes, reordering, and receiver bottlenecks before tuning stacks or queues:

| [INDEX] | [FILTER]                                                                                   | [DIAGNOSIS]                                |
| :-----: | :----------------------------------------------------------------------------------------- | :----------------------------------------- |
|  [01]   | `tcp.analysis.fast_retransmission`                                                         | Single drop via 3 dup-ACKs, path alive     |
|  [02]   | `tcp.analysis.spurious_retransmission`                                                     | Delay spike (AWDL or queue), ACK arrived   |
|  [03]   | `tcp.analysis.retransmission && tcp.analysis.rto && !tcp.analysis.spurious_retransmission` | RTO timeout from burst or tail loss        |
|  [04]   | `tcp.analysis.out_of_order`                                                                | ECMP or Wi-Fi block-ACK reordering         |
|  [05]   | `tcp.analysis.zero_window`                                                                 | Receiver app stall, not link loss          |
|  [06]   | `tcp.analysis.window_full`                                                                 | Advertised window full, BDP or scale cap   |
|  [07]   | `tcp.flags.reset == 1`                                                                     | Abrupt connection reset or middlebox RST   |
|  [08]   | `tcp.flags.syn == 1`                                                                       | MSS, scale, SACK, ECE, CWR, AccECN         |
|  [09]   | `ip.dsfield.ecn > 0 \|\| ipv6.tclass.ecn > 0`                                              | ECN: 1 ECT(1) L4S, 2 ECT(0), 3 CE          |
|  [10]   | `(icmp.type == 3 && icmp.code == 4) \|\| icmpv6.type == 2`                                 | PMTUD (icmp.mtu, icmpv6.mtu), none on drop |

- Bare `ip.dsfield.ecn` matches zero-valued headers, so ECN filters compare `> 0`; `ip.dsfield.dscp` and `ipv6.tclass.dscp` verify DSCP survival
- SYN fields read `tcp.options.mss_val`, `tcp.options.wscale.shift`, `tcp.flags.ece`, `tcp.flags.cwr`, and `tcp.flags.ae`
- SACK negotiation filters via `-Y 'tcp.options.sack_perm'` or `'tcp.options.sack_perm.absent'` (protocol node prints empty under `-e`)
- Initial SYN stalls and cadence filter `tcp.flags.syn == 1 && tcp.flags.ack == 0` with `-e frame.time_delta_displayed`
- Per-packet latency and inflight fields read `tcp.analysis.initial_rtt`, `tcp.analysis.ack_rtt`, `tcp.analysis.bytes_in_flight`, `tcp.analysis.rto`

Per-second TCP RTT and retransmit series (`tshark` has no `-z rtt` tap):

```bash
tshark --log-level warning -n -r <f> -q -z 'io,stat,1,AVG(tcp.analysis.ack_rtt)tcp.analysis.ack_rtt,MAX(tcp.analysis.ack_rtt)tcp.analysis.ack_rtt,COUNT(tcp.analysis.retransmission)tcp.analysis.retransmission'
```

Summary taps profile flows without scanning raw packets:

| [INDEX] | [JOB]                  | [COMMAND]                                            |
| :-----: | :--------------------- | :--------------------------------------------------- |
|  [01]   | Protocol mix           | `tshark -r <f> -q -z io,phs`                         |
|  [02]   | Top TCP conversations  | `tshark -r <f> -q -z conv,tcp`                       |
|  [03]   | IPv4, IPv6 endpoints   | `tshark -r <f> -q -z endpoints,ip -z endpoints,ipv6` |
|  [04]   | Expert warnings        | `tshark -r <f> -q -z expert`                         |
|  [05]   | DNS query, RTT stats   | `tshark -r <f> -q -z dns,tree -z dns_qr,tree`        |
|  [06]   | HTTP, HTTP/2 breakdown | `tshark -r <f> -q -z http,tree -z http2,tree`        |
|  [07]   | ICMP, ICMPv6 RTT       | `tshark -r <f> -q -z icmp,srt -z icmpv6,srt`         |

## [03]-[TLS_AND_QUIC]

TLS 1.3 and QUIC encrypt handshake extensions and transport frames, so deep inspection pairs a capture with an NSS key log file:

```bash
SSLKEYLOGFILE=<scratch>/keys.log curl-impersonate -s --http3-only -o /dev/null <url>
tshark --log-level warning -n -r <scratch>/<capture>.pcapng -o tls.keylog_file:<scratch>/keys.log -Y 'http3 || quic.cc.error_code' \
  -T fields -e frame.time_relative -e quic.dcid -e quic.frame_type -e http3.headers.status \
  -e quic.ack.gap -e quic.ack.ecn_ce_count -e quic.cc.error_code -e quic.cc.reason_phrase
```

- Key log writers -> `SSLKEYLOGFILE=<path>` (`curl-impersonate`, Chromium), `q --tls-key-log-file=<path>`, `openssl s_client -keylogfile <path>`
- Decrypted streams -> `-o tls.keylog_file:<keys> -q -z follow,tls|quic,ascii,<stream>` or `follow,http2|http3,ascii,<stream>,<substream>`
- Decrypted HTTP/2 and HTTP/3 -> `http2.headers.status`, `http2.time`, `http3.headers.status`, `http3.time`, `http3.frame_type`
- Decrypted QUIC loss and ECN -> `quic.ack.gap` (missing ranges), `quic.ack.ect0_count`, `quic.ack.ect1_count`, and `quic.ack.ecn_ce_count`
- Unencrypted QUIC clues -> `quic.spin_bit`, `quic.long.packet_type` (`0` Initial, `2` Handshake, `3` Retry), `quic.dcid`, `quic.path_challenge.data`
- Unencrypted TLS ClientHello -> `tls.handshake.type == 1` (`tls.handshake.extensions_server_name`, `tls.handshake.ja4`) and `tls.alert_message`
- Unencrypted TLS ServerHello -> `tls.handshake.type == 2` (`tls.handshake.ciphersuite`) and `type == 11` (`x509ce.dNSName` on TLS 1.2)

## [04]-[CONTROL_AND_AIR]

Control-plane chatter and RF retries degrade links even when TCP flows stay clean:
- DHCP churn -> `dhcp.option.dhcp` and `dhcpv6.msgtype` catch lease renewal loops and rogue servers
- IPv6 neighbor storms -> `icmpv6.type in {133..136}` exposes RS, RA, NS, and NA bursts or competing routers
- ARP conflicts -> `arp.duplicate-address-detected`, gratuitous `arp.src.proto_ipv4 == arp.dst.proto_ipv4`, and `arp.opcode` for unanswered bursts
- Gateway ARP mismatch -> `arp.src.proto_ipv4 == <gw> && arp.src.hw_mac != <gw_mac>` flags gateway impersonation on wire
- Multicast and DNS faults -> `mdns` counts chatter; `dns.flags.rcode != 0` and `dns.time` flag faults (`port 53` misses DoH, DoT, and DoQ)
- Apple Silicon 802.11 capture -> raw `tcpdump -I` drops association and captures zero frames under DriverKit Wi-Fi
- Over-the-air radiotap source -> Wireless Diagnostics `Sniffer` (`/var/tmp/airportSniffer*.cap`, disassociates active Wi-Fi) or an external adapter
- Radiotap fields -> `wlan.fc.retry == 1`, `wlan.fc.type_subtype`, `wlan_radio.signal_dbm`, `wlan_radio.data_rate`, `radiotap.mcs.index`
- Wi-Fi 6 and 7 radiotap -> `radiotap.he.data_3.data_mcs`, `radiotap.he.data_5.gi`, `radiotap.eht.user_info.mcs`, `radiotap.eht.data_0.gi`

## [05]-[SYNTHETIC_PROBES]

Synthetic probes isolate ECMP hop loss, transport stall timing, and service response on owned hosts and diagnostic endpoints:

| [INDEX] | [TASK]                       | [COMMAND]                                                                                            |
| :-----: | :--------------------------- | :--------------------------------------------------------------------------------------------------- |
|  [01]   | ECMP-pinned UDP hop trace    | `sudo -n trip -c /dev/null -m json -p udp -R dublin -C 5 <host>`                                     |
|  [02]   | Paced unprivileged TCP RTT   | `nping --tcp-connect -p <port> -c 5 --delay 200ms <host>`                                            |
|  [03]   | TLS connect probe            | `ncat -v --send-only --ssl --ssl-verify --ssl-servername <name> --ssl-alpn h2 <host> 443 </dev/null` |
|  [04]   | Owned-host service versions  | `nmap -sV -Pn -p <ports> -oX - <host> \| yq -p xml -o json`                                          |
|  [05]   | Owned-host TLS cipher suites | `nmap -p 443 --script=ssl-enum-ciphers -oX - <host> \| yq -p xml -o json`                            |

- Classic UDP traceroute hashes consecutive TTL probes across different ECMP routers and fabricates hop loss; `-R dublin` or `-R paris` pins one flow
- When `~/.config/trippy/trippy.toml` sets `unprivileged = true`, Paris and Dublin fail; override with `-c /dev/null` under `sudo -n`
- Pair active `iperf3 --json-stream` or `oha` load runs with a simultaneous `pktap` capture to tie interval drops to exact wire events
- `oha --disable-keepalive` isolates fresh TCP and TLS handshakes on HTTP/1.1 alone, as HTTP/2 rejects it

## [06]-[LINUX_KERNEL_TRACING]

Linux hosts trace silent kernel drops and firewall verdicts without capturing packet files:
- `pwru` -> `sudo pwru --filter-track-skb --output-json '<pcap-filter>'` prints `kfree_skb` functions and `SKB_DROP_REASON_*` for silent drops
- `pwru` scope -> `--filter-netns`, `--filter-trace-tc`, and `--filter-trace-xdp` follow packets across namespaces, tc hooks, and XDP
- `nft monitor trace` -> add a narrow temporary `meta nftrace set 1` rule, watch live table and chain verdicts, then delete the rule by handle
- Kernel TCP and drop probes -> BCC or `bpftrace` `tcpretrans` (PID and `TLP` or `RTO` cause), `tcpdrop` (stack trace), and `dropwatch -l kas`
