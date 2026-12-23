# [WIFI]

Wi-Fi throughput and latency depend on negotiated PHY rate, channel airtime contention, cell sizing, and radio coexistence.

## [01]-[TELEMETRY]

`network.py wifi` merges unredacted CoreWLAN telemetry from `wifi.js` with `sudo -n wdutil info`, the sole source of client CCA, guard interval, Bluetooth coexistence mode, and AWDL schedule, falling back to AP QBSS `channelUtilPct` when `sudo -n` is unavailable:

```bash
uv run --no-config --locked --script scripts/network.py wifi --scan cached
/usr/bin/osascript -l JavaScript scripts/wifi.js --cached
```

Scan modes trade freshness for radio time:
- `--scan active` (default) -> live off-channel scan with fresh `spectrum`, stalling traffic during scans and excluded from latency runs
- `--scan cached` (`wifi.js --cached`) -> deduplicated CoreWLAN scan cache with overlap and candidate scoring, zero off-channel stall
- `--scan none` (`wifi.js --no-scan`) -> `current` and `coexistence` alone (`spectrum` omitted, SSID matched from cache), safe in `monitor --wifi`
- `wifi.js --watch <ms>` -> unbuffered single-line NDJSON `--no-scan` stream until `SIGINT`, `SIGTERM`, or pipe close
- `wifi.js` exit `1` -> missing Wi-Fi interface or CoreWLAN failure, exit `2` -> invalid or conflicting options, each named on stderr

Read rules:
- `wdutil info`, `system_profiler SPAirPortDataType`, compiled binaries, and non-Apple interpreters redact SSID and BSSID without a Location grant
- `wifi.js` runs on `/usr/bin/osascript -l JavaScript` with no grant or Xcode CLT, reading unredacted SSIDs (`direct`, `scanMatch`, `cacheMatch`)
- `wifi.js` reads radio, coexistence, and spectrum (`scanMode`, `current`, `coexistence`, `spectrum`); `network.py diagnose` adds L3 and latency
- `current.txRateMbps` reports Mac-to-AP PHY rate alone, evaluated against `maxLinkSpeedMbps`, `mcsIndex`, `nss`, and `apMaxNss`
- `spectrum.networks[].ownNetwork` marks APs sharing the associated SSID, excluding own-ESS radios from overlap and candidate penalties
- Decoded Beacon IEs add `channelUtilPct`, `stationCount`, `bssColor`, `roam` (`k`, `v`, `r`), `rnrChannels`, `mlo`, and `emlsr` with no `sudo`
- `spectrum.bssColorCollisionCount` counts overlapping neighbors sharing `current.bssColor`, while `roamCandidates` ranks same-ESS BSSIDs by RSSI
- `spectrum.recommendations` and `spectrum.candidates[].channel` nest `ChannelInfo` (`band`, `number`, `widthMHz`, `spanLow`, `spanHigh`, `dfs`)
- `spectrum.overlapSeverity` grades neighbors against IEEE 802.11 `-82 dBm` preamble detect (CCA-SD) and `-62 dBm` energy detect (CCA-ED)
- Wireless Diagnostics (`Window`, `Sniffer`) captures monitor-mode frames (use `references/capture.md` for radiotap dissection)
- `sudo wdutil diagnose -q -f <dir>` collects Apple Wi-Fi diagnostic bundles without Finder or legal prompts

Finding codes route to corrective actions (`gateway_jitter_or_loss` on wireless links routes here first):

