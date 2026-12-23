# [OBSERVABILITY]

Statistical benchmarking with `hyperfine`, orthogonal latency and throughput metrics, streaming DuckDB analytics over NDJSON and captures, scheduled baseline drift checks, and continuous multi-host monitoring.

## [01]-[BENCHMARKING]

Single-shot `curl-impersonate`, `q`, and `fping` timings mislead when cold DNS and TLS caches, router conntrack state, JIT startup, Wi-Fi block-ACK retries, or background traffic bursts skew one sample. Repeated trials under `hyperfine` isolate real latency shifts from noise.

`hyperfine` 2.0 executes commands directly without a shell by default; `-N` (`--shell=none`) stays portable across releases and removes shell-fork jitter:

```bash
# Resolver A/B sweep: local vs DoH vs DoQ (cold connections)
hyperfine --style=basic --warmup 2 --runs 10 -N --metrics time_wall_clock:ms -L resolver '<gateway>,https://1.1.1.1/dns-query,quic://dns.adguard-dns.com' --export-json <dir>/dns.json 'q --format=json --reuse-conn=false A <domain> @{resolver}'

# Transport A/B matrix: IPv4 vs IPv6 and HTTP/2 vs HTTP/3 with DNS flush per run
hyperfine --style=basic --warmup 2 --runs 10 -N --metrics time_wall_clock:ms --prepare 'dscacheutil -flushcache' -L fam '-4,-6' -L proto '--http2,--http3-only' --export-json <dir>/http.json 'curl-impersonate -s -o /dev/null {fam} {proto} <url>'

# Path A/B sweep (direct LAN vs Tailscale vs VPS) and single-edit before/after snapshot
hyperfine --style=basic --warmup 2 --runs 15 -N --metrics time_wall_clock:ms -L host '<lan-ip>,<tailnet-ip>,<vps-ip>' --export-json <dir>/path.json 'fping -q -c 1 -t 1000 {host}'
hyperfine --style=basic --warmup 2 --runs 15 -N --metrics time_wall_clock:ms --command-name before --export-json <dir>/before.json 'curl-impersonate -s -o /dev/null <url>'
```

Benchmarking rules for `hyperfine` 2.0:
- Warmup and count -> pass `--warmup 2` to discard cold binary and route startup, and `--runs 10` or higher for stable median and spread
- Per-run hooks -> `--prepare` runs via a shell even under `-N`; flush DNS with `dscacheutil -flushcache` (macOS) or `resolvectl flush-caches` (Linux)
- Parameter sweeps -> `-L <var> <v1,v2>` sweeps targets in one invocation, and stacked `-L` flags benchmark every combination
- Shell opt-in -> pass `-S` alone when pipelines, redirection, or `$HYPERFINE_ITERATION` expansion are required
- `fping` trap -> `fping -c <n> -p <ms>` times out and exits `1` whenever RTT exceeds `-p`; pass `-c 1 -t 1000` for path sweeps in `hyperfine`
- Silent failures -> omit `-i` (`--ignore-failure`) on network probes and confirm zero non-zero `measurements[].exit_code` rows in exported JSON
- Output hygiene -> `--style=basic` omits spinners and ANSI codes in logs, and `--metrics time_wall_clock:ms` prints wall timing in milliseconds
- Schema v2 JSON -> `--export-json` writes `results[].summary.time_wall_clock.{count,mean,stddev,median,min,max}` (s) and `measurements[]`

Compute median, spread, percent delta, Welch's t-statistic, and Welch-Satterthwaite degrees of freedom over `hyperfine` v2 JSON in DuckDB:

```bash
# BASE and CAND index results, and split runs read both files with filename = true and join on filename
RESULTS=<dir>/http.json BASE=1 CAND=2 duckdb -json <<'SQL'
WITH r AS (
    FROM (FROM read_json(getenv('RESULTS')), range(1, len(results) + 1) AS t(idx) SELECT idx, u: results[idx])
    SELECT idx, u.command, n: u.summary.time_wall_clock.count::DOUBLE, mean_ms: u.summary.time_wall_clock.mean * 1000,
        median_ms: u.summary.time_wall_clock.median * 1000, se2: pow(u.summary.time_wall_clock.stddev * 1000, 2) / n
)
FROM r a JOIN r b ON a.idx = getenv('BASE')::BIGINT AND b.idx = getenv('CAND')::BIGINT
SELECT base_cmd: a.command, cand_cmd: b.command, base_med_ms: round(a.median_ms, 2), cand_med_ms: round(b.median_ms, 2),
    mean_delta_pct: round(100 * (b.mean_ms - a.mean_ms) / a.mean_ms, 1), welch_t: round((b.mean_ms - a.mean_ms) / sqrt(a.se2 + b.se2), 2),
    welch_df: round(pow(a.se2 + b.se2, 2) / (pow(a.se2, 2) / (a.n - 1) + pow(b.se2, 2) / (b.n - 1)), 1);
SQL
```

