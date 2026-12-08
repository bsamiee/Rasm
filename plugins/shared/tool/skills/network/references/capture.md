# [CAPTURE]

Packet capture with macOS process attribution, `tshark` dissection, TLS decryption, and protocol probes.

## [01]-[PROCESS_CAPTURE]

Nix `tshark` links upstream `libpcap` and drops Apple `pktap` headers, and Apple's `/usr/sbin/tcpdump` writes Darwin Process Info blocks into `pcapng`, which `tshark` dissects:

```bash
sudo -n /usr/sbin/tcpdump -i pktap,en0 -k -G 5 -W 1 -w <scratch>/<capture>.pcapng 2>/dev/null
tshark -r <scratch>/<capture>.pcapng -T fields \
  -e frame.darwin.process_info.pname -e frame.darwin.process_info.pid \
  -e frame.p2p_dir -e ip.dst -e ipv6.dst -e dns.qry.name \
  -e tls.handshake.extensions_server_name -e frame.darwin.flags.re -e frame.len 2>/dev/null
```

Fixed packet counts stream with no file:

```bash
sudo -n /usr/sbin/tcpdump -i pktap,en0 -k -c 200 -w - 2>/dev/null \
  | tshark -r - -T fields -e frame.darwin.process_info.pname -e frame.darwin.process_info.pid \
    -e frame.p2p_dir -e ip.dst -e ipv6.dst -e _ws.col.Protocol -e frame.len 2>/dev/null
```

Capture rules:
- `-Q 'proc=<name>'` or `-Q 'pid=<n>'` keeps one process's packets, `if`, `svc`, and `dir` filtering interface, service class, and direction
- `-i pktap,all` captures every interface, loopback and `utun` tunnels included
- `-G <secs> -W 1` stops capture after `<secs>` seconds with no timeout binary
- `tshark` writes a GLib `JSON Dictionary` notice to stderr, so `2>/dev/null` precedes any parse of its stdout
- Scratch captures and key logs go once dissection finishes

Darwin `pcapng` fields:
- `frame.darwin.process_info.pname` and `.pid` -> owning process name and PID, never `pktap.procname`
- `frame.p2p_dir` -> `0` outbound, `1` inbound
- `frame.darwin.flags.re` -> `1` on kernel-flagged retransmissions, `.nf` new flow, `.wk` wake packet
- `frame.darwin.flow_id` and `frame.darwin.sc` -> kernel flow identifier and QoS service class

## [02]-[DISSECTION]

`tshark` reads saved captures or live non-`pktap` interfaces:

| [INDEX] | [JOB]                 | [COMMAND]                                                                                     |
| :-----: | :-------------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | Throughput per second | `tshark -r <f> -q -z io,stat,1`                                                               |
|  [02]   | Top TCP conversations | `tshark -r <f> -q -z conv,tcp`                                                                |
|  [03]   | IPv4, IPv6 endpoints  | `tshark -r <f> -q -z endpoints,ip -z endpoints,ipv6`                                          |
|  [04]   | DNS query, rcode tree | `tshark -r <f> -q -z dns,tree`                                                                |
|  [05]   | Expert warnings       | `tshark -r <f> -q -z expert`                                                                  |
|  [06]   | Passive TCP RTT       | `tshark -r <f> -Y 'tcp.analysis.initial_rtt' -T fields -e ip.dst -e tcp.analysis.initial_rtt` |
|  [07]   | Retransmits, resets   | `tshark -r <f> -Y 'tcp.analysis.retransmission \|\| tcp.flags.reset == 1' -T fields ...`      |
|  [08]   | Failed DNS lookups    | `tshark -r <f> -Y 'dns.flags.rcode != 0' -T fields -e dns.qry.name -e dns.flags.rcode`        |
|  [09]   | QUIC, TLS handshakes  | `tshark -r <f> -Y 'quic \|\| tls.handshake.type == 1 \|\| tls.alert_message'`                 |
|  [10]   | Capture summary       | `capinfos -M -T <f>`                                                                          |

- `-T ek` emits NDJSON for `jq` or `duckdb`, `-T fields -E header=y -E separator=,` emits CSV, `-T json` emits full packet trees
- `editcap -A <start> -B <stop> <in> <out>` cuts a capture to a time window, `mergecap -w <out> <in>...` joins captures of one event
- TLS 1.3 decryption -> `SSLKEYLOGFILE=<keys.log>` (`q --tls-key-log-file`, `openssl -keylogfile`), read by `-o tls.keylog_file:<keys.log>`

## [03]-[PROBES]

Probes test one service on an owned host:

| [INDEX] | [PROBE]              | [COMMAND]                                                                 |
| :-----: | :------------------- | :------------------------------------------------------------------------ |
|  [01]   | Unprivileged TCP RTT | `nping --tcp-connect -p 443 -c 5 <host>`                                  |
|  [02]   | TLS with ALPN, SNI   | `ncat --ssl --ssl-servername <name> --ssl-alpn h2 <host> 443`             |
|  [03]   | Service versions     | `nmap -sV -Pn -p <ports> -oX - <host> \| yq -p xml -o json`               |
|  [04]   | TLS cipher suites    | `nmap -p 443 --script=ssl-enum-ciphers -oX - <host> \| yq -p xml -o json` |