| [INDEX] | [CODE]                        | [MEANING]                                       | [FIX]                                               |
| :-----: | :---------------------------- | :---------------------------------------------- | :-------------------------------------------------- |
|  [01]   | `wifi_weak_signal`            | Attenuation or distance, channel irrelevant     | AP placement, wired backhaul AP, or Ethernet        |
|  [02]   | `wifi_channel_overlap`        | Neighbor APs occupy active channel block        | Move AP to top `spectrum.recommendations` candidate |
|  [03]   | `wifi_cca_crowded`            | Neighbor radios consume channel airtime         | Move AP to top `spectrum.recommendations` candidate |
|  [04]   | `wifi_rate_fallback`          | Low PHY rate or single stream with strong RSSI  | Narrow channel width or switch to quieter block     |
|  [05]   | `usb3_rf_desense`             | USB 3 emissions elevate radio noise floor       | Move hub from antennas, shielded cables, or 5/6 GHz |
|  [06]   | `awdl_active`                 | AirDrop Everyone or Continuity scheduling AWDL  | Set AirDrop to Contacts Only and verify `wdutil`    |
|  [07]   | `awdl_periodic_spikes`        | Gateway RTT spikes repeat on 524 ms AWDL period | Set AirDrop to Contacts Only and verify `monitor`   |
|  [08]   | `wifi_weak_security`          | Open or WEP network association                 | Enable WPA3-SAE (PMF required on 6 GHz and MLO)     |
|  [09]   | `wifi_bss_color_collision`    | Neighbor shares active Wi-Fi 6 or 7 BSS color   | Enable automatic BSS color change or move channels  |
|  [10]   | `wifi_roam_candidate`         | Same-ESS AP offers stronger signal on sticky AP | Lower AP Tx power or raise minimum basic rates      |
|  [11]   | `wifi_missing_roam_protocols` | Multi-AP SSID omits 802.11k or 802.11v flags    | Enable 802.11k, 802.11v BTM, and 802.11r FT-SAE     |

## [02]-[STANDARDS]

Wi-Fi 7 (`802.11be`) and Wi-Fi 6/6E (`802.11ax`) mechanisms trade peak PHY rate, latency determinism, client power, and compatibility:

| [INDEX] | [FEATURE]     | [MECHANICS]                                                | [DECISION]                                             |
| :-----: | :------------ | :--------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | MLO STR       | Simultaneous multi-band Tx/Rx over separate radio chains   | Max throughput and lowest latency, higher power draw   |
|  [02]   | MLO eMLSR     | Multi-link listen on shared chains, switches on AP trigger | Mobile battery balance with low congestion latency     |
|  [03]   | MLO security  | Single-SSID MLD with pure WPA3-SAE and PMF Required        | No WPA3-Transition on 6 GHz/MLO, isolate WPA2 IoT      |
|  [04]   | Puncturing    | Carves 20/40/80 MHz holes in 80/160/320 MHz channels       | Enable on 802.11be APs, primary 20 MHz unpuncturable   |
|  [05]   | Multi-RU      | Assigns non-contiguous RUs to one STA around interference  | Recovers spectral efficiency alongside puncturing      |
|  [06]   | 4K-QAM        | MCS 12-13 packs 12 vs 10 bits/symbol (+20% over 1024-QAM)  | Needs ~39-42 dB raw SNR at line-of-sight range         |
|  [07]   | TWT and R-TWT | Power-save TWT adds wake jitter, R-TWT reserves time slots | Disable aggressive TWT on low-latency hosts, use R-TWT |
|  [08]   | UL/DL OFDMA   | Splits channels into 26-996-tone RUs for small frames      | Enable for dense multi-client airtime, pair MU-MIMO    |
|  [09]   | BSS Color SR  | Color 1-63 tags OBSS frames, OBSS-PD shifts CCA to -62 dBm | Enable in dense sites, Tx backs off from 21/25 dBm ref |
|  [10]   | MU-RTS, EDCA  | MU-RTS protects multi-user TXOPs, MU-EDCA throttles EDCA   | Enable for UL-OFDMA, reserve RTS/CTS for hidden nodes  |

Apple Silicon Wi-Fi hardware ceilings (Apple Platform Deployment `dep268652e6c`):
- Wi-Fi 6E and Wi-Fi 7 Apple Silicon Macs, iPhones, and iPads cap at `2x2` MIMO (`nss` 2), `160 MHz` width, and `MCS 11` (`2400 Mbps` single-link PHY)
- Apple Wi-Fi 7 clients (iPhone 16/17, Wi-Fi 7 Macs) run eMLSR on one active data link in place of dual-band STR throughput stacking
- Wi-Fi 6 Apple Silicon Macs (`M1` and 13-inch `M2`) cap at `80 MHz` on 5 GHz (`1200 Mbps` PHY, `MCS 11`, `nss` 2) with no 6 GHz radio
- Apple Silicon 2.4 GHz radios cap at `20 MHz` and `MCS 9` (`229 Mbps` on `802.11be`, `195 Mbps` on `802.11ax`) even when APs advertise 40 MHz
- Full `320 MHz` bonding and `4K-QAM` (`MCS 12–13`) serve non-Apple Wi-Fi 7 clients and AP-to-AP wireless backhaul
- Reading `nss` 2 against `apMaxNss` 4 reflects the client ceiling, whereas `nss` 1 at strong RSSI indicates spatial-stream fallback

