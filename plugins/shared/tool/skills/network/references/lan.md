# [LAN]

Dual-stack addressing, 802.1Q segmentation, device lifecycle, switching links, and local boundary controls.

## [01]-[ADDRESSING]

Prefix-agnostic RFC 1918 supernets avoid VPN and remote LAN overlap, and deterministic address tiers place static reservations outside dynamic pools:
- RFC 1918 supernet -> allocate `10.<site>.<vlan>.0/<len>` or `172.16.<vlan>.0/<len>` in place of `192.168.0.0/24` and `192.168.1.0/24`
- Static DHCP reservations -> place outside dynamic pool bounds, keyed by fixed MAC on gateway or DHCP server

Use `references/tailscale.md` for tailnet subnet route conflict resolution and 4via6.

Address tiers scale to any prefix length without assuming `/24` boundaries:

| [INDEX] | [TIER]         | [ALLOCATION]               | [HOLDS]                                     |
| :-----: | :------------- | :------------------------- | :------------------------------------------ |
|  [01]   | Gateway        | First usable host offset   | Router or L3 VLAN gateway                   |
|  [02]   | Infrastructure | Low static reserved block  | Switches, access points, bridges, UPS       |
|  [03]   | Servers        | Next static reserved block | NAS, hypervisors, DNS, local services       |
|  [04]   | Workstations   | Mid static reserved block  | Fixed Ethernet and trusted wireless clients |
|  [05]   | Dynamic pool   | Dedicated upper DHCP range | Transient, mobile, and new clients          |

Dual-addressed IPv6 pairs ISP Global Unicast Addresses (GUA) with site-local Unique Local Addresses (ULA) to keep internal DNS and ACLs stable across ISP renumbering:
- ISP GUA -> request `/56` or `/48` via DHCPv6 Prefix Delegation (RFC 9915) and assign one `/64` per VLAN for SLAAC
- Flash renumbering -> cap RA Preferred (`<= 2700 s`) and Valid (`<= 5400 s`) lifetimes and deprecate stale GUA prefixes at `0` (RFC 9096)
- Local ULA -> generate random 40-bit ID (`fd<random>::/48`, `/64` per VLAN); `fd00::/64` collides across merged sites and VPNs (RFC 4193)
- Address precedence -> RFC 10076 (updates RFC 6724) ranks known-local ULA `45`, GUA `40`, general ULA `30`, IPv4 `20`, and mandates Rule 5.5
- Older RFC 6724 stacks -> IPv4 (`35`) outranks ULA (`3`); dual-stack hosts select IPv4 until OS update or Linux `/etc/gai.conf` policy override
- Client VLANs -> advertise SLAAC (`A=1`, `/64`) with RDNSS and DNSSL (RFC 8106), as Android declines stateful DHCPv6 `IA_NA` (RFC 7934)
- Per-host prefixes -> Android supports per-client DHCPv6 Prefix Delegation (RFC 9663) beside SLAAC on links delegating `/64` per host
- IPv6-Mostly VLANs -> pair DHCPv4 Option 108 (RFC 8925) with RA Option 38 `PREF64` (RFC 8781) and NAT64 for Apple, Android, and Linux CLAT
- Server VLANs -> stateful DHCPv6 (RFC 9915, `M=1`) runs beside SLAAC (`A=1`) or alone where deterministic leased server addresses are required
- Interface identifiers -> RFC 7217 opaque stable-privacy IIDs give servers fixed addresses without EUI-64 MAC leaks; RFC 8981 rotates client IIDs

`network.py diagnose` and `lan` parse `ipconfig getpacket` and `getra`; direct unprivileged `ipconfig` reads isolate DHCPv6 or summary fields on macOS:

```bash
ipconfig getv6packet <device>
ipconfig getsummary <device>
ipconfig getra <device>
```

- `ipconfig getpacket <device>` -> prints IPv4 DHCP lease (`yiaddr`, `router`, `subnet_mask`, `domain_name_server`, `lease_time`, `domain_name`)
- `ipconfig getv6packet <device>` -> prints accepted DHCPv6 lease or empty output on SLAAC-only links
- `ipconfig getsummary <device>` -> prints combined IPv4, IPv6, DNS, and interface status without elevated privileges
- `ipconfig getra <device>` -> prints RA `M`/`O` flags, RDNSS option `25`, GUA and ULA prefix option `3`, RIO option `24`, and `PREF64` option `38`
- Linux hosts -> read RA prefixes and routes via `ip -j -6 route show proto ra` and DHCP leases via `networkctl status <device>`

## [02]-[SEGMENTS]

IEEE 802.1Q VLANs separate devices by trust, and stateful L3 firewall rules restrict cross-zone initiation while allowing Established and Related return flows:

