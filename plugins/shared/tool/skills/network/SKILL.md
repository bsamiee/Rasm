---
name: network
description: "Use when diagnosing, tuning, benchmarking, or organizing macOS and Linux networks, covering WAN, LAN, Wi-Fi 6E and 7, DNS, TLS, HTTP/3, bufferbloat, Tailscale, VPS and router firewalls, VMs and containers, observability, packet capture, and exposure audits"
argument-hint: "[diagnose|tune|monitor|wifi|lan|tailscale|remote|vm|bench|audit|capture] [target]"
---

# [TOOL_NETWORK]

Arguments `$ARGUMENTS` select a mode (`diagnose` by default, or `tune`, `monitor`, `wifi`, `lan`, `tailscale`, `remote`, `vm`, `bench`, `audit`, `capture`) and a target (host, IP, URL, CIDR, interface, SSH host, or tailnet peer) in any order, each identified by form.

Modes and `network.py` finding layers send your next call to Read one reference, read again after a compaction:
- Mode `wifi`, layer `wifi`, or wireless `gateway_jitter_or_loss` -> `references/wifi.md`
- Mode `tune`, layers `wan`, `stack`, `dns`, or wired `link` (`gateway_jitter_or_loss`, `interface_errors`) -> `references/tuning.md`
- Modes `lan` and `audit`, or layers `lan` and `host_security` -> `references/lan.md`
- Mode `tailscale`, or layer `tailscale` (`tailscale_*` codes) -> `references/tailscale.md`
- Mode `remote`, layer `linux` (`linux_*` codes), VPS `nftables`, WireGuard, edge proxies, or router OS setup -> `references/edge-and-vps.md`
- Mode `vm`, virtual NICs, Parallels, `vmnet`, Docker, Podman, Cilium, or nested container MTU -> `references/virtual-and-containers.md`
- Modes `monitor` and `bench`, `hyperfine` A/B tests, DuckDB telemetry SQL, drift timers, or monitoring stacks -> `references/observability.md`
- Mode `capture`, `gateway_mac_changed`, unexplained `host` (`local_bandwidth_consumer`), resets, drops, or stalls -> `references/capture.md`

[REFERENCES]:
- [01]-[WIFI](references/wifi.md): Wi-Fi 6E and 7 RF tuning, telemetry, 6 GHz power, DFS, multi-AP cells, and coexistence
- [02]-[TUNING](references/tuning.md): Bufferbloat SQM, L4S, WAN handoff, macOS and Linux stacks, MTU, QoS, and DNS
- [03]-[LAN](references/lan.md): Dual-stack IPv4 and IPv6 addressing, 802.1Q VLANs, device identity, switching, and exposure
- [04]-[TAILSCALE](references/tailscale.md): Direct UDP paths, Peer Relays, Linux UDP GRO, routing, transfers, and Grants
- [05]-[EDGE_AND_VPS](references/edge-and-vps.md): Linux VPS `nftables`, PBR, kernel WireGuard, edge proxies, router stacks, remote audits
- [06]-[VIRTUAL_AND_CONTAINERS](references/virtual-and-containers.md): VM modes, virtual NICs, macOS runtimes, container firewalls, nested MTU
- [07]-[OBSERVABILITY](references/observability.md): `hyperfine` A/B sweeps, USE triage, DuckDB telemetry SQL, drift jobs, monitoring stack
- [08]-[CAPTURE](references/capture.md): Darwin `pktap` capture, TCP and ECN forensics, TLS and QUIC decryption, Linux eBPF tracing

[SCRIPTS]:
- [01]-[NETWORK](scripts/network.py): Layer triage, Wi-Fi merge, streaming monitor, audit, LAN inventory, tailnet, and remote Linux check
- [02]-[WIFI](scripts/wifi.js): Unredacted CoreWLAN radio, 802.11 IEs, coexistence, spectrum, and `--watch` NDJSON via JXA

## [01]-[SEQUENCE]

Investigations run read-only until step 6 writes one setting:
1. Baseline: run `network.py diagnose --save <before>.json` (or `remote <ssh-host>` for Linux), adding `--speed` for WAN or throughput work
2. Local load: pause any bulk transfer flagged by `local_bandwidth_consumer` (`nettop`) before attributing latency or loss to the network
3. Route: open the reference matching each finding `code` (or `$ARGUMENTS` mode) before deciding any change
4. Isolate: run one isolating command per failing layer, confirming one suspected cause explains every observed symptom before editing
5. Monitor: run `network.py monitor --duration <s> --out <before>.ndjson` (`--wifi` wireless, `--duration 0` intermittent), rerun after changing
6. Change: apply one setting per round with readback and rollback ready; stop read-only if baseline or rollback is unobservable
7. Prove: rerun `diagnose --baseline <before>.json` (with `--speed` for WAN) or `lan --baseline <before>.json`, confirming `deltas` and fixes

