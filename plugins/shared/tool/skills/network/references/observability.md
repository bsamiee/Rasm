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
# Result 1 vs 2 (for split runs pass read_json(['<before>.json','<after>.json'], filename=true) and join on filename)
duckdb -json -c "
WITH r AS (SELECT row_number() OVER () AS idx, u.command, u.summary.time_wall_clock.count::DOUBLE AS n,
    u.summary.time_wall_clock.mean * 1000 AS mean_ms, u.summary.time_wall_clock.median * 1000 AS median_ms,
    u.summary.time_wall_clock.stddev * 1000 AS sd_ms FROM read_json('<dir>/http.json'), UNNEST(results) AS t(u))
SELECT a.command AS base_cmd, b.command AS cand_cmd, round(a.median_ms, 2) AS base_med_ms, round(b.median_ms, 2) AS cand_med_ms,
  round(100.0 * (b.mean_ms - a.mean_ms) / a.mean_ms, 1) AS mean_delta_pct,
  round((b.mean_ms - a.mean_ms) / sqrt(pow(a.sd_ms, 2)/a.n + pow(b.sd_ms, 2)/b.n), 2) AS welch_t,
  round(pow(pow(a.sd_ms, 2)/a.n + pow(b.sd_ms, 2)/b.n, 2) / (pow(pow(a.sd_ms, 2)/a.n, 2)/(a.n - 1) + pow(pow(b.sd_ms, 2)/b.n, 2)/(b.n - 1)), 1) AS welch_df
FROM r a JOIN r b ON a.idx = 1 AND b.idx = 2;"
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
uv run --locked --script scripts/network.py monitor --duration 0 --interval-ms 100 --wifi --out <stream>.ndjson

# Bounded-memory multi-day logging
fping -J -l -D --timestamp-format=rfc3339 -p 1000 <gateway> 1.1.1.1 2606:4700:4700::1111 >> <ping>.ndjson
/usr/bin/osascript -l JavaScript scripts/wifi.js --watch 5000 >> <wifi>.ndjson
```

`monitor --out` files mix `kind="ping"`, `kind="wifi"`, and one closing summary row lacking `kind`; DuckDB reads pass `format='newline_delimited', union_by_name=true` and `-json` (disabling agent table mode). Per-minute (or `1 hour` for evening ISP congestion) `p50`/`p95`/`p99`, loss, step jitter, and gateway-subtracted `wan_excess_p95_ms`:

```bash
duckdb -json -c "
WITH p AS (SELECT time_bucket(INTERVAL '1 minute', timestamp::TIMESTAMPTZ) AS bucket, host, rtt_ms, timeout,
    abs(rtt_ms - lag(rtt_ms) OVER (PARTITION BY host ORDER BY seq)) AS step_diff
  FROM read_json('<stream>.ndjson', format='newline_delimited', union_by_name=true) WHERE kind = 'ping'),
agg AS (SELECT bucket, host, count(*) AS sent, round(100.0 * count(*) FILTER (WHERE timeout) / count(*), 2) AS loss_pct,
    round(quantile_cont(rtt_ms, 0.50), 2) AS p50_ms, round(quantile_cont(rtt_ms, 0.95), 2) AS p95_ms,
    round(quantile_cont(rtt_ms, 0.99), 2) AS p99_ms, round(avg(step_diff), 2) AS jitter_ms FROM p GROUP BY 1, 2)
SELECT *, round(p95_ms - max(p95_ms) FILTER (WHERE host = '<gateway>') OVER (PARTITION BY bucket), 2) AS wan_excess_p95_ms
FROM agg ORDER BY bucket, host;"
```

- Flat `<gateway>` `p95_ms` with rising `wan_excess_p95_ms` during peak hours -> upstream ISP or peering congestion
- Matching `<gateway>` and WAN `p95_ms` spikes -> local Wi-Fi contention, AWDL cadence, or gateway queue stall

Attach nearest preceding Wi-Fi radio state (`rssi_dbm`, `mcs_index`, `nss`, `cca_pct`, `channel_util_pct`, `tx_rate_mbps`) to worst ping spikes via `ASOF JOIN` (group `ASOF JOIN` output by `time_bucket(INTERVAL '5 seconds', p.ts)` for bucketed radio floors):

```bash
duckdb -json -c "
WITH raw AS (SELECT * FROM read_json('<stream>.ndjson', format='newline_delimited', union_by_name=true)),
p AS (SELECT timestamp::TIMESTAMPTZ AS ts, host, rtt_ms, timeout FROM raw WHERE kind = 'ping'),
w AS (SELECT timestamp::TIMESTAMPTZ AS ts, raw.wifi.rssi_dbm, raw.wifi.mcs_index, raw.wifi.nss, raw.wifi.cca_pct, raw.wifi.channel_util_pct, raw.wifi.tx_rate_mbps FROM raw WHERE kind = 'wifi')
SELECT p.ts, p.host, p.rtt_ms, p.timeout, w.rssi_dbm, w.mcs_index, w.nss, w.cca_pct, w.channel_util_pct, w.tx_rate_mbps
FROM p ASOF JOIN w ON p.ts >= w.ts ORDER BY p.timeout DESC, p.rtt_ms DESC NULLS FIRST LIMIT 15;"
```

Stream selective `tshark -T ek` captures directly into DuckDB via `/dev/stdin` for top talkers, retransmits, and ACK/DNS/HTTP `p95` (swap `GROUP BY` to `(layers->>'\$.tcp_stream[0]')::INT` for per-flow retransmit and ACK RTT quantiles; use `references/capture.md` for `pktap` capture creation):

```bash
tshark --log-level warning -n -r <capture>.pcapng -T ek -e frame.len -e ip.src -e ip.dst -e ipv6.src -e ipv6.dst \
  -e tcp.stream -e tcp.analysis.retransmission -e tcp.analysis.ack_rtt -e dns.qry.name -e dns.time -e http.time -e http2.time \
  | duckdb -json -c "
