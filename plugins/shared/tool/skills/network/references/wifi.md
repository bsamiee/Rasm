# [WIFI]

Wi-Fi speed on macOS follows the PHY rate a link negotiates, airtime other radios take, and off-channel time AWDL and scans spend.

## [01]-[TELEMETRY]

`network.py wifi` merges `wifi.swift` with `sudo -n wdutil info`, the sole source of CCA, guard interval, and AWDL schedule, and `wifi.swift` runs alone where `sudo -n` refuses:

```bash
uv run --locked --script scripts/network.py wifi
/usr/bin/swift scripts/wifi.swift --cached
```

Scan modes of `wifi.swift` trade freshness for radio time:
- Default -> live off-channel scan with fresh `spectrum`, stalling traffic while it runs, never inside a latency run
- `--cached` -> deduplicated scan cache with overlap and candidates, no radio time
- `--no-scan` -> `current` and `coexistence` alone, SSID matched from scan cache, safe inside a `monitor` run
- Exit `1` -> no Wi-Fi interface or a CoreWLAN failure, `2` -> conflicting arguments, each naming its subject on stderr

Read rules:
- `wdutil info`, `system_profiler SPAirPortDataType`, compiled binaries, and non-Apple interpreters redact SSID and BSSID without a Location grant
- `/usr/bin/swift` reads SSIDs unredacted with no grant, and `current.ssidSource` names whether SSID came from the interface or a scan match
- `current.txRateMbps` is Mac-to-AP PHY rate alone, read against `maxLinkSpeedMbps`, `mcsIndex`, and `nss` beside `apMaxNss`
- AWDL hopping reads from `wdutil` `AWDL Enabled`, `Schedule State`, and `Channel Sequence` alone, as `awdl0` stays up while idle
- `coexistence.awdlRealTimeMode` true -> AirPlay or Sidecar session holding AWDL, ended before any latency run
- `coexistence.bluetoothAudioInUse` or `bluetoothPaging` true on 2.4 GHz -> Bluetooth shares the radio's airtime
- `spectrum.overlapSeverity` grades overlapping APs against 802.11 thresholds of `-82 dBm` preamble detect and `-62 dBm` energy detect
- Wireless Diagnostics (`/System/Library/CoreServices/Applications/Wireless Diagnostics.app`) `Window` menu holds `Sniffer` for monitor-mode captures

Finding codes decide the fix:

| [INDEX] | [CODE]                 | [MEANING]                                | [FIX]                                            |
| :-----: | :--------------------- | :--------------------------------------- | :----------------------------------------------- |
|  [01]   | `wifi_weak_signal`     | Distance or walls, channel irrelevant    | AP placement, wired backhaul node, or Ethernet   |
|  [02]   | `wifi_cca_crowded`     | Neighbor radios take airtime             | Block from `spectrum.recommendations`            |
|  [03]   | `wifi_channel_overlap` | Neighbors inside the current block       | Block from `spectrum.recommendations`            |
|  [04]   | `wifi_rate_fallback`   | Low MCS or NSS with strong signal        | Narrower width or a cleaner block                |
|  [05]   | `usb3_rf_desense`      | USB 3 noise near the antennas            | Hub moved away, shielded cable                   |
|  [06]   | `awdl_active`          | AirDrop discovery scheduling AWDL        | [02]                                             |
|  [07]   | `awdl_periodic_spikes` | Gateway spikes on the AWDL period        | [02]                                             |

## [02]-[AWDL]

Apple Wireless Direct Link (`awdl0`) takes the radio off the home channel on a 512 TU (`524.288 ms`) schedule for AirDrop, AirPlay, and Continuity, stalling home traffic for tens of milliseconds per period:
1. Read `coexistence.airDropMode` (`Everyone` keeps AWDL scheduling) and `wdutil` `AWDL Enabled` with `Channel Sequence`
2. Run `network.py monitor --wifi --targets <gateway>`, and `periodicity` near `524 ms` proves AWDL blackouts
3. Run `defaults write com.apple.sharingd DiscoverableMode -string "Contacts Only"` then `killall sharingd`
4. Wait for `wdutil` `AWDL Enabled : No`, as a run right after `killall` catches teardown jitter, then rerun step 2

## [03]-[SPECTRUM]

Channel width and band trade peak single-client rate for airtime stability, and `spectrum.recommendations` names the least crowded block per band, width, and DFS class:
- 2.4 GHz -> 20 MHz on channels 1, 6, or 11 alone, as 40 MHz overlaps every other channel
- 5 GHz 160 MHz -> 8 channels (`36` to `64`, `100` to `128`, `149` to `177`), one strong neighbor inside causing OBSS contention across it
- Narrowing 160 MHz to 80 MHz -> fewer overlapping neighbors, raising MCS and lowering jitter where `overlapSeverity` reads `high` or `severe`
- DFS channels (`52` to `144`) sit empty in many buildings, and radar events force channel moves that drop clients for a minute
- DFS move -> `network.py lan --baseline` `removed` rows name each client that refuses DFS
- 6 GHz -> PSC channels, free of legacy clients, for Wi-Fi 6E and 7 Macs and phones paired with a 6E or 7 AP
- Placement -> IoT on 2.4 GHz, fixed workstations wired, laptops and phones on 5 or 6 GHz, mesh nodes on wired backhaul
- Radio changes on the router run over a wired link to the gateway, as a radio change drops every wireless admin session