- `|welch_t| < 2.0` or median shift below baseline `stddev` -> treat difference as noise and rerun with higher `--runs` or quieter network
- Alternating A/B/A/B trials -> verify candidate wins across repeated pairs before accepting a tuning change

## [02]-[METRICS_MATRIX]

Single-metric runs hide orthogonal bottlenecks: idle pings miss bufferbloat, saturation throughput misses interactive stalls, and unpaced load hides tail latency via coordinated omission as slow responses delay later requests.

| [INDEX] | [METRIC]        | [TOOL]                    | [MEASURES]                 | [BLIND_SPOT]          |
| :-----: | :-------------- | :------------------------ | :------------------------- | :-------------------- |
|  [01]   | Idle RTT        | `fping`                   | Unloaded RTT, jitter, loss | Hides loaded queues   |
|  [02]   | Working latency | `networkQuality`          | RPM and loaded-to-idle RTT | Couples queue and RTT |
|  [03]   | Paced tail      | `oha`                     | Corrected p95/p99 and TTFB | Needs `-q` pacing     |
|  [04]   | Peak throughput | `iperf3` or `cfspeedtest` | Link rate, BDP, retrans    | Masks buffer stalls   |

Paced tail-latency rules for `oha`:
- Coordinated omission -> pass `-q <qps>` (or `--burst-delay`) with `--latency-correction`; `oha` ignores `--latency-correction` without pacing
- Deadline aborts -> prefer fixed `-n <count>` over short `-z <dur>` windows on HTTP/1.1, or pass `-w` to prevent `aborted due to deadline` counts
- HTTP/3 gap -> installed `oha` lacks HTTP/3 (`--http-version 3` exits with feature error); test HTTP/3 with `curl-impersonate --http3-only`
- Export -> pass `--output-format json` for `latencyPercentiles` and `firstBytePercentiles` (s), or `--db-url <file>.sqlite` for raw rows
- Run isolation -> execute idle RTT, `networkQuality`, `oha`, and `iperf3` sequentially to prevent probe load from distorting another reading

Linux host triage complements active probes with the USE Method (Utilization, Saturation, Errors):

| [INDEX] | [AXIS]      | [COMMANDS]                                  | [SIGNAL]                                                                  |
| :-----: | :---------- | :------------------------------------------ | :------------------------------------------------------------------------ |
|  [01]   | Utilization | `sar -n DEV 1`, `ip -j -s link`             | NIC throughput against negotiated link rate                               |
|  [02]   | Saturation  | `ss -tinm`, `nstat -az`, `conntrack -S`     | `rwnd/sndbuf_limited`, `ListenOverflows`, `softnet_stat`, `insert_failed` |
|  [03]   | Errors      | `sar -n EDEV,ETCP 1`, `ethtool -S`, `dmesg` | `TcpRetransSegs`, `UdpRcvbufErrors`, `nf_conntrack: table full`           |

## [03]-[TELEMETRY_ANALYTICS]

`network.py monitor` streams multi-target `fping -J -l` paired with persistent `wifi.js --watch 2000` and `wdutil info`, flushing every `ping` and `wifi` NDJSON event live to disk while holding summary tuples in memory until `SIGINT` or `SIGTERM` writes the closing record. Multi-day bounded-memory logging pipes `fping` and `wifi.js` directly to rotated NDJSON files:

```bash
# Unattended monitor stream until SIGINT or SIGTERM
uv run --no-config --locked --script scripts/network.py monitor --duration 0 --interval-ms 100 --wifi --out <stream>.ndjson

# Bounded-memory multi-day logging
fping -J -l -D --timestamp-format=rfc3339 -p 1000 <gateway> 1.1.1.1 2606:4700:4700::1111 >> <ping>.ndjson
/usr/bin/osascript -l JavaScript scripts/wifi.js --watch 5000 >> <wifi>.ndjson
```

`monitor --out` files mix `kind="ping"`, `kind="wifi"`, and one closing summary row lacking `kind`; DuckDB reads pass `format = 'newline_delimited', union_by_name = true` and `-json` (disabling agent table mode). Per-`BUCKET` (`1 minute`, or `1 hour` for evening ISP congestion) `p50`/`p95`/`p99`, loss, step jitter, and gateway-subtracted `wan_excess_p95_ms`:

