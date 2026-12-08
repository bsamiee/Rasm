---
name: network
description: "Use when measuring, tuning, or organizing networks on macOS and Linux, covering WAN, LAN, Wi-Fi, DNS, TLS, HTTP/3, and tailnet bottlenecks, settings tuning with before-and-after proof, device and IP inventory, and exposure reads"
argument-hint: "[diagnose|tune|monitor|wifi|lan|audit|capture] [target]"
---

# [TOOL_NETWORK]

Arguments `$ARGUMENTS` name a mode (`diagnose` by default, or `tune`, `monitor`, `wifi`, `lan`, `audit`, `capture`) and a target (host, IP, URL, CIDR, interface, or tailnet peer) in any order, each told by its form.

Modes and finding layers send your next call to Read one reference, read again after a compaction:
- Mode `wifi`, or layer `wifi` -> `references/wifi.md`
- Mode `tune`, or layers `wan`, `stack`, `dns`, `interface`, and codes `tailscale_derp_relay`, `tailscale_exit_node_active` -> `references/tuning.md`
- Modes `lan` and `audit`, or layers `lan`, `host_security`, and codes `tailscale_funnel_exposed`, `tailscale_ssh_enabled` -> `references/lan.md`
- Mode `capture`, or retransmits, resets, handshake failures, and traffic no process accounts for -> `references/capture.md`

[REFERENCES]:
- [01]-[WIFI](references/wifi.md): Wi-Fi telemetry, AWDL blackouts, and channel and band placement
- [02]-[TUNING](references/tuning.md): Bufferbloat, host stack, MTU, DNS, tailnet path, and QoS tuning
- [03]-[LAN](references/lan.md): Device inventory, addressing, VLAN segments, and exposure reads
- [04]-[CAPTURE](references/capture.md): Packet capture with process attribution, dissection, and protocol probes

[SCRIPTS]:
- [01]-[NETWORK](scripts/network.py): Layer triage, latency monitoring, posture audit, Wi-Fi merge, and LAN inventory as JSON findings
- [02]-[WIFI](scripts/wifi.swift): Unredacted CoreWLAN radio, coexistence, interface, and spectrum state as JSON

## [01]-[SEQUENCE]

Modes run one loop, read-only until step 5 changes one setting:
1. Baseline: `network.py diagnose --speed --save <before>.json`, as speed tests run after latency probes and never skew them
2. Route: each finding's `layer` and `code` choose the reference above, and its `action` names the first fix to test
3. Isolate: direct tools of [03] on the failing layer, one reading deciding each next step
4. Monitor: `network.py monitor --duration <s> --targets <host>... --out <before>.ndjson`, repeated with identical arguments after the change
5. Change: one setting under [05]
6. Prove: `network.py diagnose --speed --baseline <before>.json`, its `comparison` naming `deltas`, `resolved_findings`, and `new_findings`

Linux hosts take direct reads in place of `network.py`: `ip -j route`, `ip -j -s link`, `ip -j neigh`, `ss -tin`, and `resolvectl status`.

## [02]-[SCRIPTS]

`network.py` prints one JSON object per run with `findings` rows of `layer`, `severity`, `code`, `summary`, `evidence`, and `action`, and its output, read whole in one Read, answers every question its subcommand covers:

```bash
uv run --locked --script scripts/network.py diagnose [--speed] [--family-split] [--targets <host>...] [--save <f>] [--baseline <f>]
uv run --locked --script scripts/network.py monitor [--duration <s>] [--interval-ms <ms>] [--targets <host>...] [--wifi] [--out <f>]
uv run --locked --script scripts/network.py audit [--dns-domain <name>] [--interface <if>]
```