| [INDEX] | [ZONE]     | [HOLDS]                         | [STATEFUL_POLICY]                                                     |
| :-----: | :--------- | :------------------------------ | :-------------------------------------------------------------------- |
|  [01]   | Management | Router, switches, APs, BMCs     | Admin workstations on Trusted initiate, no WAN or untrusted ingress   |
|  [02]   | Trusted    | Workstations, phones, tablets   | Initiates to WAN, Servers, IoT, Camera, admin subset reaches Mgmt     |
|  [03]   | Servers    | NAS, home servers, DNS          | WAN egress, Established and Related to Trusted, scoped inter-service  |
|  [04]   | IoT        | TVs, speakers, smart appliances | WAN or no-WAN per device, drops new flows to Trusted and Management   |
|  [05]   | Camera     | IP cameras, local NVR           | No WAN egress, cameras reach NVR ports alone                          |
|  [06]   | Guest      | Visitor devices                 | L2 client isolation, WAN alone, drops RFC 1918, ULA, and router admin |

Cross-VLAN discovery and Matter-over-Thread require L3-aware forwarding without bridging broadcast domains:
- Multicast DNS reflector -> Avahi (`enable-reflector=yes`) or router gateway reflects named VLAN pairs for AirPlay, AirPrint, HomeKit, Matter
- Service allowlist -> permit `_matter._tcp`, `_matterc._udp`, `_meshcop._udp`, `_airplay._tcp`, `_ipp._tcp`, and `_hap._tcp` on the reflector
- Thread Border Routers -> advertise Off-Mesh Routable (OMR) ULA `/64` prefixes via ICMPv6 RA Route Information Options (RFC 4191)
- Cross-VLAN Matter routing -> RA RIOs stop at L3 boundaries; propagate Thread OMR prefixes via router RIO or static IPv6 routes without NAT66
- RIO readback -> `ipconfig getra <device>` on commissioner VLAN lists Thread OMR prefix under `route info option (24)`

Switch and AP multicast controls cut airtime waste and block first-hop spoofing:
- IGMP and MLD Snooping -> enable one active IGMP and MLD Querier per VLAN to refresh switch group tables before expiry
- IPv6 MLD Snooping pitfall -> switches must exempt solicited-node multicast (`ff02::1:ff00:0/104`) from RFC 4541 drops or NDP fails
- Multicast-to-Unicast -> AP conversion transmits subscribed streams at unicast PHY rates in place of lowest basic rate
- Rule order -> new VLAN SVIs route inter-VLAN traffic by default; place narrow allows (DNS 53, scoped hosts) ahead of RFC 1918 and ULA drops
- Trunk hardening -> set unused native VLAN (never VLAN 1 or Management), disable DTP, prune allowed VLANs, and shut down unused switch ports
- Spanning Tree guards -> pin core root bridge (`priority 4096`); place Root Guard on distribution, Loop Guard on trunks, BPDU Guard on access
- IPv6 neighbor cache -> inspect `ip -j -6 neigh` (`STALE`, `PROBE`, `FAILED`) and raise `net.ipv6.neigh.default.gc_thresh1/2/3` on dense VLANs
- L2 first-hop defense -> enable DHCP Snooping before DAI and IPv6 RA Guard (RFC 6105, RFC 7113) on access ports; trust router uplinks alone
- DAI static hosts -> add static ARP ACLs for non-DHCP servers, NAS, and printers and set per-port ARP rate limits, or DAI drops their ARP
- Segmentation proof -> run allow and block probes from every zone to confirm IoT and Guest cannot reach gateway admin, RFC 1918, or ULA
- Service priority -> `networksetup -listnetworkserviceorder` and `networksetup -ordernetworkservices <service>...` keep Ethernet above Wi-Fi
- Out-of-band safety -> open a dedicated Ethernet management port or serial console before VLAN or DHCP edits that can drop admin paths

## [03]-[IDENTITY]

Authoritative local DNS maps stable hostnames to reserved IPv4 and IPv6 ULA addresses without colliding with mDNS or public TLDs:
- Local domain -> `home.arpa` (RFC 8375) for home LANs or ICANN-reserved `.internal` for labs; never `.local` (RFC 6762) or unreserved `.lan`
- Dynamic registration -> pair DHCP with Unbound, dnsmasq, or CoreDNS to publish `A`, `AAAA`, `in-addr.arpa`, and `ip6.arpa` records

Use `references/tailscale.md` for Split DNS and MagicDNS resolution of local domains.

Per-network MAC randomization preserves Wi-Fi privacy while keeping home DHCP reservations pinned to one address:

| [INDEX] | [PLATFORM]                 | [RESERVATION_SAFE]       | [BREAKS_LEASES]           | [HARDWARE_MAC]   |
| :-----: | :------------------------- | :----------------------- | :------------------------ | :--------------- |
|  [01]   | Apple (macOS 15+, iOS 18+) | `Fixed` (WPA2/3 default) | `Rotating` (2-week cycle) | `Off`            |
|  [02]   | Android                    | `Use randomized MAC`     | Non-persistent mode       | `Use device MAC` |
|  [03]   | Windows 11                 | `On` (per network)       | `Change daily`            | `Off`            |