## [03]-[SPECTRUM]

6 GHz power classes (FCC 47 CFR § 15.407) tie indoor EIRP to channel width in place of a fixed ceiling:

| [INDEX] | [CLASS]        | [BANDS]                   | [AP_LIMIT]             | [CLIENT_LIMIT]                | [DEPLOYMENT]                  |
| :-----: | :------------- | :------------------------ | :--------------------- | :---------------------------- | :---------------------------- |
|  [01]   | LPI            | U-NII-5..8 (5925-7125)    | 5 dBm/MHz, 30 dBm max  | -1 dBm/MHz, 24 dBm max (-6dB) | Indoor alone, no AFC query    |
|  [02]   | Standard Power | U-NII-5, 7 (no U-NII-6/8) | 23 dBm/MHz, 36 dBm max | 17 dBm/MHz, 30 dBm max (-6dB) | Indoor/outdoor, AFC mandatory |

5 GHz U-NII sub-bands govern DFS behavior and client availability:

| [INDEX] | [SUB_BAND] | [CHANNELS] | [DFS]    | [CONSTRAINTS]                                                  |
| :-----: | :--------- | :--------- | :------- | :------------------------------------------------------------- |
|  [01]   | U-NII-1    | 36-48      | None     | Indoor non-DFS, heavy default AP crowding                      |
|  [02]   | U-NII-2A   | 52-64      | Required | 60 s CAC, 30 min NOL after radar detection                     |
|  [03]   | U-NII-2C   | 100-144    | Required | 60 s CAC, 600 s ETSI weather radar on 120-128, 30 min NOL      |
|  [04]   | U-NII-3    | 149-165    | None     | Non-DFS, pairs with U-NII-4 for 165-177 80 MHz and 149-177 160 |
|  [05]   | U-NII-4    | 169-177    | None     | FCC indoor extension, client-dependent via regulatory tables   |

Channel and band selection rules:
- 6 GHz LPI PSD scaling adds `+3 dB` EIRP per doubling (AP/STA `18/12`, `24/18`, `27/21`, `30/24 dBm` for 20/80/160/320 MHz), holding SNR flat
- Fixed-EIRP 5 GHz drops per-subcarrier SNR by `3 dB` per width doubling, giving 6 GHz 80/160 MHz an advantage over crowded 5 GHz 160 MHz
- FCC 6 GHz (`1200 MHz`) holds 3 non-overlapping 320 MHz blocks (`320-1` centers 31, 95, 159; overlapping `320-2` centers 63, 127, 191) and 7x160
- ETSI 6 GHz (`5945–6425 MHz`, `480 MHz`) fits 1x320 (center 31), 3x160, and 6x80 blocks
- 6 GHz APs place primary 20 MHz channels on Preferred Scanning Channels (`16n+5`: `5, 21, 37, …, 229`), advertised via RNR in 2.4/5 GHz beacons
- 5 GHz 160 MHz spans 8 channels (`36–64`, `100–128`, `149–177`), narrowed to 80 MHz where `overlapSeverity` reads `high` or `severe`
- `wifi.js` filters candidate blocks against `supportedWLANChannels()`, automatically excluding U-NII-4 where host regulatory tables omit it
- Zero-Wait DFS pre-clears backup channels on an auxiliary radio for hitless 802.11h CSA switches when radar hits
- Post-DFS verification runs `network.py lan --baseline <file>`, as `removed` rows name every LAN client refusing DFS
- 2.4 GHz runs 20 MHz on channels 1, 6, or 11 (25 MHz spacing), as 40 MHz causes ACI and any 20 MHz IoT STA forces 20 MHz fallback
- Router radio edits run over a wired link to the gateway, as changing channel, width, or security drops wireless admin sessions

## [04]-[CELLS]