WITH pkts AS (SELECT layers FROM read_ndjson('/dev/stdin', columns={layers: 'JSON'}, ignore_errors=true) WHERE layers IS NOT NULL)
SELECT coalesce(layers->>'\$.ip_src[0]', layers->>'\$.ipv6_src[0]') AS src, coalesce(layers->>'\$.ip_dst[0]', layers->>'\$.ipv6_dst[0]') AS dst,
  count(*) AS pkts, sum((layers->>'\$.frame_len[0]')::BIGINT) AS bytes,
  count(*) FILTER (WHERE json_exists(layers, '\$.tcp_analysis_retransmission')) AS retransmits,
  round(quantile_cont((layers->>'\$.tcp_analysis_ack_rtt[0]')::DOUBLE * 1000, 0.95), 2) AS ack_p95_ms,
  round(quantile_cont((layers->>'\$.dns_time[0]')::DOUBLE * 1000, 0.95), 2) AS dns_p95_ms,
  round(quantile_cont(coalesce((layers->>'\$.http_time[0]')::DOUBLE, (layers->>'\$.http2_time[0]')::DOUBLE) * 1000, 0.95), 2) AS http_p95_ms
FROM pkts GROUP BY 1, 2 ORDER BY bytes DESC LIMIT 10;"
```

- Index rows -> `tshark -T ek` prefixes every packet with `{"index":{...}}`; filter `WHERE layers IS NOT NULL` with `ignore_errors=true`
- Optional fields -> `columns={layers: 'JSON'}` prevents DuckDB binder errors when a capture lacks DNS, HTTP, or retransmit frames
- Operator precedence -> `->` binds looser than `IS NOT NULL` in DuckDB SQL; test presence with `json_exists(layers, '$.<key>')`
- Shell quoting -> escape `$` inside double-quoted bash strings (`\$`) or place SQL in a `-f <query>.sql` file

## [04]-[BASELINE_DRIFT]

Automated drift checks compare live workstation, LAN, and remote Linux router or VPS state against verified golden snapshots without injecting saturation load.

1. Record golden baselines after validated changes, then run read-only diffs (omitting `--speed` and `--scan active`) gated by `jq -e`:

```bash
# Record golden baselines
uv run --locked --script <script> diagnose --save <state-dir>/diag-base.json
uv run --locked --script <script> lan --active --save <state-dir>/lan-base.json
uv run --locked --script <script> remote <ssh-host> > <state-dir>/<ssh-host>-base.json

# Alert gates (exit non-zero on new findings, LAN membership drift, or gateway_mac_changed)
uv run --locked --script <script> diagnose --baseline <state-dir>/diag-base.json | jq -e '(.comparison.new_findings | length == 0)'
uv run --locked --script <script> lan --no-dns --baseline <state-dir>/lan-base.json \
  | jq -e '(.diff.added | length == 0) and (.diff.removed | length == 0) and ([.findings[].code] | index("gateway_mac_changed") == null)'
uv run --locked --script <script> remote <ssh-host> | jq -e '(.findings | length == 0)'
```

2. Schedule checks with native timers (macOS `/Library/LaunchDaemons/local.network-drift.plist` or Linux `systemd` service and `.timer`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.network-drift</string>
  <key>ProgramArguments</key><array><string>uv</string><string>run</string><string>--locked</string><string>--script</string><string><script></string><string>lan</string><string>--no-dns</string><string>--baseline</string><string><state-dir>/lan-base.json</string></array>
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
ExecStart=/usr/bin/env uv run --locked --script <script> remote <ssh-host>
```

- `LaunchAgent` privileges -> user agents run unprivileged (empty `arp`/`ndp`); use passwordless `sudoers` or a root `LaunchDaemon` for `lan`
- Golden baselines -> overwrite snapshots manually after verifying a planned change via readback, never automatically from timer output
- Staggered timers -> set `RandomizedDelaySec` on Linux hosts to prevent synchronized fleet SSH and probe bursts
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
