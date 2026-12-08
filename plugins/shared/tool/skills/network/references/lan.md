# [LAN]

LAN organization gives each device a stable address, a name, and a segment by trust, and exposure reads prove what each host and tailnet node serves.

## [01]-[INVENTORY]

`network.py lan` joins the DHCP lease, ARP and NDP neighbors, OUI vendors, PTR and mDNS names, and Bonjour services into one host table, and `--save` with `--baseline` tracks drift between runs:

```bash
uv run --locked --script scripts/network.py lan --active --save <inventory>.json
uv run --locked --script scripts/network.py lan --no-dns --baseline <inventory>.json
```

Fields deciding each row:
- `hosts[].role` `randomized_unknown` or `unknown` -> device to identify, name, and reserve
- `hosts[].private_mac` true -> locally administered MAC with no vendor, its address changing per SSID or per rotation
- `hosts[].zone` against `allocation_plan` -> device outside its role's block, moved by a reservation
- `diff` -> `added`, `removed`, `ip_changed`, `mac_changed`, and `renamed` rows against the baseline
- `--active` refreshes neighbors through `nmap -sn -PR` over the interface's own private subnet alone, and passive runs list hosts the ARP cache holds

Direct reads past the script's table:
- `ipconfig getpacket <device>` prints lease fields (`yiaddr`, `router`, `domain_name_server`, `lease_time`, `domain_name`) with no sudo
- Unprivileged `arp -a` returns empty on macOS, and neighbor reads take `sudo -n arp -an` and `sudo -n ndp -an`
- `arp -an` on macOS strips leading zeros from MAC octets (`18:c:7a`), so octets pad to 2 digits before `tshark -G manuf` lookups
- Second hex digit `2`, `6`, `A`, or `E` of a MAC marks a locally administered address
- `dns-sd -B _services._dns-sd._udp local.` lists Bonjour service types and never exits, so a bounded run reads it
- `nmap -sn --script=broadcast-dns-service-discovery,upnp-info -oX - <own cidr>` lists mDNS and UPnP services on the own subnet

## [02]-[ADDRESSING]

Addresses follow one block per role, reservations outside the DHCP pool, keyed by MAC on the router:
- Private Wi-Fi Address `Fixed` keeps one MAC per SSID on macOS, iOS, and iPadOS, so reservations hold with privacy on, and `Rotating` breaks them
- Subnets other than `192.168.0.0/24` and `192.168.1.0/24` stay clear of remote networks a VPN or tailnet subnet route reaches
- Tailnet subnet routes (`tscli list routes --device <id>`) overlapping a peer's LAN subnet shadow that LAN for the peer
- Local domain `home.arpa` (RFC 8375) stays clear of `.local`, which belongs to mDNS
- Reservation change -> `sudo ipconfig set <device> DHCP` renews the client, `ipconfig getpacket <device>` reading the new lease
- Proof -> `network.py lan --baseline <inventory>.json` with `ip_changed` rows naming each moved device and no `removed` row

## [03]-[SEGMENTS]

VLANs separate devices by trust, and inter-VLAN rules decide what each zone reaches:

| [INDEX] | [ZONE]     | [HOLDS]                      | [REACHES]                      |
| :-----: | :--------- | :--------------------------- | :----------------------------- |
|  [01]   | Trusted    | Macs, phones, tablets        | Every zone                     |
|  [02]   | Servers    | NAS, home servers            | WAN, replies to Trusted        |
|  [03]   | IoT        | TVs, cameras, smart home     | WAN, mDNS reflected to Trusted |
|  [04]   | Guest      | Visitor devices              | WAN alone                      |
|  [05]   | Management | Router, switch, and AP admin | Admin hosts on Trusted         |

- AirPlay, Chromecast, and printer discovery cross VLANs only through an mDNS reflector on the router
- `networksetup -listnetworkserviceorder` reads service priority, `networksetup -ordernetworkservices <service>...` putting wired above Wi-Fi
- VLAN and DHCP edits can cut the router's admin path -> out-of-band path (wired management port, console) open before each edit

## [04]-[EXPOSURE]

`network.py audit` reports listeners, firewall state, and tailnet exposure, each finding naming socket, bind scope, and reachable network:
- `listeners` row in `lan_or_wildcard` -> service reachable from LAN and tailnet, rebound to `127.0.0.1` or `[::1]` where local clients alone read it
- `sudo -n lsof -nP -iTCP -sTCP:LISTEN` lists listeners unprivileged `lsof` hides (`launchd` sockets, Tailscale, `mDNSResponder`)
- `socketfilterfw --getglobalstate --getstealthmode --getblockall --getallowsigned` and `sudo -n pfctl -s info` read firewall state with no write
- `tailscale funnel status --json` -> services published to the internet, `tailscale serve status --json` -> services published to the tailnet
- `tailscale get --json` -> `ssh`, `shields-up`, `advertise-exit-node`, and `advertise-routes` of this node
- `tscli list devices -o json` -> `expires`, `keyExpiryDisabled`, `updateAvailable`, and `tags` per node
- `tscli get policy --json` -> ACLs each tag and user meets
- `tscli get policy preview` -> ACL rules matching a user or `<ip>:<port>`, proving reach before and after a policy edit
- Router readings -> firmware release, remote admin, WPS, UPnP leases, and port forwards