- `diagnose` reads routes, interfaces, lease, service order, resolvers, `sysctl` keys, Wi-Fi, Tailscale, and `fping` per family in parallel
- `diagnose --family-split` runs `cfspeedtest` over IPv4 and IPv6 in turn, sizing a CGNAT or 464XLAT penalty
- `monitor` reports min, p50, avg, p95, p99, max, jitter, and loss per target, `bursts` of consecutive spikes, and `periodicity` of repeating spikes
- `monitor --wifi` samples `wifi.swift --no-scan` and `wdutil` beside the pings, tying each burst to radio state
- `monitor --out` writes NDJSON events with a closing summary record, the before and after files of one change compared by percentile
- `audit` reads stack tuning, IPv4 and IPv6 parity, cached and uncached DNS against local and direct resolvers, Tailscale, firewall, and listeners
- Blocks a tool refused (`sudo -n` without a rule, a missing interface) hold an `error` field in place of data, the rest of the report intact
- Speed tests and `monitor` runs never overlap each other or another load on the link, as each skews the other

## [03]-[ROUTING]

Each job takes one tool with structured output:

| [INDEX] | [JOB]                     | [COMMAND]                                                                         |
| :-----: | :------------------------ | :-------------------------------------------------------------------------------- |
|  [01]   | Parallel ICMP latency     | `fping -J -c 20 -p 100 <gateway> 1.1.1.1 2606:4700:4700::1111`                    |
|  [02]   | Per-hop path and jitter   | `trip -m json -C 5 <host>`                                                        |
|  [03]   | WAN speed and RPM         | `networkQuality -s -c -M 20`                                                      |
|  [04]   | IPv4 vs IPv6 throughput   | `cfspeedtest -o json --ipv4 -n 3 -m 10m`, then `--ipv6`                           |
|  [05]   | Point-to-point TCP, UDP   | `iperf3 -c <host> -J -P 4`                                                        |
|  [06]   | DNS records and DNSSEC    | `q --format=json -d --ede <name> A AAAA @<server>`                                |
|  [07]   | HTTP phase timing, HTTP/3 | `curl_chrome146 -s -o /dev/null -w '%{json}' <url>`                               |
|  [08]   | HTTP headers, redirects   | `xh --print=hHm --check-status <url>`                                             |
|  [09]   | HTTP load by version      | `oha --no-tui --output-format json -n 100 -c 10 -q 20 --latency-correction <url>` |
|  [10]   | TLS chain, ALPN, OCSP     | `openssl s_client -connect <h>:443 -servername <h> -brief </dev/null`             |
|  [11]   | Process bandwidth         | `nettop -P -L 2 -s 2 -x -J bytes_in,bytes_out`                                    |
|  [12]   | Tailnet peer path         | `tailscale ping -c 3 <peer>`                                                      |

## [04]-[TOOLS]

Flags and traps at installed releases:

### [04.1]-[LATENCY_AND_PATH]

- `fping` mixes IPv4 and IPv6 targets in one unprivileged call, `-J` emitting NDJSON (`resp` per reply, `summary` per host) with `-c`, `-C`, or `-l`
- `fping -o` prints accumulated outage time, `-b <bytes>` varies payload, `-D` timestamps each reply
- `trip` reads `~/.config/trippy/trippy.toml` (`unprivileged = true`), `-m json` printing `hops` of `hosts`, `loss_pct`, `avg`, `jitter`, `nat`
- `trip -p tcp -P 443` or `-p udp` traces past ICMP-filtered hops, `-4` and `-6` split families, `-e` decodes MPLS extensions
- `trip -z` resolves AS numbers and refuses the default `system` resolver, so it takes `-r cloudflare`, `google`, or `resolv`

### [04.2]-[THROUGHPUT]

- `networkQuality -s` measures download and upload in turn, `-M <secs>` caps runtime, `-I <device>` binds Wi-Fi or Ethernet
- `networkQuality -f h1|h2|h3,L4S|noL4S` forces protocol and L4S, `-S <port>` serves a LAN test another Mac runs with `-B`
- `networkQuality -c` JSON holds `dl_throughput`, `ul_throughput`, `base_rtt`, `dl_responsiveness`, `ul_responsiveness`, and `lud_self_ul_h2_req_resp`
- `cfspeedtest -o json` silences progress text, `--download-only` and `--upload-only` halve runtime
- `iperf3` servers run as `ssh <host> 'iperf3 -s -1'` for one test, `-R` reverses direction, `--bidir` loads both ways
- `iperf3 -u -b <rate>` measures UDP jitter and loss, `-O <secs>` omits slow-start seconds, `--json-stream` emits NDJSON per interval