```bash
STREAM=<stream>.ndjson BUCKET='1 minute' GATEWAY=<gateway> duckdb -json <<'SQL'
WITH p AS (
    FROM read_json(getenv('STREAM'), format = 'newline_delimited', union_by_name = true)
    SELECT bucket: time_bucket(getenv('BUCKET')::INTERVAL, timestamp::TIMESTAMPTZ), host, rtt_ms, timeout,
        step_diff: abs(rtt_ms - lag(rtt_ms) OVER (PARTITION BY host ORDER BY seq))
    WHERE kind = 'ping'
),
agg AS (
    FROM p
    SELECT bucket, host, sent: count(), loss_pct: round(100 * count() FILTER (timeout) / count(), 2),
        p50_ms: round(quantile_cont(rtt_ms, 0.5), 2), p95_ms: round(quantile_cont(rtt_ms, 0.95), 2),
        p99_ms: round(quantile_cont(rtt_ms, 0.99), 2), jitter_ms: round(avg(step_diff), 2)
    GROUP BY ALL
)
FROM agg SELECT *, wan_excess_p95_ms: round(p95_ms - max(p95_ms) FILTER (host = getenv('GATEWAY')) OVER (PARTITION BY bucket), 2)
ORDER BY bucket, host;
SQL
```

- Flat `<gateway>` `p95_ms` with rising `wan_excess_p95_ms` during peak hours -> upstream ISP or peering congestion
- Matching `<gateway>` and WAN `p95_ms` spikes -> local Wi-Fi contention, AWDL cadence, or gateway queue stall

Attach nearest preceding Wi-Fi radio state (`rssi_dbm`, `mcs_index`, `nss`, `cca_pct`, `channel_util_pct`, `tx_rate_mbps`) to worst ping spikes via `ASOF JOIN` (group `ASOF JOIN` output by `time_bucket(INTERVAL '5 seconds', p.ts)` for bucketed radio floors):

```bash
STREAM=<stream>.ndjson TOP=<n> duckdb -json <<'SQL'
CREATE TABLE stream AS FROM read_json(getenv('STREAM'), format = 'newline_delimited', union_by_name = true);
FROM (FROM stream SELECT ts: timestamp::TIMESTAMPTZ, host, rtt_ms, timeout WHERE kind = 'ping') p
ASOF JOIN (FROM stream SELECT ts: timestamp::TIMESTAMPTZ, wifi.* WHERE kind = 'wifi') w ON p.ts >= w.ts
SELECT p.*, w.rssi_dbm, w.mcs_index, w.nss, w.cca_pct, w.channel_util_pct, w.tx_rate_mbps
ORDER BY p.timeout DESC, p.rtt_ms DESC NULLS FIRST LIMIT getenv('TOP')::BIGINT;
SQL
```

Stream selective `tshark -T ek` captures directly into DuckDB via `/dev/stdin` for top talkers, retransmits, and ACK/DNS/HTTP `p95` (select `stream: (layers->>'\$.tcp_stream[0]')::INT` in place of `src` and `dst` for per-flow retransmit and ACK RTT quantiles; use `references/capture.md` for `pktap` capture creation):

```bash
tshark --log-level warning -n -r <capture>.pcapng -T ek -e frame.len -e ip.src -e ip.dst -e ipv6.src -e ipv6.dst \
  -e tcp.stream -e tcp.analysis.retransmission -e tcp.analysis.ack_rtt -e dns.qry.name -e dns.time -e http.time -e http2.time \
  | TOP=<n> duckdb -json -c "
FROM read_ndjson('/dev/stdin', columns = {layers: 'JSON'}, ignore_errors = true)
SELECT src: coalesce(layers->>'\$.ip_src[0]', layers->>'\$.ipv6_src[0]'), dst: coalesce(layers->>'\$.ip_dst[0]', layers->>'\$.ipv6_dst[0]'),
  pkts: count(), bytes: sum((layers->>'\$.frame_len[0]')::BIGINT),
  retransmits: count() FILTER (json_exists(layers, '\$.tcp_analysis_retransmission')),
  ack_p95_ms: round(quantile_cont((layers->>'\$.tcp_analysis_ack_rtt[0]')::DOUBLE * 1000, 0.95), 2),
  dns_p95_ms: round(quantile_cont((layers->>'\$.dns_time[0]')::DOUBLE * 1000, 0.95), 2),
  http_p95_ms: round(quantile_cont(coalesce((layers->>'\$.http_time[0]')::DOUBLE, (layers->>'\$.http2_time[0]')::DOUBLE) * 1000, 0.95), 2)
WHERE layers IS NOT NULL GROUP BY ALL ORDER BY bytes DESC LIMIT getenv('TOP')::BIGINT;"
```