Linux hosts replace `network.py` baseline reads with `ip -j route`, `ip -j -s link`, `ip -j neigh`, `tc -j -s qdisc show`, `ss -tinm`, `nstat -az`, `/proc/net/softnet_stat`, and `resolvectl status`.

Cumulative interface errors require a delta to prove active faults, and ICMP timeouts need TCP checks where firewalls drop ICMP.

## [02]-[SCRIPTS]

`network.py` emits one JSON object per subcommand with `findings` rows (`layer`, `severity`, `code`, `summary`, `evidence`, `action`), read whole in one Read:

```bash
uv run --locked --script scripts/network.py diagnose [--speed] [--family-split] [--count <n>] [--targets <host>...] [--interface <if>] [--save <f>] [--baseline <f>]
uv run --locked --script scripts/network.py wifi [--scan active|cached|none] [--interface <if>]
uv run --locked --script scripts/network.py monitor [--duration <s>] [--interval-ms <ms>] [--targets <host>...] [--wifi] [--out <f>]
uv run --locked --script scripts/network.py audit [--dns-domain <name>] [--interface <if>]
uv run --locked --script scripts/network.py lan [--active] [--no-dns] [--interface <if>] [--save <f>] [--baseline <f>]
uv run --locked --script scripts/network.py tailscale [--probe] [--peers <peer>...] [--api]
uv run --locked --script scripts/network.py remote <ssh-host>
```

Cross-subcommand rules:
- `diagnose` collects routes, lease, IPv6 RA, service order, DNS, `sysctl`, Wi-Fi, Tailscale, `fping`, and `nettop` in parallel before speed tests
- `--baseline` and `--out` validate before probing starts (exit `1` on error); missing default routes fail instructing `--interface <name>`
- Refused privileged calls (`sudo -n`) or absent subsystems emit an `error` field inside their block while leaving other blocks intact
- `monitor --out` appends and flushes each NDJSON sample live and writes a final summary record; `--duration 0` streams until `SIGINT` or `SIGTERM`
- Speed runs, `monitor`, and active Wi-Fi scans (`--scan active`) never overlap, as each distorts the others

## [03]-[ISOLATION]

Each finding or symptom maps to one isolating command and deciding reading:

| [INDEX] | [FINDING]                    | [COMMAND]                                                            | [READING]                      |
| :-----: | :--------------------------- | :------------------------------------------------------------------- | :----------------------------- |
|  [01]   | `gateway_jitter_or_loss`     | `fping -J -c 50 -p 100 <gw> 1.1.1.1 2606:4700:4700::1111`            | Gateway vs WAN-only spikes     |
|  [02]   | `wifi_*`, `awdl_*`           | `network.py wifi --scan cached`                                      | `overlapSeverity`, CCA, `roam` |
|  [03]   | `ipv4_v6_gap`, WAN loss      | `trip -m json -4 -p tcp -P 443 -r cloudflare -z -C 5 <h>`, `-6`      | First hop `loss_pct`, jitter   |
|  [04]   | `bufferbloat`, `stack` layer | `networkQuality -s -c -M 20 -f h3,L4S`, then `-f h3,noL4S`           | RPM bands, `other.ecn_values`  |
|  [05]   | `ipv4_throughput_penalty`    | `cfspeedtest -o json --ipv4 -n 3 -m 10m`, then `--ipv6`              | Family DL/UL, `avg_latency_ms` |
|  [06]   | Point-to-point or BDP cap    | `iperf3 -c <host> -J -P 4` vs `-P 1` (`-R` DL, `-u -b <rate>`)       | Single vs parallel, retransmit |
|  [07]   | `slow_local_dns`, DNS errors | `q --format=json -d <name> A AAAA HTTPS @<server>`                   | `time` (ns), `rcode`, EDE      |
|  [08]   | Slow page or API TTFB        | `curl-impersonate -s -o /dev/null -w '%{json}' <url>`                | DNS, connect, TLS, TTFB phases |
|  [09]   | Redirects or origin headers  | `xh --print=hHm --follow --all --history-print=hH <url>`             | Per-hop status, headers, IP    |
|  [10]   | Tail latency at load         | `oha --no-tui --output-format json -q 20 --latency-correction <url>` | P95/p99, `errorDistribution`   |
|  [11]   | TLS chain, OCSP, PQ group    | `openssl s_client -connect <h>:443 -brief </dev/null`                | Cipher, ALPN, key group        |
|  [12]   | `local_bandwidth_consumer`   | `nettop -P -L 2 -s 2 -x -J bytes_in,bytes_out`                       | Sample 2 minus sample 1 by PID |
|  [13]   | `tailscale_*`, NAT, policy   | `network.py tailscale --probe --api`                                 | Direct vs DERP RTT, policy     |
|  [14]   | `lan` layer, drift, RA       | `network.py lan --active --baseline <b>.json`                        | `device_class`, `diff`, RA     |
|  [15]   | `host_security`, exposure    | `network.py audit --dns-domain <name>`                               | `listeners`, `firewall`, DNS   |
|  [16]   | `linux_*`, remote VPS or VM  | `network.py remote <ssh-host>`                                       | BBR, `fq`, GRO, softnet, CT    |