### [04.3]-[DNS_TLS_HTTP]

- `q` takes `@<ip>`, `@tcp://`, `@tls://`, `@https://` (`--http2`, `--http3`), and `@quic://` servers, and `-f json` reports `time` in nanoseconds
- `q` long options take `=` (`--format=json`), and reverse lookups name `PTR` (`q -x PTR <ip>`), as bare `-x` queries every default type
- `q -n` queries NSID, `--subnet` sets ECS, `-w` resolves ASN, `-R` resolves PTR of answer addresses
- `openssl s_client -brief` prints protocol, cipher, peer cert, ALPN, verification, and TLS 1.3 key group (`X25519MLKEM768`)
- `openssl s_client -ocsp_check_leaf` checks stapled OCSP, `-verify_return_error` exits nonzero on chain failure, `-quic -alpn h3` handshakes QUIC
- `openssl s_client -showcerts </dev/null` piped to `openssl x509 -noout -dates -ext subjectAltName` reads expiry and names
- `curl_chrome146 -w '%{json}'` prints `time_namelookup`, `time_connect`, `time_appconnect`, `time_starttransfer`, and `http_version`
- `curl_chrome146 --http3-only` proves UDP 443 QUIC reachability end to end
- `xh --print=m` reports elapsed time and remote address, `--follow --all --history-print=hH` prints every redirect hop
- `xh --resolve <host:ip>` pins an origin, `--interface <if>` binds an interface, `--check-status` exits 4 on 4xx and 5 on 5xx
- `oha --http-version 1.1|2|3` and `--connect-to` compare stacks and edge IPs, `--disable-keepalive` with `--no-pre-lookup` times fresh handshakes
- `oha -q <qps> --latency-correction` prevents coordinated omission, JSON holding `latencyPercentiles`, `firstBytePercentiles`, `errorDistribution`

### [04.4]-[HOST_AND_TAILNET]

- `nettop -x -J bytes_in,bytes_out` prints cumulative CSV per sample, live rate being sample 2 minus sample 1
- `lsof -nP -i` maps PIDs to sockets on macOS, `ss -tin` prints per-socket RTT, cwnd, and retransmits on Linux
- `tailscale netcheck --format json` writes warnings to stderr, so `2>/dev/null` precedes `jq`
- `tailscale ping` stops at a direct path by default, `--until-direct=false -c <n>` measuring steady RTT

## [05]-[CHANGES]

Network changes follow scope, readback, and isolation rules:
- Scope: probes and changes reach owned machines, tailnet nodes, and the home gateway alone, never neighbor networks or external hosts
- Readback: every setting reads before its write (`networksetup -get*`, `sysctl`, `defaults read`, `tailscale get --json`, router export)
- Isolation: one change per round, radios or daemons settled before the after reading, as a measurement during reconvergence lies
- Regression: a change raising RTT, jitter, or loss, or dropping a LAN client, rolls back at once to its readback value
- Persistence: settings proven live move into machine configuration, as `sysctl -w`, `defaults write`, and router toggles revert on restart or update
- Credentials: router and service passwords stay out of files, logs, and reports

## [06]-[REPORT]

```text
network <mode> <target>
  interface: <device> <media> <ip4> <ip6> gw=<gateway> mtu=<n> vpn=<none|tailscale-direct|tailscale-derp|exit-node>
  lan: rtt=<p50/p95/max ms> loss=<pct> [wifi=<band ch/width rssi/noise cca mcs/nss>]
  wan: v4=<p50/p95 ms> v6=<p50/p95 ms> loss=<pct>
  speed: dl=<mbps> ul=<mbps> dl_rpm=<n> ul_rpm=<n>
  dns: cached=<ms> uncached=<ms> direct=<ms>
  findings: <code> <severity> ...
  cause: <layer and evidence> | unproven
  changes: <setting before -> after> | none
  delta: <metric before -> after> | read-only
```