Multi-AP roaming and airtime efficiency depend on balanced link budgets, assisted handoffs, and pruned management overhead:
- Apple macOS clients roam below `-75 dBm` to a candidate `>= 12 dB` stronger (idle or active, Apple HT102127)
- Apple mobile devices (iOS, iPadOS, visionOS) roam below `-70 dBm` to a candidate `>= 8 dB` stronger active or `>= 12 dB` idle
- 5 GHz and 6 GHz cell boundaries target `-67 dBm` overlap, aligning roam triggers before uplink rates collapse
- Assisted roaming enables `802.11k` (Apple scans the first 6 Neighbor Report entries), `802.11v` (BTM), and `802.11r` `FT-SAE` (`AKM 00-0F-AC:9`)
- WPA2-only `FT-PSK` breaks WPA3-SAE roaming; isolate FT-incompatible or WPA2 IoT onto a separate non-FT SSID and VLAN (or use Adaptive `802.11r`)
- AP Tx power matches client transmit class (`12–17 dBm` on 5 GHz, `6–9 dB` lower on 2.4 GHz to offset the `~7 dB` free-space path-loss gap)
- Max AP Tx power creates sticky clients holding AP beacons while weak uplinks stall MCS, fixed by Tx power and basic rates in place of min-RSSI kicks
- Pruning 1–11 Mbps CCK and setting minimum basic rates to `12 Mbps` (`24 Mbps` in dense cells) cuts 100 TU (`102.4 ms`) beacon airtime 10–20x
- Radio profiles stay at most 3 broadcast SSIDs per radio, as extra BSSIDs multiply beacon airtime and hidden SSIDs add active probes
- Wi-Fi 6/6E/7 Multi-BSSID packs virtual SSIDs into one beacon (mandatory on 6 GHz), relieving SSID beacon overhead on dense APs
- Setting DTIM to `3` (in place of `1`, waking Apple PSM radios ~10x/s) cuts macOS and iOS battery drain without hurting push or VoIP latency
- Multi-AP ESS deployments keep one uniform 802.11 standard across APs, as mixed `802.11be` and `802.11ax` APs cause uneven MLO and roaming
- Linux and OpenWrt APs verify `mac80211` AQL (`/sys/kernel/debug/ieee80211/phy*/aql_enable`, `aql_txq_limit`, `airtime_flags`) to cut bloat
- Band architecture places Wi-Fi 6E/7 clients on one WPA3-SAE and PMF MLO SSID (5 and 6 GHz), IoT on 2.4 GHz WPA2-AES, and fixed hosts on Ethernet
- Multi-AP uplinks run wired PoE+/PoE++ 802.1Q trunks with tagged SSID VLANs apart from Management, as wireless mesh erodes MLO and airtime
- Adjacent APs reuse non-overlapping channels (`1/6/11` on 2.4 GHz, distinct 80 MHz blocks on 5 GHz, distinct 160 MHz PSC blocks on 6 GHz)

Use `references/lan.md` for IoT VLAN isolation and inter-VLAN firewall rules.

## [05]-[COEXISTENCE]

Apple Wireless Direct Link (`awdl0`) pulls Wi-Fi off the home channel on a 512 TU (`524.288 ms`) schedule for AirDrop, AirPlay, and Continuity, stalling home traffic for tens of milliseconds per period:
1. Read `coexistence.airDropMode`, `awdlRealTimeMode`, `airPlayActive`, and `wdutil` `AWDL Enabled`, `Schedule State`, and `Channel Sequence`
2. End active AirPlay or Sidecar sessions if `awdlRealTimeMode` or `airPlayActive` is true, as `awdl0` stays up even when AWDL is idle
3. Run `network.py monitor --wifi --duration 30 --targets <gateway>` (or `--duration 0` until `SIGINT`), `awdl_cadence_match` proving AWDL spikes
4. Run `defaults write com.apple.sharingd DiscoverableMode -string "Contacts Only"` then `killall sharingd`
5. Wait until `wdutil info` reports `AWDL Enabled : No` before rerunning step 3, as immediate probes catch teardown jitter

Local peripheral and Bluetooth coexistence:
- USB 3 RF desense -> 5 Gbps SuperSpeed broadband noise peaks in 2.4–2.5 GHz and raises the 2.4 GHz noise floor (`ccaDesenseUsbPresence` true)
- USB 3 fix -> move unshielded hubs or dongles from antennas, use shielded cables, move low-rate dongles to USB 2.0, or use 5/6 GHz Wi-Fi
- Bluetooth coexistence -> 2.4 GHz FHSS shares airtime and combo-chip PTA (`BTC Mode`, `bluetoothAudioInUse`, `bluetoothPaging`)
- Bluetooth fix -> move latency-sensitive hosts to 5 or 6 GHz whenever Bluetooth audio or paging remains active