## [04]-[CLI_TRAPS]

Installed-release behavior not stated in domain references or the isolation table:
- `fping` mixes IPv4 and IPv6 unprivileged; `-J` emits NDJSON (`resp`, `summary`) with `-c`/`-C`/`-l`, `-D --timestamp-format=rfc3339` adds time
- `fping -m -A` sweeps all `A` and `AAAA` addresses of a host, `-o` prints outage time, and `-M` (`--dontfrag`) fails on macOS
- `trip -m json` prints `hops` (`hosts`, `loss_pct`, `avg`, `jitter`, `nat`); `-u` runs unprivileged where config omits it; `-e` decodes MPLS
- `trip -z` ASN lookup rejects `system` resolver and requires `-r cloudflare`, `google`, or `resolv`
- `networkQuality -I <device>` binds an interface; `-d` runs upload alone and `-u` download alone (both imply `-s`)
- `networkQuality -S <port>` prints a config URL for `-C <url> -k`, whereas `-B <name>` targets Bonjour servers from `-b`
- `cfspeedtest -o json` silences progress text; `--download-only` and `--upload-only` halve runtime
- `iperf3` servers exit after one test with `ssh <host> 'iperf3 -s -1'`
- `q` value options require `=` (`--format=json`, `-f=json`) ahead of positional args; reverse lookups require `PTR` (`-x PTR <ip>`)
- `q -n` reads NSID, `-w` resolves ASN, `-R` resolves answer PTRs, and `--format=json` emits EDE in `extra` without `--ede`
- `openssl s_client -brief` prints `X25519MLKEM768`; use `-status` for passive OCSP reads, as `-ocsp_check_leaf` fails non-stapling CAs
- `openssl s_client -connect <h>:443 -verify_return_error -showcerts </dev/null | openssl x509 -noout -dates -ext subjectAltName` checks chain
- `curl-impersonate -w '%{json}'` prints `time_namelookup`, `time_connect`, `time_appconnect`, `time_starttransfer`, and `http_version`
- `xh --print=m` prints elapsed time and remote IP, `--interface <if>` binds an interface, and `--check-status` exits `4` on 4xx and `5` on 5xx
- `oha --http-version 1.1|2`, `--ipv4`/`--ipv6`, and `-z <dur>` emit `metrics.latency_ms`, `firstBytePercentiles`, and `errorDistribution`

## [05]-[CHANGES]

Every network edit across host, router, switch, AP, and tailnet follows one change contract:
- Scope: probe and edit owned machines, tailnet nodes, and owned gateways alone; never scan external networks or unowned hosts
- Readback: record state before writes (`networksetup -get*`, `sysctl`, `defaults read`, `tailscale get --set-flags`, `tscli get policy --json`)
- Isolation: change one setting per round, waiting for radio, DHCP, or daemon convergence before collecting after readings
- Lockout guard: keep the active admin session open until a fresh session connects after firewall, SSH, VLAN, or gateway edits
- Canary: test DHCP, DNS, or VLAN edits on one client or VLAN before wider rollout, saving router running config after checks pass
- Rollback: revert at once to readback state when RTT, jitter, loss, or client reachability regresses
- Persistence: move proven runtime writes into macOS `launchd`, Linux `/etc/sysctl.d/` or network manager profiles, or router config
- Hygiene: read firewall counters in place of disabling ACLs to test reach; keep WPA2/WPA3 active and credentials out of files and logs

## [06]-[REPORT]

```text
network <mode> <target>
  interface: <device> <media> <ip4> <ip6> gw=<gateway> mtu=<n> vpn=<none|tailscale-direct|tailscale-peer-relay|tailscale-derp|exit-node>
  lan: rtt=<p50/p95/max ms> loss=<pct> [wifi=<band ch/width rssi/noise cca mcs/nss>] [hosts=<n> unknown=<n>]
  wan: v4=<p50/p95 ms> v6=<p50/p95 ms> loss=<pct>
  speed: dl=<mbps> ul=<mbps> dl_rpm=<n> ul_rpm=<n>
  dns: cached=<ms> uncached=<ms> direct=<ms>
  findings: <code> <severity> ...
  cause: <layer and evidence> | unproven
  changes: <setting before -> after> | none
  delta: <metric before -> after> | read-only
```