- Index rows -> `tshark -T ek` prefixes every packet with `{"index":{...}}`; filter `WHERE layers IS NOT NULL` with `ignore_errors = true`
- Optional fields -> `columns = {layers: 'JSON'}` prevents DuckDB binder errors when a capture lacks DNS, HTTP, or retransmit frames
- Operator precedence -> `->` binds looser than `IS NOT NULL` in DuckDB SQL; test presence with `json_exists(layers, '$.<key>')`
- Shell quoting -> SQL reading data from `/dev/stdin` takes `-c` with `\$` before each `$`, and every other query takes a quoted heredoc

## [04]-[BASELINE_DRIFT]

Automated drift checks compare live workstation, LAN, and remote Linux router or VPS state against verified golden snapshots without injecting saturation load.

1. Record golden baselines after validated changes, then run read-only diffs (omitting `--speed` and `--scan active`) gated by `jq -e`:

```bash
# Record golden baselines
uv run --no-config --locked --script <script> diagnose --save <state-dir>/diag-base.json
uv run --no-config --locked --script <script> lan --active --save <state-dir>/lan-base.json
uv run --no-config --locked --script <script> remote <ssh-host> > <state-dir>/<ssh-host>-base.json

# Alert gates (exit non-zero on new findings, LAN membership drift, or gateway_mac_changed)
uv run --no-config --locked --script <script> diagnose --baseline <state-dir>/diag-base.json | jq -e 'isempty(.comparison.new_findings[])'
uv run --no-config --locked --script <script> lan --no-dns --baseline <state-dir>/lan-base.json \
  | jq -e 'isempty(.diff.added[], .diff.removed[], (.findings[] | select(.code == "gateway_mac_changed")))'
uv run --no-config --locked --script <script> remote <ssh-host> | jq -e 'isempty(.findings[])'
```