`network.py lan` joins DHCP leases, ARP and NDP neighbors, OUI vendors, PTR and mDNS names, Bonjour models and services, and device classes into one baseline-diffed inventory:

```bash
uv run --no-config --locked --script scripts/network.py lan --active --save <inventory>.json
uv run --no-config --locked --script scripts/network.py lan --no-dns --baseline <inventory>.json
```

Fields and findings deciding classification and drift:
- `ipv6_ra` -> parsed `ipconfig getra` flags (`managed_flag`, `other_flag`), `rdnss`, GUA and ULA `prefixes`, and RFC 4191 `routes`
- `hosts[].device_class` and `class_counts` -> classifies hosts (`gateway`, `workstation`, `mobile`, `tv_media`, `iot`, `infrastructure`, `unknown`)
- `hosts[].role` `randomized_unknown` or `unknown` -> host to identify via `model`, `services`, or DHCP log, then name and reserve
- `hosts[].private_mac` true -> locally administered unicast MAC (`0x02` bit set, second hex digit `2`, `6`, `A`, or `E`) with no OUI vendor
- `findings` `private_mac_hosts` -> hosts using randomized MACs; set trusted devices to `Fixed` per-SSID before assigning reservations
- `findings` `non_rfc8375_domain` -> DHCP advertises `.local` or an unreserved local domain outside `home.arpa` and `.internal`
- `findings` `gateway_mac_changed` -> `high` when `--baseline` `diff.mac_changed` hits gateway IP; confirm router swap or inspect for ARP spoofing
- `diff` -> `added`, `removed`, `ip_changed`, `mac_changed`, and `renamed` rows against `--baseline`
- `--active` -> refreshes neighbors through `sudo -n nmap -sn -PR` over the active private subnet of `/22` or smaller alone

Direct reads and macOS traps outside the script:
- Neighbor caches -> unprivileged `arp -a` returns empty on macOS; read caches via `sudo -n arp -an` and `sudo -n ndp -an`
- ARP zero-padding on macOS -> `arp -an` strips leading zeros (`18:c:7a`); zero-pad octets to 2 digits before `tshark -G manuf` OUI lookup
- Bonjour inspection -> `dns-sd -B _services._dns-sd._udp local.` and `dns-sd -Z` never exit; bound execution time
- Owned-subnet discovery -> `nmap --script=broadcast-dns-service-discovery,broadcast-upnp-info -oX - | yq -p xml -o json` lists mDNS and UPnP
- Reservation proof -> `sudo ipconfig set <device> DHCP` renews lease, `ipconfig getpacket <device>` reads IP, `lan --baseline` proves `ip_changed`

Wake-on-LAN and out-of-band access keep sleeping or misconfigured hosts reachable:
- Wake-on-LAN on macOS -> `pmset -a womp 1` enables Ethernet magic-packet wake (UDP port 9) from sleep, not cold shutdown
- Apple Silicon sleep -> raw Wi-Fi magic packets fail in deep sleep; use Ethernet or a same-VLAN Bonjour Sleep Proxy (Apple TV, HomePod, awake Mac)
- Cross-VLAN Wake-on-LAN -> wake targets via router WoL proxy or scoped directed broadcast in place of bridging VLANs
- Out-of-band control -> place IPMI, Redfish BMCs, IP-KVMs, and serial consoles strictly on Management VLAN with zero WAN exposure

## [04]-[SWITCHING]

Link medium choice balances power draw, thermal envelope, latency, and cable reach:

| [INDEX] | [MEDIUM]         | [POWER]     | [LATENCY]   | [REACH]      | [ROLE]                                 |
| :-----: | :--------------- | :---------- | :---------- | :----------- | :------------------------------------- |
|  [01]   | 2.5G / 5GBASE-T  | 0.5–2.5 W   | ~1–2 µs     | 100 m Cat5e+ | Wi-Fi 7 APs, multi-gig workstations    |
|  [02]   | 10GBASE-T (RJ45) | 2–5 W/port  | ~2.0–2.6 µs | 100 m Cat6A  | Structured copper, hot in SFP+ cages   |
|  [03]   | SFP+ passive DAC | <0.5 W/port | ~0.1–0.3 µs | 5–7 m twinax | Intra-rack router, switch, NAS links   |
|  [04]   | SFP+ 10GBASE-SR  | ~0.7–1 W    | ~0.1–0.3 µs | 300–400 m    | OM3/OM4 fiber trunks, isolated uplinks |