2. Schedule checks with native timers (macOS `/Library/LaunchDaemons/local.network-drift.plist` or Linux `systemd` service and `.timer`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.network-drift</string>
  <key>ProgramArguments</key><array><string>uv</string><string>run</string><string>--no-config</string><string>--locked</string><string>--script</string><string><script></string><string>lan</string><string>--no-dns</string><string>--baseline</string><string><state-dir>/lan-base.json</string></array>
  <key>StandardOutPath</key><string><state-dir>/lan-last.json</string>
  <key>StartInterval</key><integer>3600</integer><key>ProcessType</key><string>Background</string><key>LowPriorityBackgroundIO</key><true/>
</dict></plist>
```

```ini
# /etc/systemd/system/network-drift.service (pair with network-drift.timer: OnCalendar=hourly, RandomizedDelaySec=5m, Persistent=true)
[Unit]
Description=Read-only network baseline drift check
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/bin/env uv run --no-config --locked --script <script> remote <ssh-host>
```

- `LaunchAgent` privileges -> user agents run unprivileged (empty `arp`/`ndp`); use passwordless `sudoers` or a root `LaunchDaemon` for `lan`
- Golden baselines -> overwrite snapshots manually after verifying a planned change via readback, never automatically from timer output
- Staggered timers -> set `RandomizedDelaySec` on Linux hosts to prevent synchronized SSH and probe bursts across hosts
- Unreachable hosts -> treat non-zero exit from `network.py remote <ssh-host>` as a reachability alert before inspecting stack findings
- High-severity LAN drift -> `gateway_mac_changed` requires immediate verification against a planned router swap or ARP spoofing

## [05]-[MONITORING_STACK]

Continuous observability across LAN, routers, VMs, and VPS hosts runs as single-binary exporters feeding VictoriaMetrics and Grafana without multi-node clusters:

| [INDEX] | [COMPONENT]                    | [SCOPE]                    | [METRICS]                                                           |
| :-----: | :----------------------------- | :------------------------- | :------------------------------------------------------------------ |
|  [01]   | `blackbox_exporter`            | ICMP, TCP, HTTP, DNS, TLS  | `probe_success`, `probe_http_duration_seconds`, `probe_ssl_*`       |
|  [02]   | `smokeping_prober`             | ICMP jitter histograms     | `smokeping_response_duration_seconds_*`, `smokeping_requests_total` |
|  [03]   | `node_exporter` + `smartctl`   | Linux NICs, sockets, disks | `node_network_receive_errs_total`, `node_netstat_Tcp_RetransSegs`   |
|  [04]   | `prometheus-node-exporter-lua` | OpenWrt Wi-Fi, conntrack   | `wifi_station_*`, `nf_conntrack_count`, `netstat` TCP states        |
|  [05]   | `snmp_exporter` (`if_mib`)     | Managed switches           | `ifHCInOctets`, `ifHCOutOctets`, `ifInErrors`, `ifOutDiscards`      |
|  [06]   | `VictoriaMetrics` + `vmagent`  | Low-RAM TSDB and agent     | PromQL and MetricsQL storage, disk-backed remote-write queue        |
|  [07]   | `Grafana` + `vmalert`          | Dashboards and SLO alerts  | Quantile heatmaps, burn-rate, cert, loss alerts                     |
|  [08]   | `VictoriaLogs` + `goflow2`     | Syslog, `journald`, flows  | `systemd-journal-remote` logs, sampled `sFlow` and `IPFIX`          |

- Control plane -> bind exporters to Management VLAN or Tailscale addresses alone, never public WAN interfaces
- Remote buffering -> run `vmagent` with `-remoteWrite.tmpDataPath=<dir>` and `-remoteWrite.maxDiskUsagePerURL=1GB` to buffer WAN outages on disk
- Histogram cardinality -> pass `smokeping_prober --buckets="0.005,0.01,0.025,0.05,0.1,0.25,0.5,1,2.5,5"` or enable native histograms to bound RAM
- 64-bit SNMP -> poll switches with SNMPv3 `if_mib` 64-bit `ifHC*Octets`, as 32-bit `ifInOctets` wraps in 34 s at 1 Gbps and 3.4 s at 10 Gbps
- OpenWrt binding -> restrict `prometheus-node-exporter-lua` `listen_interface` to LAN or Management VLAN on port `9100`
- Flow vs capture -> stream sampled `sFlow` or `IPFIX` to `goflow2` for volume profiling, reserving full `pcapng` capture for short fault windows

Core PromQL and MetricsQL alert expressions for `vmalert`:

```promql
# TLS certificate expiring within 14 days
probe_ssl_earliest_cert_expiry - time() < 86400 * 14

# Smokeping ICMP p99 latency and packet loss ratio over 5 minutes
histogram_quantile(0.99, sum by (le, host, ip) (rate(smokeping_response_duration_seconds_bucket[5m])))
1 - (rate(smokeping_response_duration_seconds_count[5m]) / rate(smokeping_requests_total[5m]))

# Active interface error increments, softnet drops, conntrack pressure, and TCP retransmit ratio over 5 minutes
increase(node_network_receive_errs_total[5m]) + increase(node_network_transmit_errs_total[5m]) > 0
increase(node_softnet_dropped_total[5m]) > 0
node_nf_conntrack_entries / node_nf_conntrack_entries_limit > 0.8
rate(node_netstat_Tcp_RetransSegs[5m]) / clamp_min(rate(node_netstat_Tcp_OutSegs[5m]), 1) > 0.01
```

Starting alert thresholds calibrated against measured site baselines before paging:

| [INDEX] | [SIGNAL]              | [TARGET]                          | [ALERT]                            | [WINDOW] |
| :-----: | :-------------------- | :-------------------------------- | :--------------------------------- | :------: |
|  [01]   | LAN or gateway loss   | `0%`                              | `> 0.5%`                           |   `5m`   |
|  [02]   | WAN packet loss       | `< 0.1%`                          | `> 1.0%`                           |   `5m`   |
|  [03]   | Gateway p99 RTT       | `< 5 ms` wired (`< 15 ms` Wi-Fi)  | `> 10 ms` wired (`> 30 ms` Wi-Fi)  |   `5m`   |
|  [04]   | WAN p99 RTT           | `< 2x` idle baseline              | `> 3x` idle baseline or `+50 ms`   |  `15m`   |
|  [05]   | Local DNS p95         | `< 10 ms` cached (`< 50 ms` miss) | `> 25 ms` cached (`> 150 ms` miss) |   `5m`   |
|  [06]   | TLS cert expiry lead  | `>= 30 d` (ACME auto-renew)       | `< 14 d` warning, `< 7 d` urgent   | Instant  |
|  [07]   | Interface error delta | `0` CRC, err, or drop increments  | `> 0` errors or `> 0.01%` drops    |   `5m`   |
|  [08]   | Conntrack table usage | `< 60%` of `nf_conntrack_max`     | `> 80%` of `nf_conntrack_max`      |   `5m`   |