- Copper cabling -> use solid pure copper Cat6 or Cat6A, never copper-clad aluminum (CCA), for PoE safety and 10G noise margins
- SFP+ RJ45 transceivers -> draw 2.3–2.8 W above SFF-8431 Level 1 (`1.0 W`) and Level 2 (`1.5 W`) limits; use native 10GBASE-T, DAC, or fiber

Link aggregation and SMB Multichannel solve distinct throughput problems:
- LACP (IEEE 802.1AX / 802.3ad) -> hashes per flow tuple for multi-client throughput and failover, and caps any single TCP flow at one link's rate
- SMB 3.0+ Multichannel -> stripes one transfer across parallel TCP channels over same or distinct subnets, or single-NIC RSS queues
- Matching link speeds -> macOS stripes NICs at equal speeds alone; mismatched speeds (10G, 1G) use fastest NIC with failover
- Unbonded storage NICs -> omit LACP on multi-NIC NAS links for SMB striping and drop secondary gateways; LACP hides separate paths
- SMB Multichannel on macOS -> on by default (`mc_on=yes`); set `mc_prefer_wired=yes` under `[default]` in `/etc/nsmb.conf` to prefer Ethernet
- Active channel inspection -> `smbutil multichannel -a -f JSON` prints channel counts, interface types, and negotiated speeds per mounted share

Power over Ethernet budgeting prevents AP brownouts under peak radio load:

| [INDEX] | [STANDARD]     | [PSE_MAX] | [PD_USABLE] | [TARGET]                                    |
| :-----: | :------------- | :-------- | :---------- | :------------------------------------------ |
|  [01]   | 802.3af (PoE)  | 15.4 W    | 12.95 W     | Basic cameras, VoIP, sensors                |
|  [02]   | 802.3at (PoE+) | 30 W      | 25.5 W      | Dual-band APs, pan-tilt cameras             |
|  [03]   | 802.3bt Type 3 | 60 W      | 51 W        | Tri-band Wi-Fi 7 APs, powered mini-switches |
|  [04]   | 802.3bt Type 4 | 90 W      | 71.3 W      | High-power switches, multi-radio outdoor    |

- PoE switch budget -> enable LLDP-MED negotiation and keep summed peak PD draw below switch total PoE wattage
- Jumbo Frames (MTU 9000) -> isolate on dedicated storage VLANs alone; keep MTU 1500 on client, Wi-Fi, and WAN VLANs where TSO and GRO saturate 10G
- IEEE 802.3x Flow Control -> disable on mixed-speed switches; slow-port PAUSE frames cause head-of-line blocking and fight TCP congestion control
- IEEE 802.3az EEE -> disable on 2.5G and 10GBASE-T storage and low-latency ports to eliminate Low-Power Idle wake jitter and link drops

## [05]-[EXPOSURE]

`network.py audit` reports listening sockets and host firewall state alongside findings `lan_wildcard_listeners` and `app_firewall_disabled`:
- `listeners.lan_or_wildcard` -> process reachable from LAN and overlay networks, rebound to `127.0.0.1` or `[::1]` when local clients alone connect
- Privileged socket read -> `sudo -n lsof -nP -iTCP -sTCP:LISTEN` and `sudo -n lsof -nP -iUDP` expose `launchd`, `mDNSResponder`, and system daemons
- Linux socket read -> `sudo -n ss -tulnp` lists TCP and UDP listeners with owning PIDs, as unprivileged `ss` hides root processes
- Application Firewall readback -> `/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate --getstealthmode --getblockall --getallowsigned`
- Application Firewall enable -> `sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on`
- Packet filter readback -> `sudo -n pfctl -s info`, `sudo -n pfctl -a '*' -sr` (includes `com.apple/*`), or Linux `sudo -n nft list ruleset`
- Linux host sysctls -> set `rp_filter=1` (keep `2` on Tailscale routers), `accept_redirects=0`, `send_redirects=0`, `accept_source_route=0`
- Linux SLAAC and SYN guards -> set `tcp_syncookies=1` and keep `net.ipv6.conf.*.accept_ra` enabled on SLAAC hosts (`0` breaks IPv6 discovery)
- Gateway exposure -> disable UPnP IGD, WPS, and WAN remote admin; block NAT-PMP and PCP on IoT, Guest, Camera, and untrusted VLANs
- Scoped port mapping -> permit NAT-PMP or PCP on Trusted VLAN alone when native IPv6 or static UDP forwarding cannot serve direct P2P
- Management plane -> bind router, switch, AP, and BMC HTTPS and SSH interfaces to Management VLAN or Tailscale alone
- Firmware and forwards -> keep router, switch, and AP firmware current and delete stale port forwards

Use `references/virtual-and-containers.md` for Docker and Podman firewall isolation. Use `references/tailscale.md` for Tailscale Serve, Funnel, SSH, Grants, and `tscli` exposure audits.
