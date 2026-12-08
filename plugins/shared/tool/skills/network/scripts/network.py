#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "defusedxml", "expression", "msgspec", "psutil", "zeroconf"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Diagnoses, monitors, audits, and organizes macOS and remote Linux network, Wi-Fi, LAN, and Tailscale state."""

from collections.abc import AsyncIterator, Awaitable, Callable, Mapping, Sequence
from datetime import datetime, timedelta, UTC
from pathlib import Path
import re
import sys
from typing import Annotated, Literal
lazy from collections import Counter
lazy from contextlib import AsyncExitStack
lazy import ipaddress
lazy from itertools import groupby, pairwise
lazy import shutil
lazy import signal
lazy import socket
lazy import statistics
lazy import string
lazy import subprocess
lazy import time

import anyio
from cyclopts import App, Parameter
from cyclopts.validators import Number
import msgspec
lazy from anyio.abc import ByteReceiveStream
lazy from anyio.streams.buffered import BufferedByteReceiveStream
lazy import defusedxml.ElementTree
lazy from expression import Error, Ok, Result
lazy import psutil
lazy from zeroconf import ServiceStateChange
lazy from zeroconf.asyncio import AsyncServiceBrowser, AsyncZeroconf

# --- [TYPES] ----------------------------------------------------------------------------

type _Obj = Mapping[str, object]
type _Out[T] = Result[T, str]
type _Route = tuple[_Obj, _Obj, str, Sequence[object], str | None, ipaddress.IPv4Network | None]
type _Severity = Literal["high", "medium", "info"]
type _ScanMode = Literal["active", "cached", "none"]
type _Interface = Annotated[str | None, Parameter(help="Network interface name override (default: active route).")]
type _SavePath = Annotated[Path | None, Parameter(help="Write JSON report snapshot to path.")]
type _BaselinePath = Annotated[Path | None, Parameter(help="Compare against a saved JSON baseline snapshot.")]
type _Targets = Annotated[tuple[str, ...], Parameter(consume_multiple=True, help="Extra or custom ICMP ping targets.")]
type _IntervalMs = Annotated[int, Parameter(validator=Number(gt=0), help="ICMP ping interval in milliseconds.")]

# --- [CONSTANTS] ------------------------------------------------------------------------

_WIFI_CMD = ("/usr/bin/osascript", "-l", "JavaScript", str(Path(__file__).resolve().parent / "wifi.js"))
_WAN_V4, _WAN_V6, _LOOPBACK = "1.1.1.1", "2606:4700:4700::1111", frozenset({"127.0.0.1", "::1", "[::1]", "localhost"})
_LAT_KEYS = ("min_ms", "p50_ms", "avg_ms", "p95_ms", "p99_ms", "max_ms", "jitter_ms", "spike_threshold_ms")
_TCP_SYSCTLS = ("ecn", "ecn_setup_percentage", "l4s", "accurate_ecn", "delayed_ack", "doautorcvbuf", "autorcvbufmax", "autosndbufmax", "path_mtu_discovery", "fastopen", "tso", "sack")
_SYSCTL_KEYS = (*(f"net.inet.tcp.{k}" for k in _TCP_SYSCTLS), "net.classq.fq_codel.enable_l4s", "net.classq.fq_codel.enable_ecn", "kern.ipc.maxsockbuf")
_BONJOUR_A = frozenset({"_airplay._tcp", "_androidtvremote2._tcp", "_companion-link._tcp", "_googlecast._tcp", "_hap._tcp", "_ipp._tcp", "_matter._tcp", "_matterc._udp"})
_BONJOUR_INSPECT = _BONJOUR_A | {"_meshcop._udp", "_nv_shield_remote._tcp", "_printer._tcp", "_raop._tcp", "_smb._tcp", "_spotify-connect._tcp", "_ssh._tcp"}
_REC_LABELS = (*((f"ghz5{k}Width{w}", f"5GHz {lbl} {w}MHz") for k, lbl in (("NonDfs", "non-DFS"), ("Dfs", "DFS")) for w in (80, 160)), ("ghz6Width160", "6GHz 160MHz"))
_LINUX_PROBE = (
    "{ printf '===A===\\n';ip -j addr||echo '[]';printf '\\n===R4===\\n';ip -j -4 route||echo '[]';printf '\\n===R6===\\n';ip -j -6 route||echo '[]';printf '\\n===Q===\\n';tc -j -s qdisc show||echo '[]';"
    'printf \'\\n===N===\\n\';NIC=$(ip -4 route show default|awk \'{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}\');echo "$NIC";printf \'===E===\\n\';[ -n "$NIC" ]&&ethtool -k "$NIC";'
    "printf '===S===\\n';sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max net.core.wmem_max net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle "
    "net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.ipv4.conf.all.rp_filter;printf '===L===\\n';ss -H -tulnp||ss -H -tuln;printf '===D===\\n';cat /proc/net/dev;printf '===SN===\\n';"
    "cat /proc/net/softnet_stat;printf '===CT===\\n';for f in count max buckets;do printf '%s=' \"$f\";cat /proc/sys/net/netfilter/nf_conntrack_$f||echo;done;printf '===F===\\n';nft list tables;"
    "echo '---U---';ufw status;printf '===T===\\n';tailscale status --json; } 2>/dev/null;true"
)
_DEVICE_RULES: tuple[tuple[str, frozenset[str], re.Pattern[str] | None], ...] = (
    ("tv_media", frozenset({"_googlecast._tcp", "_androidtvremote2._tcp", "_nv_shield_remote._tcp"}), re.compile(r"roku|webostv|appletv|chromecast|sonos|homepod|androidtv|\b(?:shield|tv)\b")),
    ("iot", frozenset({"_matter._tcp", "_matterc._udp", "_meshcop._udp", "_hap._tcp", "_ipp._tcp", "_printer._tcp"}), None),
    ("workstation", frozenset({"_ssh._tcp", "_smb._tcp"}), None),
    ("mobile", frozenset(), re.compile(r"\b(?:iphone|ipad|watch|galaxy|pixel|android)\b")),
    ("workstation", frozenset(), re.compile(r"\b(?:macbook|mbp|imac|mac-mini|mac-studio|mac|workstation|thinkpad)\b|desktop-")),
    ("iot", frozenset(), re.compile(r"\b(?:lwip|espressif|tuya|shelly|nest|ring|wyze|ecobee|printer|epson|brother|canon|cctv|camera|nvr)\b|philips hue")),
    ("infrastructure", frozenset(), re.compile(r"\b(?:sagemcom|ubiquiti|unifi|netgear|cisco|aruba|mikrotik|tp-link|synology|qnap|opnsense|pfsense|openwrt)\b")),
    ("tv_media", frozenset({"_airplay._tcp", "_raop._tcp", "_spotify-connect._tcp"}), None),
)
_FINDINGS: frozendict[str, tuple[str, _Severity, str, str]] = frozendict({
    "awdl_active": ("wifi", "high", "AWDL or AirDrop Everyone active; risks 524 ms stalls", 'Set AirDrop `"Contacts Only"`, restart `sharingd`, verify `wdutil info`.'),
    "awdl_periodic_spikes": ("wifi", "high", "Gateway spikes repeat near 524.3 ms AWDL cadence", 'Set `DiscoverableMode` to `"Contacts Only"` and restart `sharingd`.'),
    "wifi_weak_signal": ("wifi", "high", "Signal below -75 dBm roam floor or SNR under 20 dB", "Move closer to AP, add wired backhaul AP, or use Ethernet."),
    "wifi_channel_overlap": ("wifi", "medium", "Current Wi-Fi channel has high or severe overlap", "Run `network.py wifi --scan active` to rank clean 5/6 GHz channels."),
    "wifi_cca_crowded": ("wifi", "medium", "Channel airtime occupancy is at least 50%", "Run `network.py wifi --scan active` to pick a quieter channel."),
    "wifi_rate_fallback": ("wifi", "medium", "PHY rate under 25% of max or 1 NSS at strong RSSI", "Narrow channel width or switch channels; see `references/wifi.md`."),
    "usb3_rf_desense": ("wifi", "medium", "USB 3 peripheral interference triggers CCA desense", "Move unshielded USB 3 hubs from antennas or use shielded cables."),
    "wifi_weak_security": ("wifi", "high", "Wi-Fi uses open or legacy WEP security", "Enable WPA3-SAE with PMF required (or WPA2/WPA3 on legacy SSIDs)."),
    "wifi_bss_color_collision": ("wifi", "medium", "Neighbor shares current Wi-Fi 6 or 7 BSS color", "Enable auto BSS color change or move channels; see `references/wifi.md`."),
    "wifi_roam_candidate": ("wifi", "info", "Same-SSID AP is >=12 dB stronger than active link", "Lower AP Tx power or raise min basic rates; see `references/wifi.md`."),
    "wifi_missing_roam_protocols": ("wifi", "info", "Multi-AP SSID omits 802.11k or 802.11v flags", "Enable 802.11k, 802.11v BTM, and 802.11r FT-SAE; see `references/wifi.md`."),
    "gateway_jitter_or_loss": ("link", "medium", "Sustained gateway tail jitter, bursts, or loss", "Inspect Wi-Fi via `network.py wifi --scan cached` or test Ethernet."),
    "interface_errors": ("link", "medium", "Primary interface reports packet errors or drops", "Measure error delta on both ends and inspect link; see `references/tuning.md`."),
    "local_bandwidth_consumer": ("host", "medium", "Local process transfers >1 MiB/s during test", "Pause bulk transfers before blaming the network for latency or loss."),
    "ipv4_v6_gap": ("wan", "info", "IPv4 ICMP trails IPv6 on clean hop (uncorroborated)", "Corroborate via `diagnose --speed --family-split` and `trip -m json -4|-6`."),
    "ipv6_unreachable": ("wan", "info", "IPv6 WAN target unreachable while IPv4 succeeds", "Verify router IPv6 Passthrough or SLAAC delegation."),
    "bufferbloat": ("wan", "medium", "Responsiveness degraded or loaded RTT >=4x idle", "Enable SQM (CAKE or fq_codel) shaped to 85-95%; see `references/tuning.md`."),
    "ipv4_throughput_penalty": ("wan", "medium", "IPv4 download trails IPv6 by >25% (CGNAT/464XLAT)", "Prefer native IPv6 peering and verify router IPv6 Passthrough."),
    "ecn_disabled_on_path": ("stack", "info", "Host sets `tcp.ecn=1` but path sent `ecn_disabled`", "Test `networkQuality -s -c -f h3,L4S` vs `noL4S` and inspect gateway ECN."),
    "tcp_l4s_disabled": ("stack", "info", "fq_codel L4S enabled while `net.inet.tcp.l4s` is 0", "A/B test `networkQuality -s -c -f h3,L4S` vs `noL4S` before tuning."),
    "slow_local_dns": ("dns", "medium", "Local cached DNS exceeds 1.5x direct WAN UDP RTT", "Inspect router or MagicDNS forwarding vs `q --format=json @1.1.1.1`."),
    "app_firewall_disabled": ("host_security", "medium", "macOS Application Firewall is disabled", "Enable via `sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on`."),
    "lan_wildcard_listeners": ("host_security", "info", "Listening sockets bind LAN or wildcard interfaces", "Rebind dev services to `127.0.0.1` or `[::1]` unless LAN access is required."),
    "private_mac_hosts": ("lan", "info", "LAN hosts use private randomized MAC addresses", "Set Private Wi-Fi Address to Fixed on trusted devices before DHCP reservations."),
    "non_rfc8375_domain": ("lan", "info", "DHCP advertises domain outside `home.arpa`/`.internal`", "Replace `.local` or unreserved TLDs in DHCP with `home.arpa` or `.internal`."),
    "gateway_mac_changed": ("lan", "high", "Default gateway IPv4 MAC changed from baseline", "Confirm router swap or inspect for ARP spoofing; see `references/capture.md`."),
    "tailscale_exit_node_active": ("tailscale", "medium", "Internet routes through a Tailscale exit node", "Retest with exit node off before blaming Wi-Fi; see `references/tailscale.md`."),
    "tailscale_hard_nat_no_ipv6": ("tailscale", "medium", "Symmetric NAT without IPv6 blocks direct UDP", "Enable IPv6, forward UDP 41641, or use Peer Relay; see `references/tailscale.md`."),
    "tailscale_derp_relay": ("tailscale", "medium", "Active or probed Tailscale peers remain on DERP", "Verify UDP 41641 and IPv6 or use Peer Relay; see `references/tailscale.md`."),
    "tailscale_funnel_exposed": ("tailscale", "high", "Tailscale Funnel exposes local services publicly", "Confirm exposure or run `tailscale funnel reset`; see `references/tailscale.md`."),
    "tailscale_ssh_enabled": ("tailscale", "info", "Tailscale SSH server is enabled on this host", "Verify `grants` and top-level `ssh` restrict access; see `references/tailscale.md`."),
    "tailscale_health_warning": ("tailscale", "medium", "Tailscale daemon reported active health warnings", "Inspect `tailscale status` warnings and NAT path; see `references/tailscale.md`."),
    "tailscale_packet_drops": ("tailscale", "medium", "Tailscale metrics report drops or send errors", "Inspect `tailscale metrics print`, buffers, and MSS; see `references/tailscale.md`."),
    "tailscale_key_expiring": ("tailscale", "medium", "Tailscale node keys expired or expire in 30 days", "Re-authenticate user nodes or tag infra; see `references/tailscale.md`."),
    "tailscale_unapproved_routes": ("tailscale", "info", "Advertised Tailscale routes await approval", "Approve routes or add `autoApprovers.routes`; see `references/tailscale.md`."),
    "tailscale_legacy_acls": ("tailscale", "info", "Tailnet policy uses legacy `acls` syntax", "Migrate legacy `acls` to `grants` via `tscli`; see `references/tailscale.md`."),
    "tailscale_permissive_policy": ("tailscale", "info", "Tailnet policy holds wildcard or `danger-all`", "Scope `grants` to `autogroup:member` and `tag:*`; see `references/tailscale.md`."),
    "linux_no_bbr": ("linux", "info", "Linux TCP congestion control is not `bbr`", "Set `net.ipv4.tcp_congestion_control=bbr` with `fq` pacing; see `references/tuning.md`."),
    "linux_no_fq_pacing": ("linux", "info", "Linux default or NIC qdisc is neither `fq` nor `cake`", "Set `net.core.default_qdisc=fq` (or `cake` on WAN edge); see `references/tuning.md`."),
    "linux_udp_gro_off": ("linux", "info", "Default Linux NIC disables `rx-udp-gro-forwarding`", "Run `ethtool -K <nic> rx-udp-gro-forwarding on rx-gro-list off`; see `references/tailscale.md`."),
    "linux_udp_buf_small": ("linux", "info", "Linux `rmem_max` or `wmem_max` is under 7 MiB", "Raise `rmem_max` and `wmem_max` to `>=7340032` for QUIC/WireGuard; see `references/tuning.md`."),
    "linux_no_plpmtud": ("linux", "info", "Linux `tcp_mtu_probing` is disabled (`0`)", "Set `net.ipv4.tcp_mtu_probing=1` to avoid PMTU blackholes; see `references/edge-and-vps.md`."),
    "linux_softnet_drops": ("linux", "medium", "Linux softnet backlog dropped receive packets", "Raise `netdev_max_backlog` and `netdev_budget` or enable RSS/RPS; see `references/tuning.md`."),
    "linux_conntrack_pressure": ("linux", "medium", "Linux conntrack table near limit or undersized", "Raise `nf_conntrack_max` and `buckets` (`max/4`); see `references/edge-and-vps.md`."),
    "linux_wildcard_listeners": ("host_security", "info", "Linux sockets bind non-loopback or wildcard", "Check `nftables` or bind services to loopback/tailnet; see `references/edge-and-vps.md`."),
})

# --- [MODELS] ---------------------------------------------------------------------------


class _Finding(msgspec.Struct, frozen=True):
    layer: str
    severity: _Severity
    code: str
    summary: str
    evidence: str
    action: str


class _DiagBaseline(msgspec.Struct, frozen=True):
    timestamp: str
    stack: _Obj
    latency: tuple[_Obj, ...]
    findings: tuple[_Finding, ...]
    wifi: _Obj | None = None
    speed: _Obj | None = None


class _LanBaseline(msgspec.Struct, frozen=True):
    timestamp: str
    hosts: tuple[_Obj, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [HELPERS]


def _at(obj: object, *keys: str) -> object:
    for key in keys:
        obj = obj.get(key) if isinstance(obj, Mapping) else None
    return obj


def _map(obj: object, *keys: str) -> _Obj:
    return val if isinstance(val := _at(obj, *keys), Mapping) else frozendict()


def _seq(obj: object, *keys: str) -> Sequence[object]:
    return val if isinstance(val := _at(obj, *keys), (list, tuple)) else ()


def _flt(obj: object, *keys: str) -> float | None:
    return float(val) if isinstance(val := _at(obj, *keys), (int, float)) and not isinstance(val, bool) else None


def _int(obj: object, *keys: str) -> int | None:
    return val if isinstance(val := _at(obj, *keys), int) and not isinstance(val, bool) else None


def _str(obj: object, *keys: str) -> str | None:
    return val if isinstance(val := _at(obj, *keys), str) and val else None


def _rx(pat: str, text: str, /) -> str | None:
    return m.group(1) if (m := re.search(pat, text)) is not None else None


def _pint(text: str | None, /) -> int | None:
    return int(float(v)) if text is not None and (v := _rx(r"(-?\d+(?:\.\d+)?)", text)) is not None else None


def _norm_mac(raw: str | None, /) -> str | None:
    parts = raw.strip().lower().split(":") if raw is not None else ()
    return ":".join(p.zfill(2) for p in parts) if len(parts) == 6 and all(1 <= len(p) <= 2 and all(c in string.hexdigits for c in p) for p in parts) else None


def _decode[T](src: _Out[str] | str | bytes, kind: type[T], /) -> _Out[T]:
    try:
        return src if isinstance(src, Error) else (Ok(msgspec.json.decode(raw, type=kind)) if (raw := src.ok if isinstance(src, Ok) else src).strip() else Error("empty JSON"))
    except msgspec.DecodeError as exc:
        return Error(str(exc))


async def _iter_lines(stream: ByteReceiveStream | None, /) -> AsyncIterator[bytes]:
    try:
        buf = BufferedByteReceiveStream(stream) if stream is not None else None
        while buf is not None:
            yield await buf.receive_until(b"\n", 65536)
    except anyio.EndOfStream, anyio.IncompleteRead:
        return


async def _run_cmd(args: Sequence[str], /) -> _Out[str]:
    try:
        done = await anyio.run_process(args, check=False, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        return Error(str(exc))
    return Ok(done.stdout.decode("utf-8", errors="replace")) if done.returncode == 0 else Error(done.stderr.decode("utf-8", errors="replace").strip() or f"exit {done.returncode}")


def _now_iso() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


def _finding(code: str, ev: str, /, *, when: bool = True, severity: _Severity | None = None, summary: str | None = None, action: str | None = None) -> tuple[_Finding, ...]:
    layer, dsev, dsum, dact = _FINDINGS[code]
    return (_Finding(layer, severity or dsev, code, summary or dsum, ev, action or dact),) if when else ()


def _dedupe(*groups: Sequence[_Finding]) -> tuple[_Finding, ...]:
    return tuple(sorted({f.code: f for g in reversed(groups) for f in reversed(g)}.values(), key=lambda f: ({"high": 0, "medium": 1, "info": 2}[f.severity], f.layer, f.code)))


async def _load_baseline[T](path: Path | None, schema: type[T], /) -> _Out[T | None]:
    try:
        return Ok(None) if path is None else _decode(await anyio.Path(path).read_bytes(), schema).map_error(lambda err: f"invalid baseline JSON in {path}: {err}")
    except OSError as exc:
        return Error(f"cannot read baseline {path}: {exc}")


async def _save_snapshot(path: Path | None, payload: object, /) -> _Out[object]:
    try:
        if path is not None:
            await anyio.Path(path).write_bytes(msgspec.json.format(msgspec.json.encode(payload), indent=2) + b"\n")
        return Ok(payload)
    except OSError as exc:
        return Error(f"cannot write snapshot {path}: {exc}")


# --- [STACK_AND_PSUTIL]


async def _resolve_route(override: str | None, /) -> _Out[_Route]:
    r_txt = [r.default_value("") for r in await anyio.amap(_run_cmd, (("route", "-n", "get", "default"), ("route", "-n", "get", "-inet6", "default")))]
    r4, r6 = (frozendict(dict(re.findall(r"(?m)^\s*(gateway|interface):\s*(\S+)", t)), mtu=_pint(_rx(r"(?m)^\s*(?:\d+\s+){6}(\d+)\s+\d+\s*$", t))) for t in r_txt)
    if (iface := override or _str(r4, "interface") or _str(r6, "interface")) is None:
        return Error("no active default IPv4 or IPv6 route found; pass --interface <name>")
    if iface not in (addrs := psutil.net_if_addrs()):
        return Error(f"interface {iface} unavailable")
    va, vm = next(((_str(getattr(a, "address", None)), _str(getattr(a, "netmask", None))) for a in addrs[iface] if getattr(a, "family", None) == socket.AF_INET), (None, None))
    return Ok((r4, r6, iface, addrs[iface], va, ipaddress.IPv4Network(f"{va}/{vm}", strict=False) if va is not None and vm is not None else None))


async def _collect_stack(rt: _Route, /) -> _Obj:
    r4, r6, iface, if_addrs, va, net4 = rt
    cmds = (("scutil", "--dns"), ("scutil", "--proxy"), ("networksetup", "-listnetworkserviceorder"), ("sysctl", *_SYSCTL_KEYS), ("ipconfig", "getpacket", iface), ("ipconfig", "getra", iface))
    dns_r, prx_r, ord_r, sys_r, dhcp_r, ra_r = await anyio.amap(_run_cmd, cmds)
    kv = {k: v.strip() for k, v in re.findall(r"(?m)^([a-z0-9_]+)(?: \([^)]+\): | = )(.+)$", dhcp_r.default_value(""))}
    rtr, dhcp_mac = kv.get("router", "").strip("{}").split(",")[0].strip() or None, _norm_mac(kv.get("chaddr"))
    dns_s = tuple(p.strip() for p in kv.get("domain_name_server", "").strip("{}").split(",") if p.strip())
    dhcp_f = {k: kv.get(s) for k, s in (("ip", "yiaddr"), ("subnet_mask", "subnet_mask"), ("domain_name", "domain_name"), ("dhcp_server", "server_identifier"))}
    dhcp = frozendict(dhcp_f, router=rtr, dns_servers=dns_s, lease_seconds=int(lr, 0) if (lr := kv.get("lease_time", "")).startswith("0x") else _pint(lr), mac=dhcp_mac)
    st, cnt, ipv4, cidr = psutil.net_if_stats().get(iface), psutil.net_io_counters(pernic=True).get(iface), va or _str(dhcp, "ip"), str(net4) if net4 is not None else None
    ipv6 = tuple(dict.fromkeys(u for a in if_addrs if getattr(a, "family", None) == socket.AF_INET6 and (u := str(getattr(a, "address", "")).partition("%")[0]) and not u.lower().startswith("fe80:")))
    ifc = frozendict(cnt._asdict() if cnt is not None else {}, interface=iface, mtu=st.mtu if st is not None else None, ipv4=ipv4, ipv4_cidr=cidr, ipv6=ipv6, mac=dhcp_mac)
    h, r_mac = re.search(r"from\s+([\da-fA-F:]+).*?lifetime\s+(\d+)s.*?flags\s+(0x[\da-fA-F]+)", ra_t := ra_r.default_value("")), _norm_mac(_rx(r"source link-address.*?:\s*([\da-fA-F:]+)", ra_t))
    r_ll, r_lt, m_fl, o_fl = (h.group(1), int(h.group(2)), bool((f := int(h.group(3), 16)) & 0x80), bool(f & 0x40)) if h else (None, None, None, None)
    rdnss, pfxs, rts = (tuple(dict.fromkeys(re.findall(p, ra_t))) for p in (r"rdnss.*?addr:\s*([0-9a-fA-F:]+)", r"prefix info.*?:\s*([0-9a-fA-F:]+/\d+)", r"route info.*?:\s*([0-9a-fA-F:]+/\d+)"))
    ra = frozendict(router_ll=r_ll, router_mac=r_mac, lifetime_s=r_lt, managed_flag=m_fl, other_flag=o_fl, rdnss=rdnss, prefixes=pfxs, routes=rts) if ra_t.strip() else None
    pac = p.strip() if "ProxyAutoConfigEnable : 1" in (pt := prx_r.default_value("")) and (p := _rx(r"ProxyAutoConfigURLString : (.+)", pt)) is not None else None
    proxy = frozendict(http_enabled="HTTPEnable : 1" in pt, https_enabled="HTTPSEnable : 1" in pt, socks_enabled="SOCKSEnable : 1" in pt, pac_url=pac)
    ord_rows = re.findall(r"(?m)^\((\d+|\*)\)\s+(.+?)\n\(Hardware Port:\s*(.+?),\s*Device:\s*([^)]*)\)", ord_r.default_value(""))
    orders = tuple(frozendict(order=None if o == "*" else int(o), name=n.strip(), hardware_port=p.strip(), device=d.strip() or None, disabled=o == "*") for o, n, p, d in ord_rows)
    r_blks = ((b, ns) for b in dns_r.default_value("").partition("(for scoped queries)")[0].split("resolver #")[1:] if (ns := tuple(re.findall(r"nameserver\[\d+\]\s*:\s*(\S+)", b))))
    r_meta = ((b, ns, _rx(r"domain\s*:\s*(\S+)", b), tuple(re.findall(r"search domain\[\d+\]\s*:\s*(\S+)", b))) for b, ns in r_blks)
    r_full = ((ns, d, sd, _rx(r"if_index\s*:.*?\(([^)]+)\)", b), _pint(_rx(r"order\s*:\s*(\d+)", b)), "Supplemental" in b) for b, ns, d, sd in r_meta)
    resolvers = tuple(frozendict(domain=d, nameservers=ns, search_domains=sd, interface=rif, order=ov, supplemental=sup) for ns, d, sd, rif, ov, sup in r_full)
    sysctls = frozendict({k.strip(): num for ln in sys_r.default_value("").splitlines() if ":" in ln for k, _, v in (ln.partition(":"),) if (num := _pint(v)) is not None})
    return frozendict(route_v4=r4, route_v6=r6, interface=ifc, dhcp=dhcp, ipv6_ra=ra, service_order=orders, dns_resolvers=resolvers, proxy=proxy, sysctls=sysctls)


# --- [WIFI]


def _parse_wdutil(res: _Out[str], /) -> _Obj:
    if isinstance(res, Error):
        return frozendict(error=res.error or "wdutil failed")
    secs = dict(zip((p := re.split(r"(?m)^—+\n([A-Z0-9 ]+)\n—+\n", res.ok))[1::2], p[2::2], strict=True))
    w, a, nil = *({k.strip(): v.strip() for k, v in re.findall(r"(?m)^\s{4}([A-Za-z0-9 .]+?)\s+:\s*(.*)$", secs.get(s, ""))} for s in ("WIFI", "AWDL")), {None, "", "n/a", "None"}
    i_s = (("rssi_dbm", "RSSI"), ("noise_dbm", "Noise"), ("cca_pct", "CCA"), ("mcs_index", "MCS Index"), ("nss", "NSS"), ("guard_interval_ns", "Guard Interval"))
    s_s = (("interface", "Interface Name"), ("op_mode", "Op Mode"), ("phy_mode", "PHY Mode"), ("channel_spec", "Channel"), ("security", "Security"), ("btc_mode", "BTC Mode"))
    b_s = (("supports_6e", w, "Supports 6e"), ("awdl_enabled", a, "AWDL Enabled"), ("awdl_real_time", a, "Real Time Mode"))
    l_s = (("faults_last_hour", "WIFI FAULTS LAST HOUR"), ("recoveries_last_hour", "WIFI RECOVERIES LAST HOUR"))
    tbl: dict[str, object] = {**{k: _pint(w.get(v)) for k, v in i_s}, **{k: w.get(v) for k, v in s_s}, **{k: (t[v].lower() == "yes" if v in t else None) for k, t, v in b_s}}
    tbl |= {k: (None if (v := a.get(s)) in nil else v) for k, s in (("awdl_schedule_state", "Schedule State"), ("awdl_channel_sequence", "Channel Sequence"))}
    tbl |= {k: (None if (v := ", ".join(x for ln in secs.get(s, "").splitlines() if (x := ln.strip()))) in nil else v) for k, s in l_s}
    return frozendict(tbl, tx_rate_mbps=float(v) if (v := _rx(r"(-?\d+(?:\.\d+)?)", w.get("Tx Rate", ""))) is not None else None, awdl_airdrop_mode=a.get("AirDrop Disc Mode"), error=None)


def _wifi_metrics(view: _Obj | None, wd: _Obj, /) -> frozendict[str, object]:
    cur, coex = _map(view, "current"), _map(view, "coexistence")
    fb = (("rssi_dbm", cur, "rssi", wd, "rssi_dbm"), ("noise_dbm", cur, "noise", wd, "noise_dbm"), ("cca_pct", wd, "cca_pct", cur, "channelUtilPct"))
    vals = {k: v if (v := _int(a, ka)) is not None else _int(b, kb) for k, a, ka, b, kb in (*fb, ("mcs_index", wd, "mcs_index", cur, "mcsIndex"), ("nss", wd, "nss", cur, "nss"))}
    vals |= {k: _int(cur, s) for k, s in (("channel_util_pct", "channelUtilPct"), ("station_count", "stationCount"), ("ap_max_nss", "apMaxNss"), ("max_link_speed_mbps", "maxLinkSpeedMbps"))}
    rssi, noise, awdl = vals["rssi_dbm"], vals["noise_dbm"], aw if isinstance(aw := wd.get("awdl_enabled"), bool) else None
    snr, tx = v if (v := _int(cur, "snr")) is not None else (None if rssi is None or noise is None else rssi - noise), v if (v := _flt(wd, "tx_rate_mbps")) is not None else _flt(cur, "txRateMbps")
    return frozendict(vals, snr_db=snr, tx_rate_mbps=tx, awdl_enabled=awdl, airdrop_mode=_str(coex, "airDropMode") or _str(wd, "awdl_airdrop_mode"))


async def _collect_wifi(*, mode: _ScanMode = "active", interface: str | None = None, include_scan_lists: bool = True) -> tuple[_Obj, tuple[_Finding, ...]]:
    flags = (("--no-scan",) if mode == "none" else ("--cached",) if mode == "cached" else ()) + (("--interface", interface) if interface is not None else ())
    sw_r, wd_r = await anyio.amap(_run_cmd, ((*_WIFI_CMD, *flags), ("sudo", "-n", "wdutil", "info")))
    wd, (view, err) = _parse_wdutil(wd_r), (dec.ok, None) if isinstance(dec := _decode(sw_r, dict[str, object]), Ok) else (None, dec.error)
    wf, strip = _classify_wifi(view, wd), not include_scan_lists and view is not None and isinstance(view.get("spectrum"), dict)
    trimmed = {**view, "spectrum": {k: v for k, v in _map(view, "spectrum").items() if k not in {"networks", "candidates"}}} if strip and view is not None else None
    raw_cw = b"null" if view is None else msgspec.json.encode(trimmed) if trimmed is not None else sw_r.default_value("").encode("utf-8")
    return frozendict(corewlan=msgspec.Raw(raw_cw), wdutil=wd, findings=wf, corewlan_error=err), wf


# --- [LATENCY_AND_SPEED]


def _summarize_latency(host: str, samples: Sequence[tuple[int, float, float | None]], interval_ms: int, summary: tuple[int, int, float] | None = None, /) -> _Obj:
    ordered, rtts = (o := tuple(sorted(samples, key=lambda item: item[0]))), tuple(item[2] for item in o if item[2] is not None)
    sent, received = (summary[0], summary[1]) if summary is not None else (len(ordered), len(rtts))
    loss = round(summary[2] if summary is not None else (100.0 * (sent - received) / sent if sent else 0.0), 2)
    per: _Obj = frozendict(detected=False, median_interval_ms=None, cv=None, intervals_count=0, awdl_cadence_match=False)
    stats: Mapping[str, float | None] = frozendict((k, None) for k in _LAT_KEYS)
    spikes: tuple[tuple[int, float, float | None], ...] = ordered
    if rtts:
        qs = statistics.quantiles(rtts, n=100, method="inclusive") if len(rtts) >= 2 else None
        p25, p50, p75, p95, p99 = (qs[24], qs[49], qs[74], qs[94], qs[98]) if qs is not None else (rtts[0],) * 5
        thresh, diffs = max(p75 + 3.0 * (p75 - p25), p50 * 3.0), tuple(abs(b - a) for a, b in pairwise(rtts))
        spikes = tuple(item for item in ordered if item[2] is None or item[2] >= thresh)
        onsets = [spikes[0], *(cur for prev, cur in pairwise(spikes) if cur[0] - prev[0] > 1)] if len(spikes) >= 3 else []
        if len(deltas := tuple((b[0] - a[0]) * float(interval_ms) for a, b in pairwise(onsets) if b[0] > a[0])) >= 2 and (med := statistics.median(deltas)) > 0.0:
            cv, awdl = (c := statistics.pstdev(deltas) / med), (512 * 1.024 * 0.8) <= med <= (512 * 1.024 * 1.2) and c <= 0.35
            per = frozendict(detected=(cv <= 0.25 and len(deltas) >= 3) or awdl, median_interval_ms=round(med, 1), cv=round(cv, 3), intervals_count=len(deltas), awdl_cadence_match=awdl)
        stats = {k: round(v, 2) for k, v in zip(_LAT_KEYS, (min(rtts), p50, statistics.fmean(rtts), p95, p99, max(rtts), statistics.fmean(diffs) if diffs else 0.0, thresh), strict=True)}
    grps = (tuple(x for _, x in g) for _, g in groupby(enumerate(spikes), key=lambda p: p[1][0] - p[0]))
    b_rows = ((r, None if (p := max((x[2] for x in r if x[2] is not None), default=None)) is None else round(p, 2), round(len(r) * float(interval_ms), 1)) for r in grps)
    bursts = tuple(frozendict(start_seq=r[0][0], end_seq=r[-1][0], count=len(r), peak_ms=pk, timeouts=sum(x[2] is None for x in r), duration_ms=d) for r, pk, d in b_rows)
    return frozendict(stats, host=host, sent=sent, received=received, loss_pct=loss, spike_count=len(spikes) if rtts else 0, bursts=bursts, periodicity=per)


async def _run_fping(targets: Sequence[str], /, *, count: int | None, interval_ms: int, emit: Callable[[object], Awaitable[None]] | None = None, catch_signals: bool = False) -> tuple[_Obj, ...]:
    if not (unique := tuple(dict.fromkeys(t for t in targets if t))):
        return ()
    samples, summaries, started = {h: list[tuple[int, float, float | None]]() for h in unique}, dict[str, tuple[int, int, float]](), time.monotonic()
    try:
        proc = await anyio.open_process(("fping", "-J", *(("-l",) if count is None else ("-c", str(count))), "-p", str(interval_ms), *unique), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        return tuple(_summarize_latency(h, (), interval_ms, (0, 0, 100.0)) for h in unique)

    async def watch_sig() -> None:
        with anyio.open_signal_receiver(signal.SIGINT, signal.SIGTERM) as sigs:
            await anext(aiter(sigs), None)
            if proc.returncode is None:
                proc.send_signal(signal.SIGINT)

    async with proc, anyio.create_task_group() as tasks:
        if catch_signals:
            tasks.start_soon(watch_sig)
        async for raw in _iter_lines(proc.stdout):
            el = round(time.monotonic() - started, 3)
            match _decode(raw, dict[str, object]).default_value(None):
                case {"resp": {"host": str(h), "seq": int(sq), "rtt": int() | float()}} | {"timeout": {"host": str(h), "seq": int(sq)}} as msg:
                    samples.setdefault(h, []).append((sq, el, val := _flt(msg, "resp", "rtt")))
                case {"summary": {"host": str(h), "xmt": int(xmt), "rcv": int(rcv), "loss": int() | float() as loss}}:
                    summaries[h] = (xmt, rcv, float(loss))
                    continue
                case _:
                    continue
            if emit is not None:
                await emit(frozendict(kind="ping", timestamp=_now_iso(), elapsed_s=el, host=h, seq=sq, rtt_ms=val, timeout=val is None))
        await proc.wait()
        tasks.cancel_scope.cancel()
    return tuple(_summarize_latency(h, samples.get(h, ()), interval_ms, summaries.get(h)) for h in unique)


async def _run_speed(*, run_nq: bool, run_cf: bool, max_seconds: int, interface: str | None) -> _Obj:
    nq: _Obj | None = None
    if run_nq:
        if isinstance(nq_r := _decode(await _run_cmd(("networkQuality", "-s", "-c", "-M", str(max_seconds), *(("-I", interface) if interface is not None else ()))), dict[str, object]), Ok):
            d, o_k = nq_r.ok, ("protocols_seen", "ecn_values", "l4s_enablement")
            dl_m, ul_m, br = (round(v / s, 2) if (v := _flt(d, k)) is not None else None for k, s in (("dl_throughput", 1e6), ("ul_throughput", 1e6), ("base_rtt", 1.0)))
            dl_rm, ul_rm, ep = *(round(v, 1) if (v := _flt(d, k)) is not None else None for k in ("dl_responsiveness", "ul_responsiveness")), _str(d, "test_endpoint")
            p_dl, p_ul = (round(mv, 2) if (mv := max((v for x in _seq(d, f"lud_self_{s}_h2_req_resp") if (v := _flt(x)) is not None), default=None)) is not None else None for s in ("dl", "ul"))
            pr, ec, l4 = (max(((str(x), _flt(v) or 0.0) for x, v in _map(d, "other", s).items()), key=lambda p: p[1], default=(None, 0.0))[0] for s in o_k)
            nq = frozendict(dl_mbps=dl_m, ul_mbps=ul_m, base_rtt_ms=br, dl_rpm=dl_rm, ul_rpm=ul_rm, peak_dl_ms=p_dl, peak_ul_ms=p_ul, protocol=pr, ecn=ec, l4s=l4, endpoint=ep, error=None)
        else:
            nq = frozendict(error=nq_r.error)

    async def cf(fam: str, /) -> _Obj:
        if isinstance(cf_r := _decode(await _run_cmd(("cfspeedtest", "-o", "json", f"--{fam}", "-n", "2", "-m", "10m")), dict[str, object]), Error):
            return frozendict(family=fam, error=cf_r.error)
        rows = [_map(item) for item in _seq(cf_r.ok, "speed_measurements")]
        dl, ul = (max(((_int(r, "payload_size") or 0, m) for r in rows if r.get("test_type") == k and (m := _flt(r, "median")) is not None), default=(0, None))[1] for k in ("Download", "Upload"))
        avg_ms, dl_m, ul_m = (round(v, 2) if v is not None else None for v in (_flt(cf_r.ok, "latency_measurement", "avg_latency_ms"), dl, ul))
        return frozendict(family=fam, ip=_str(cf_r.ok, "metadata", "ip"), colo=_str(cf_r.ok, "metadata", "colo"), avg_latency_ms=avg_ms, dl_mbps=dl_m, ul_mbps=ul_m, error=None)

    return frozendict(network_quality=nq, cloudflare_v4=await cf("ipv4") if run_cf else None, cloudflare_v6=await cf("ipv6") if run_cf else None)


# --- [TAILSCALE]


def _is_key_expiring(val: object, /, *, now: datetime, expired: bool = False, disabled: bool = False) -> bool:
    dt = _decode(f'"{val}"', datetime).default_value(None) if isinstance(val, str) and val and not val.startswith("0001-") else None
    return not disabled and (expired or (dt is not None and dt.year > 1 and dt.astimezone(UTC) <= now + timedelta(days=30)))


async def _collect_tailscale(*, include_dns: bool = True) -> tuple[_Obj, msgspec.Raw | None, tuple[_Obj, ...]]:
    if shutil.which("tailscale") is None:
        return frozendict(state="not_installed"), None, ()
    ts_c = ("status --json", "netcheck --format json-line", "get --json", "metrics print", "serve status --json", "funnel status --json", "lock status --json")
    st_r, nc_r, get_r, met_r, sv_r, fn_r, lk_r, *dns_rest = await anyio.amap(_run_cmd, [("tailscale", *s.split()) for s in (*ts_c, *(("dns status --json",) if include_dns else ()))])
    if isinstance(st_out := _decode(st_r, dict[str, object]), Error):
        return frozendict(state="error", error=st_out.error), None, ()
    st, (nc, cfg, sv, fn, lk) = st_out.ok, tuple(_decode(r, dict[str, object]).default_value({}) for r in (nc_r, get_r, sv_r, fn_r, lk_r))
    dns_raw = msgspec.Raw(dns_rest[0].ok.encode("utf-8")) if dns_rest and isinstance(dns_rest[0], Ok) and dns_rest[0].ok.strip() else None
    m_rows = re.findall(r'(?m)^tailscaled_([a-z0-9_]+?)(?:_total|_packets)?(?:\{[a-zA-Z0-9_]+="([^"]+)"\})?\s+(-?\d+(?:\.\d+)?)$', met_r.default_value(""))
    sc = {n: int(float(v)) for n, lbl, v in m_rows if not lbl}
    bks = {k: frozendict({lbl: int(float(v)) for n, lbl, v in m_rows if lbl and n == k}) for k in ("inbound_bytes", "outbound_bytes", "inbound_dropped", "outbound_dropped")}
    metrics = frozendict(bks, advertised_routes=sc.get("advertised_routes", 0), approved_routes=sc.get("approved_routes", 0), home_derp_region_id=sc.get("home_derp_region_id")) if m_rows else None
    p_keys = ("OS", "CurAddr", "PeerRelay", "Relay", "Online", "Active", "ExitNode", "Tags", "AllowedIPs", "RxBytes", "TxBytes", "LastHandshake", "KeyExpiry", "Expired")
    p_snake, now, peers_l = tuple((k, re.sub(r"(?<=[a-z])(?=[A-Z])", "_", k).lower()) for k in p_keys), datetime.now(UTC), list[_Obj]()
    for n in (_map(v) for v in _map(st, "Peer").values()):
        dns_n, ips = (_str(n, "DNSName") or "").rstrip("."), _seq(n, "TailscaleIPs")
        name = dns_n.partition(".")[0] or _str(n, "HostName") or (str(ips[0]) if ips else "unknown")
        pc_s = "offline" if not n.get("Online") else "idle" if not n.get("Active") else ("direct" if n.get("CurAddr") else "peer_relay" if n.get("PeerRelay") else "derp")
        peers_l.append(frozendict({s: n.get(k) for k, s in p_snake}, ips=n.get("TailscaleIPs"), name=name, dns_name=dns_n or None, path_class=pc_s))
    peers_t = tuple(sorted(peers_l, key=lambda p: (p["online"] is not True, p["active"] is not True, str(p["name"]))))
    cnts, reg = Counter(str(p["path_class"]) for p in peers_t if p["online"] is True), _map(nc, "RegionLatency")
    top_reg = frozendict({k: round(v / 1e6, 2) for k, v in sorted(((str(k), v) for k, v in reg.items() if isinstance(v, int) and not isinstance(v, bool)), key=lambda p: p[1])[:5]})
    sv_ep = tuple(sorted({str(k) for m in (_map(sv, "TCP"), _map(sv, "Web")) for k in m}))
    exp_d = frozendict(serve=sv_ep, funnel=tuple(sorted({str(k) for m in (_map(sv, "AllowFunnel"), _map(fn, "AllowFunnel")) for k, v in m.items() if v is True})))
    exp_self, pc = ("self",) if _is_key_expiring(_str(st, "Self", "KeyExpiry"), now=now) else (), frozendict({k: cnts[k] for k in ("direct", "peer_relay", "derp", "idle")})
    exp_peers = (*exp_self, *(str(p["name"]) for p in peers_t if _is_key_expiring(p["key_expiry"], now=now, expired=p["expired"] is True)))
    peer_d = frozendict(online=sum(p["online"] is True for p in peers_t), active=cnts["direct"] + cnts["peer_relay"] + cnts["derp"], expiring=exp_peers, counts=pc)
    ex_a = str(ex_ips[0]) if (ex_ips := _seq(st, "ExitNodeStatus", "TailscaleIPs")) else _str(st, "ExitNodeStatus", "ID")
    lk_v, hw, st_s = lk_on if isinstance(lk_on := lk.get("Enabled"), bool) else None, tuple(str(x) for x in _seq(st, "Health")), _str(st, "BackendState") or "Unknown"
    return frozendict(state=st_s, exit_node=ex_a, lock_enabled=lk_v, prefs=cfg, netcheck=nc, exposure=exp_d, peers=peer_d, derp_regions_ms=top_reg, metrics=metrics, warnings=hw), dns_raw, peers_t


async def _probe_ts_peer(peer: str, target: str, /) -> _Obj:
    res = await _run_cmd(("tailscale", "ping", "--c", "5", target))
    scales, rx = {"ns": 1e-6, "\u00b5s": 1e-3, "\u03bcs": 1e-3, "us": 1e-3, "ms": 1.0, "s": 1000.0}, r"^pong from \S+ \([^)]+\) via (\S+) in (\d+(?:\.\d+)?)(ns|\u00b5s|\u03bcs|us|ms|s)$"
    if not (pongs := tuple((m.group(1), round(float(m.group(2)) * scales[m.group(3)], 2)) for ln in res.default_value("").splitlines() if (m := re.match(rx, ln.strip())) is not None)):
        err = res.error if isinstance(res, Error) else (res.ok.strip() or "no pong received")
        return frozendict(peer=peer, target=target, ok=False, path="unreachable", endpoint=None, rtt_ms=None, attempts=0, upgraded_from_derp=False, error=err)
    route, rtt = pongs[-1]
    path = "derp" if route.startswith("DERP(") else "peer_relay" if route.startswith("peer-relay") else ("direct_ipv6" if route.startswith("[") else "direct_ipv4")
    upg = any(r.startswith("DERP(") for r, _ in pongs[:-1]) and path != "derp"
    return frozendict(peer=peer, target=target, ok=True, path=path, endpoint=route, rtt_ms=rtt, attempts=len(pongs), upgraded_from_derp=upg, error=None)


async def _collect_ts_api() -> _Obj:
    if shutil.which("tscli") is None:
        return frozendict(error="tscli not installed")
    dev_r, dns_r, pol_r = await anyio.amap(_run_cmd, [("tscli", *s.split()) for s in ("list devices --all -o json", "get dns configuration -o json", "get policy --json")])
    if isinstance(dev_r, Error) and isinstance(dns_r, Error) and isinstance(pol_r, Error):
        return frozendict(error=dev_r.error or dns_r.error or pol_r.error or "tscli failed")
    devs, dns_c, pol = [_map(x) for x in _decode(dev_r, list[object]).default_value([])], _decode(dns_r, dict[str, object]).default_value({}), _decode(pol_r, dict[str, object]).default_value({})
    grants, named, now = [_map(g) for g in _seq(pol, "grants")], [((_str(d, "name") or "").partition(".")[0] or (_str(d, "hostname") or "unknown"), d) for d in devs], datetime.now(UTC)
    unauth, outd = tuple(n for n, d in named if d.get("authorized") is False), tuple(n for n, d in named if d.get("updateAvailable") is True)
    exp = tuple(n for n, d in named if _is_key_expiring(d.get("expires"), now=now, disabled=bool(d.get("keyExpiryDisabled"))))
    pend = tuple(n for n, d in named if {str(x) for x in _seq(d, "advertisedRoutes")} - {str(x) for x in _seq(d, "enabledRoutes")})
    wild = any(any(str(x) == "*" for x in _seq(g, "src")) and any(str(x) == "*" for x in _seq(g, "dst")) for g in grants)
    d_all, owners = "autogroup:danger-all" in pol_r.default_value(""), tuple(sorted(str(k) for k in _map(pol, "tagOwners")))
    dev_d = frozendict(total=len(devs), tagged=sum(bool(d.get("tags")) for d in devs), unauthorized=unauth, expiring=exp, pending_routes=pend, outdated=outd)
    pol_d = frozendict(uses_grants=bool(grants), uses_legacy_acls=bool(pol.get("acls")), has_ssh_rules=bool(pol.get("ssh")), has_wildcard_grant=wild, has_danger_all=d_all, tag_owners=owners)
    return frozendict(devices=dev_d, dns=dns_c, policy=pol_d, error=None)


# --- [DNS_POSTURE_AND_BONJOUR]


async def _probe_dns(label: str, server: str, query: str, expected: str, /, *, rrtype: str = "A", reverse: bool = False, query_timeout: str = "2s") -> _Obj:
    cmd = ("q", "--format=json", f"--timeout={query_timeout}", *(("-x",) if reverse else ()), rrtype, query, *((f"@{server}",) if server != "system" else ()))
    if isinstance(rows := _decode(await _run_cmd(cmd), list[object]), Error) or not rows.ok:
        err = rows.error if isinstance(rows, Error) else "empty q response"
        return frozendict(label=label, server=server, query=query, cached_expectation=expected, time_ms=None, rcode=None, answers=(), error=err)
    row, reply = _map(rows.ok[0]), _map(replies[0]) if (replies := _seq(rows.ok[0], "replies")) else frozendict()
    answers = tuple(val for ans in _seq(reply, "answer") for k in ("a", "aaaa", "ptr", "cname") if (val := _str(ans, k)) is not None)
    t_ms = round(t_ns / 1e6, 2) if (t_ns := _flt(row, "time")) is not None else None
    return frozendict(label=label, server=_str(row, "server") or server, query=query, cached_expectation=expected, time_ms=t_ms, rcode=_int(reply, "rcode"), answers=answers, error=None)


async def _collect_host_posture() -> tuple[_Obj, _Obj]:
    tcp_cmd, udp_cmd = ("lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcunPT"), ("lsof", "-nP", "-iUDP", "-F", "pcunPT")
    fw_c = ("/usr/libexec/ApplicationFirewall/socketfilterfw", "--getglobalstate", "--getstealthmode", "--getblockall", "--getallowsigned")
    fw_r, pf_r, tcp, udp = await anyio.amap(_run_cmd, (fw_c, ("sudo", "-n", "pfctl", "-s", "info"), ("sudo", "-n", *tcp_cmd), ("sudo", "-n", *udp_cmd)))
    if not (priv := isinstance(tcp, Ok) and isinstance(udp, Ok)):
        tcp, udp = await anyio.amap(_run_cmd, (tcp_cmd, udp_cmd))
    fw_ok, t, pt = isinstance(fw_r, Ok), fw_r.default_value("").lower(), pf_r.default_value("").lower()
    fp1 = (("app_firewall_enabled", ("state = 1", "state = 2", "firewall is enabled")), ("stealth_mode", ("stealth mode is on", "stealth mode enabled")))
    fp2 = (("block_all", ("block all state set to enabled", "block all incoming connections")), ("allow_signed_builtin", ("built-in signed software enabled",)))
    fw_f = {k: any(p in t for p in pats) if fw_ok else None for k, pats in (*fp1, *fp2, ("allow_signed_downloaded", ("downloaded signed software enabled",)))}
    fw = frozendict(fw_f, pf_enabled=("status: enabled" in pt) if isinstance(pf_r, Ok) else None, error=fw_r.error if isinstance(fw_r, Error) else None)
    blks = ((p, lns[0], lns) for p, r in (("tcp", tcp), ("udp", udp)) for blk in f"\n{r.default_value('')}".split("\np")[1:] if (lns := blk.splitlines()))
    meta = ((p, int(p0) if p0.isdigit() else 0, next((s[1:] for s in lns if s.startswith("c")), ""), next((s[1:] for s in lns if s.startswith("u")), ""), lns) for p, p0, lns in blks)
    ends = ((p, c, i, u, h, pr) for p, i, c, u, lns in meta for s in lns if s.startswith("n") and "->" not in s and s != "n*:*" and ":" in s for h, _, pr in (s[1:].rpartition(":"),))
    u_s = {frozendict(protocol=p, process=c, pid=i, user=u, address=h, port=int(r) if r.isdigit() else None, scope="loopback" if h in _LOOPBACK else "lan_or_wildcard") for p, c, i, u, h, r in ends}
    socks = tuple(sorted(u_s, key=lambda r: (str(r["scope"]), str(r["protocol"]), _int(r, "port") or 0, str(r["process"]))))
    exp, lo = tuple(s for s in socks if s["scope"] == "lan_or_wildcard"), tuple(s for s in socks if s["scope"] == "loopback")
    return fw, frozendict(privileged=priv, loopback_count=len(lo), lan_or_wildcard_count=len(exp), lan_or_wildcard=exp, loopback=lo)


async def _collect_bonjour(iface_ip: str | None = None, /, *, wait_s: float = 0.4) -> tuple[tuple[str, ...], frozendict[str, tuple[str, ...]], frozendict[str, str]]:
    found, hsvcs, hmods = set[tuple[str, str]](), dict[str, set[str]](), dict[str, str]()

    def on_chg(zeroconf: object, service_type: str, name: str, state_change: ServiceStateChange) -> None:
        if zeroconf and state_change is not ServiceStateChange.Removed:
            found.add((service_type, name))

    async with AsyncZeroconf(interfaces=[iface_ip]) if iface_ip is not None else AsyncZeroconf() as azc:
        await azc.zeroconf.async_wait_for_start()
        browser = AsyncServiceBrowser(azc.zeroconf, ["_services._dns-sd._udp.local.", *(f"{s}.local." for s in sorted(_BONJOUR_INSPECT))], handlers=[on_chg])
        await anyio.sleep(wait_s)
        await browser.async_cancel()
        svc_types = {n.removesuffix(".local.") for s, n in found if s == "_services._dns-sd._udp.local."}
        infos = await anyio.amap(lambda p: azc.async_get_service_info(p[0], p[1], timeout=250), ordered := sorted(p for p in found if p[0] != "_services._dns-sd._udp.local."))
    for stype, info in ((s, i) for (s, _), i in zip(ordered, infos, strict=True) if i is not None):
        svc_types.add(svc := stype.removesuffix(".local."))
        srv = (info.server.rstrip(".").lower(),) if info.server is not None and info.server else ()
        keys = (*(ip for ip in info.parsed_addresses() if ip not in _LOOPBACK and not ip.lower().startswith("fe80:")), *srv)
        props = {k.decode("utf-8", "replace"): v.decode("utf-8", "replace") for k, v in info.properties.items() if v is not None}
        parts, md = tuple(dict.fromkeys(p for k in ("manufacturer", "integrator", "model") if (p := props.get(k)) is not None and p)), props.get("md")
        model = " ".join(parts) if parts else (props.get("am") or (md if md is not None and md and (svc == "_googlecast._tcp" or not all(c in "0123456789," for c in md)) else props.get("fn")))
        for key in keys:
            hsvcs.setdefault(key, set()).add(svc)
            if model is not None and model:
                hmods.setdefault(key, model)
    return tuple(sorted(svc_types)), frozendict({k: tuple(sorted(v)) for k, v in hsvcs.items()}), frozendict(hmods)


# --- [CLASSIFIERS]


def _classify_wifi(view: _Obj | None, wd: _Obj, /) -> tuple[_Finding, ...]:
    cur, coex, spec, m = _map(view, "current"), _map(view, "coexistence"), _map(view, "spectrum"), _wifi_metrics(view, wd)
    rssi, snr, cca = _int(m, "rssi_dbm"), _int(m, "snr_db"), _int(m, "cca_pct")
    tx_rate, max_spd, nss, ap_nss = _flt(m, "tx_rate_mbps"), _int(m, "max_link_speed_mbps"), _int(m, "nss"), _int(m, "ap_max_nss")
    rk = {"none": 0, "low": 1, "moderate": 2, "high": 3, "severe": 4}
    cands = [(lbl, c) for k, lbl in _REC_LABELS if (not k.startswith("ghz6") or cur.get("supports6GHz") is True) and (c := _map(spec, "recommendations", k))]
    cands = sorted(cands, key=lambda p: (rk.get(str(p[1].get("severity")), 9), _int(p[1], "overlappingCount") or 0, bool(_at(p[1], "channel", "dfs")), -(_int(p[1], "channel", "widthMHz") or 0)))
    tgt = [f"{lbl} ch {_at(c, 'channel', 'number')} ({c.get('severity')}, {c.get('overlappingCount')} APs{', DFS' if _at(c, 'channel', 'dfs') else ''})" for lbl, c in cands[:3]]
    ch_act = f"Move AP channel to {'; or '.join(tgt)}." if tgt else None
    ch_d = f"{ch.get('band')} ch {ch.get('number')}/{ch.get('widthMHz')}MHz" if (ch := _map(cur, "channel")) else str(wd.get("channel_spec") or "unknown")
    sec, rcands, roam = (_str(cur, "security") or _str(wd, "security") or "").lower(), [_map(c) for c in _seq(spec, "roamCandidates")], {str(x) for x in _seq(cur, "roam")}
    awdl_on = wd.get("awdl_enabled") is True or coex.get("awdlRealTimeMode") is True or m["airdrop_mode"] == "Everyone"
    ov_hit, cca_hit = (ov := _str(spec, "overlapSeverity")) in {"high", "severe"}, cca is not None and cca >= 50
    low_phy, one_nss = tx_rate is not None and max_spd is not None and max_spd > 0 and tx_rate / max_spd < 0.25, nss == 1 and ap_nss is not None and ap_nss >= 2
    b = max(strong, key=lambda c: _int(c, "rssiDelta") or 0) if (strong := [c for c in rcands if (d := _int(c, "rssiDelta")) is not None and d >= 12]) else None
    ev_ov = f"channel={ch_d}, aps={spec.get('overlappingCount')}, co_primary={spec.get('coPrimaryCount')}, agg_rssi={spec.get('aggregateOverlapRssi')} dBm"
    ev_cca = f"cca={cca}%, qbss={m['channel_util_pct']}%, sta={m['station_count']}, ch={wd.get('channel_spec') or ch_d}"
    ev_b = f"rssi={rssi} dBm, cand={_at(b, 'channel', 'band')} ch {_at(b, 'channel', 'number')} {_at(b, 'rssi')} dBm (+{_at(b, 'rssiDelta')} dB)"
    ev_fb, ov_sm = f"rssi={rssi} dBm, tx={tx_rate}/{max_spd} Mbps, mcs={m['mcs_index']}, nss={nss}/{ap_nss}", f"Current channel has {ov} overlap ({spec.get('overlappingCount')} APs)"
    cca_act, fb_act = "See `wifi_channel_overlap` target and re-measure CCA." if ov_hit else ch_act, "Retest PHY rate after switching channels." if ov_hit or cca_hit else ch_act
    return (
        *_finding("awdl_active", f"awdl={wd.get('awdl_enabled')}, sched={wd.get('awdl_schedule_state')}, rt={coex.get('awdlRealTimeMode')}, airdrop={m['airdrop_mode']}", when=awdl_on),
        *_finding("wifi_weak_signal", f"rssi={rssi} dBm, snr={snr} dB", when=rssi is not None and (rssi < -75 or (snr is not None and snr < 20))),
        *_finding("usb3_rf_desense", "ccaDesenseUsbPresence=true", when=coex.get("ccaDesenseUsbPresence") is True),
        *_finding("wifi_weak_security", f"security={sec}", when=sec in {"none", "open", "wep"}),
        *_finding("wifi_bss_color_collision", f"bss_color={cur.get('bssColor')}, collisions={spec.get('bssColorCollisionCount')}", when=(_int(spec, "bssColorCollisionCount") or 0) > 0),
        *_finding("wifi_missing_roam_protocols", f"roam={sorted(roam)}, same_ess_peers={len(rcands)}", when=bool(rcands) and bool(cur) and not {"k", "v"}.issubset(roam)),
        *_finding("wifi_roam_candidate", ev_b, when=rssi is not None and rssi <= -68 and b is not None),
        *_finding("wifi_channel_overlap", ev_ov, when=ov_hit, severity="high" if ov == "severe" else "medium", summary=ov_sm, action=ch_act),
        *_finding("wifi_cca_crowded", ev_cca, when=cca_hit, severity="high" if cca is not None and cca >= 70 else "medium", action=cca_act),
        *_finding("wifi_rate_fallback", ev_fb, when=rssi is not None and rssi >= -65 and (low_phy or one_nss), action=fb_act),
    )


def _classify_latency(lat: Sequence[_Obj], gateway: str | None, /, *, busy: bool = False, speed: _Obj | None = None) -> tuple[_Finding, ...]:
    by_host, wan = {str(item["host"]): item for item in lat}, tuple[_Finding, ...]()
    gw, p50, p95 = (g := by_host.get(gateway) if gateway is not None else None), _flt(g, "p50_ms"), _flt(g, "p95_ms")
    gw_bad = gw is not None and ((_flt(gw, "loss_pct") or 0.0) > 0.0 or len(_seq(gw, "bursts")) >= 2 or (p95 is not None and p50 is not None and p95 >= max(p50 * 4.0, 20.0)))
    per, awdl = _map(gw, "periodicity"), gw is not None and _at(gw, "periodicity", "awdl_cadence_match") is True
    if not gw_bad and not busy:
        t4, t6 = _flt(speed, "cloudflare_v4", "avg_latency_ms"), _flt(speed, "cloudflare_v6", "avg_latency_ms")
        tcp, v4, v6 = (t4, t6) if t4 is not None and t6 is not None and t4 >= t6 * 1.25 else None, by_host.get(_WAN_V4), by_host.get(_WAN_V6)
        p4, p6, l4, l6 = _flt(v4, "p50_ms"), _flt(v6, "p50_ms"), _flt(v4, "loss_pct") or 0.0, _flt(v6, "loss_pct") or 0.0
        v4_lag = (p4 is not None and p6 is not None and p4 >= p6 * 1.5) or (((_int(v4, "sent") or 0) - (_int(v4, "received") or 0)) >= 2 and l4 - l6 >= 5.0 and l6 == 0.0)
        match (v4, v6):
            case ({"p50_ms": float(p4_), "loss_pct": l4_}, {"p50_ms": float(p6_), "loss_pct": l6_}) if tcp is not None:
                ev, act = f"icmp p50 v4={p4_} vs v6={p6_} ms (loss {l4_}% vs {l6_}%); tcp avg v4={tcp[0]} vs v6={tcp[1]} ms", "Trace hop via `trip -m json -4|-6 -p tcp -P 443 -C 5` and prefer IPv6."
                wan = _finding("ipv4_v6_gap", ev, severity="medium", summary="IPv4 lags IPv6 on ICMP and TCP (CGNAT or 464XLAT)", action=act)
            case ({"loss_pct": l4_}, {"p50_ms": float(p6_), "loss_pct": l6_}) if v4_lag:
                wan = _finding("ipv4_v6_gap", f"icmp p50 v4={p4} ms vs v6={p6_} ms (loss {l4_}% vs {l6_}%)")
            case ({"received": int(rcv), "p50_ms": p4_}, {"received": 0, "loss_pct": l6_}) if rcv > 0:
                wan = _finding("ipv6_unreachable", f"v4_p50={p4_} ms, v6_loss={l6_}%")
    ev_a = f"gw={_at(gw, 'host')}, med={per.get('median_interval_ms')} ms, cv={per.get('cv')}, spikes={_at(gw, 'spike_count')}, max={_at(gw, 'max_ms')} ms"
    ev_g = f"gw={_at(gw, 'host')}, p50={p50} ms, p95={p95} ms, bursts={len(_seq(gw, 'bursts'))}, loss={_at(gw, 'loss_pct')}%"
    sev_g: _Severity = "high" if (_flt(gw, "loss_pct") or 0.0) > 0.0 else "medium"
    return (*(_finding("awdl_periodic_spikes", ev_a, when=awdl) or _finding("gateway_jitter_or_loss", ev_g, when=gw is not None and gw_bad, severity=sev_g)), *wan)


def _classify_tailscale(ts: _Obj, /, *, probes: Sequence[_Obj] = (), api: _Obj | None = None) -> tuple[_Finding, ...]:
    if ts.get("state") in {"not_installed", "Stopped", "error"}:
        return ()
    nc, cfg, pc, met, pol = _map(ts, "netcheck"), _map(ts, "prefs"), _map(ts, "peers", "counts"), _map(ts, "metrics"), _map(api, "policy")
    fn, hw, p_derp = _seq(ts, "exposure", "funnel"), _seq(ts, "warnings"), tuple(str(p["peer"]) for p in probes if p.get("ok") is True and p.get("path") == "derp")
    exp = tuple(dict.fromkeys((*(str(x) for x in _seq(ts, "peers", "expiring")), *(str(x) for x in _seq(api, "devices", "expiring")))))
    in_drop, out_err = sum(v for v in _map(met, "inbound_dropped").values() if isinstance(v, int)), _int(met, "outbound_dropped", "error") or 0
    pend, adv_r, app_r = _seq(api, "devices", "pending_routes"), _int(met, "advertised_routes") or 0, _int(met, "approved_routes") or 0
    derp_on, perm = ((_int(ts, "peers", "active") or 0) > 0 and (_int(pc, "derp") or 0) > 0) or bool(p_derp), pol.get("has_danger_all") is True or pol.get("has_wildcard_grant") is True
    ev_nat = f"mapping_varies=True, ipv6={nc.get('IPv6')}, upnp={nc.get('UPnP')}, pmp={nc.get('PMP')}, pcp={nc.get('PCP')}"
    ev_derp = f"direct={pc.get('direct')}/{_at(ts, 'peers', 'active')}, relay={pc.get('peer_relay')}, derp={pc.get('derp')}, probed={', '.join(p_derp) or 'none'}, pref={nc.get('PreferredDERP')}"
    return (
        *_finding("tailscale_exit_node_active", f"exit_node={ts.get('exit_node')}", when=ts.get("exit_node") is not None),
        *_finding("tailscale_hard_nat_no_ipv6", ev_nat, when=nc.get("MappingVariesByDestIP") is True and nc.get("IPv6") is not True),
        *_finding("tailscale_derp_relay", ev_derp, when=derp_on),
        *_finding("tailscale_funnel_exposed", f"funnel={', '.join(str(e) for e in fn)}", when=bool(fn)),
        *_finding("tailscale_ssh_enabled", "ssh=true", when=cfg.get("ssh") is True),
        *_finding("tailscale_health_warning", "; ".join(str(x) for x in hw[:3]), when=bool(hw)),
        *_finding("tailscale_packet_drops", f"in_drop={in_drop}, out_err={out_err}", when=in_drop > 0 or out_err > 0),
        *_finding("tailscale_key_expiring", f"nodes={', '.join(exp[:8])}", when=bool(exp)),
        *_finding("tailscale_unapproved_routes", f"approved={app_r}/{adv_r}, pending={', '.join(str(x) for x in pend[:8]) or 'self'}", when=adv_r > app_r or bool(pend)),
        *_finding("tailscale_legacy_acls", f"uses_grants={pol.get('uses_grants')}, uses_legacy_acls=True", when=pol.get("uses_legacy_acls") is True),
        *_finding("tailscale_permissive_policy", f"wildcard={pol.get('has_wildcard_grant')}, danger_all={pol.get('has_danger_all')}", when=perm),
    )


def _classify_stack(stack: _Obj, procs: Sequence[_Obj], /, *, io_d: tuple[int, int, int, int] | None = None, speed: _Obj | None = None) -> tuple[_Finding, ...]:
    ifc, sysctls, nq = _map(stack, "interface"), _map(stack, "sysctls"), _map(speed, "network_quality")
    hot = ((p, (_flt(p, "rx_bytes_per_s") or 0.0) / 1_048_576.0, (_flt(p, "tx_bytes_per_s") or 0.0) / 1_048_576.0) for p in procs[:3] if (_flt(p, "total_bytes_per_s") or 0.0) >= 1_048_576.0)
    bw = [f for p, rx, tx in hot for f in _finding("local_bandwidth_consumer", f"pid={p['pid']}, rx={rx:.2f} MiB/s, tx={tx:.2f} MiB/s", summary=f"Active process `{p['process']}` transfers >1 MiB/s")]
    dl_r, ul_r, brtt = _flt(nq, "dl_rpm"), _flt(nq, "ul_rpm"), _flt(nq, "base_rtt_ms")
    peak, min_r = max((v for v in (_flt(nq, "peak_dl_ms"), _flt(nq, "peak_ul_ms")) if v is not None), default=None), min((v for v in (dl_r, ul_r) if v is not None), default=None)
    ratio = peak / brtt if peak is not None and brtt is not None and brtt > 0.0 else None
    ev_nq = f"dl={nq.get('dl_mbps')} Mbps ({dl_r} RPM), ul={nq.get('ul_mbps')} Mbps ({ul_r} RPM), rtt={brtt} ms, peak={nq.get('peak_dl_ms')}/{nq.get('peak_ul_ms')} ms"
    io_hit, stat_err = io_d is not None and any(d > 0 for d in io_d), (_int(ifc, "errin") or 0) > 0 or (_int(ifc, "errout") or 0) > 0
    sev_bloat, mod_bloat = min_r is not None and min_r < 200.0, (min_r is not None and min_r < 800.0) or (ratio is not None and peak is not None and ratio >= 4.0 and peak >= 200.0)
    v4, v6 = _flt(speed, "cloudflare_v4", "dl_mbps"), _flt(speed, "cloudflare_v6", "dl_mbps")
    b_act = "Shape queues with SQM (CAKE or fq_codel) and A/B test `networkQuality -s -c -f h3,L4S` vs `noL4S`."
    ev_s = f"{ifc.get('interface')}: errin={ifc.get('errin')}, errout={ifc.get('errout')} (static since boot)"
    return (
        *bw,
        *_finding("interface_errors", f"{ifc.get('interface')}: d_ierrs={io_d[0]}, d_oerrs={io_d[1]}, d_idrops={io_d[2]}, d_odrops={io_d[3]}" if io_d is not None else "", when=io_hit),
        *_finding("interface_errors", ev_s, when=not io_hit and stat_err, severity="info" if io_d is not None else "medium"),
        *_finding("tcp_l4s_disabled", "net.inet.tcp.l4s=0, fq_codel.enable_l4s=1, tcp.ecn=1", when=sysctls.get("net.inet.tcp.l4s") == 0 and sysctls.get("net.classq.fq_codel.enable_l4s") == 1),
        *_finding("bufferbloat", ev_nq, when=sev_bloat, severity="high", summary="Responsiveness <200 RPM (Low band) proves severe bufferbloat"),
        *_finding("bufferbloat", f"{ev_nq}{f', peak_ratio={ratio:.1f}x' if ratio is not None else ''}", when=not sev_bloat and mod_bloat, action=b_act),
        *_finding("ecn_disabled_on_path", f"tcp.ecn=1, networkQuality ecn=ecn_disabled, l4s={nq.get('l4s')}", when=sysctls.get("net.inet.tcp.ecn") == 1 and nq.get("ecn") == "ecn_disabled"),
        *_finding("ipv4_throughput_penalty", f"v4_dl={v4} Mbps, v6_dl={v6} Mbps", when=v4 is not None and v6 is not None and v6 > 0.0 and v4 < v6 * 0.75),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


def _emit(result: _Out[object] | int | None, /) -> int:
    if isinstance(result, Ok | Error):
        raw = msgspec.json.format(msgspec.json.encode(result.ok if isinstance(result, Ok) else {"error": result.error, "code": 1}), indent=2) + b"\n"
        (sys.stdout if isinstance(result, Ok) else sys.stderr).buffer.write(raw)
        return 0 if isinstance(result, Ok) else 1
    return result if isinstance(result, int) else 0


app = App(name="network", help=__doc__, result_action=(_emit, "sys_exit"))


@app.command
async def diagnose(
    *,
    speed: Annotated[bool, Parameter(help="Run post-latency `networkQuality` throughput and bufferbloat test.")] = False,
    family_split: Annotated[bool, Parameter(help="Run IPv4 vs IPv6 `cfspeedtest` comparison.")] = False,
    count: Annotated[int, Parameter(validator=Number(gt=0), help="ICMP probes per target.")] = 10,
    interval_ms: _IntervalMs = 50,
    speed_seconds: Annotated[int, Parameter(validator=Number(gt=0), help="Max duration in seconds for `networkQuality`.")] = 15,
    targets: _Targets = (),
    interface: _Interface = None,
    save: _SavePath = None,
    baseline: _BaselinePath = None,
) -> _Out[object]:
    """Run parallel read-only layer triage with optional post-latency speed tests and bottleneck classification."""
    if isinstance(b_out := await _load_baseline(baseline, _DiagBaseline), Error):
        return b_out

    async def snap_nettop() -> tuple[float, dict[tuple[str, int], tuple[int, int]]]:
        res = await _run_cmd(("nettop", "-P", "-L", "1", "-n", "-x", "-t", "external", "-J", "bytes_in,bytes_out"))
        rows = (p for ln in res.default_value("").splitlines() if len(p := ln.rstrip(",").rsplit(",", 2)) == 3 and "." in p[0] and p[1].isdigit() and p[2].isdigit())
        return time.monotonic(), {(n, int(pid)): (int(r[1]), int(r[2])) for r in rows for n, _, pid in (r[0].rpartition("."),) if pid.isdigit()}

    rt_out, (t0, nt0) = await anyio.gather(_resolve_route(interface), snap_nettop())
    if isinstance(rt_out, Error):
        return rt_out
    rt, gw, iface = rt_out.ok, _str(rt_out.ok[0], "gateway"), rt_out.ok[2]
    c0, ping_t = psutil.net_io_counters(pernic=True).get(iface), tuple(dict.fromkeys((*(t for t in (gw, _WAN_V4, _WAN_V6) if t is not None), *targets)))
    t_a = (_collect_stack(rt), _collect_wifi(mode="cached", include_scan_lists=False), _collect_tailscale(include_dns=False))
    stack_d, (wifi_d, wf), (ts_d, _, _), lat_d = await anyio.gather(*t_a, _run_fping(ping_t, count=count, interval_ms=interval_ms))
    (t1, nt1), c1 = await snap_nettop(), psutil.net_io_counters(pernic=True).get(iface)
    raw_p = ((n, pid, max(0, rx2 - rx1) / (dt := max(t1 - t0, 0.05)), max(0, tx2 - tx1) / dt) for (n, pid), (rx2, tx2) in nt1.items() for rx1, tx1 in (nt0.get((n, pid), (rx2, tx2)),))
    p_rows = (frozendict(process=n, pid=pid, rx_bytes_per_s=round(rx, 1), tx_bytes_per_s=round(tx, 1), total_bytes_per_s=round(rx + tx, 1)) for n, pid, rx, tx in raw_p if rx + tx > 0.0)
    proc_d = tuple(sorted(p_rows, key=lambda r: _flt(r, "total_bytes_per_s") or 0.0, reverse=True)[:10])
    io_d = (max(0, c1.errin - c0.errin), max(0, c1.errout - c0.errout), max(0, c1.dropin - c0.dropin), max(0, c1.dropout - c0.dropout)) if c0 is not None and c1 is not None else None
    busy = any((_flt(p, "total_bytes_per_s") or 0.0) >= 1_048_576.0 for p in proc_d[:3])
    pre_lat, run_cf = (pl := _classify_latency(lat_d, gw, busy=busy)), family_split or (speed and any(f.code == "ipv4_v6_gap" for f in pl))
    speed_blk = await _run_speed(run_nq=speed, run_cf=run_cf, max_seconds=speed_seconds, interface=interface) if speed or family_split else None
    lat_f = _classify_latency(lat_d, gw, busy=busy, speed=speed_blk) if speed_blk is not None else pre_lat
    findings = _dedupe(wf, lat_f, _classify_tailscale(ts_d), _classify_stack(stack_d, proc_d, io_d=io_d, speed=speed_blk))
    comparison: _Obj | None = None
    if (loaded := b_out.ok) is not None and baseline is not None:
        ol, lm = {str(x["host"]): x for x in loaded.latency if "host" in x}, {str(x["host"]): x for x in lat_d}
        og, ng, bn, an = ol.get(_str(loaded.stack, "route_v4", "gateway") or ""), lm.get(gw or ""), _at(loaded.speed, "network_quality"), _at(speed_blk, "network_quality")
        m_gw = ((f"gateway_{k}", _flt(og, f"{k}_ms"), _flt(ng, f"{k}_ms"), "ms") for k in ("p50", "p95", "max"))
        m_wn = ((f"wan_{t}_p50", _flt(ol.get(h), "p50_ms"), _flt(lm.get(h), "p50_ms"), "ms") for t, h in (("v4", _WAN_V4), ("v6", _WAN_V6)))
        m_wf = ((m, _flt(loaded.wifi, "wdutil", k), _flt(wifi_d, "wdutil", k), u) for m, k, u in (("wifi_cca", "cca_pct", "%"), ("wifi_tx_rate", "tx_rate_mbps", "Mbps")))
        m_nq = ((m, _flt(bn, k), _flt(an, k), u) for m, k, u in (("download", "dl_mbps", "Mbps"), ("upload", "ul_mbps", "Mbps"), ("dl_rpm", "dl_rpm", "RPM"), ("ul_rpm", "ul_rpm", "RPM")))
        raw_d, oc, nc = (*m_gw, *m_wn, *m_wf, *m_nq), {f.code for f in loaded.findings}, {f.code for f in findings}
        deltas = tuple(frozendict(metric=n, before=b, after=a, delta=round(a - b, 2) if b is not None and a is not None else None, unit=u) for n, b, a, u in raw_d if b is not None or a is not None)
        comparison = frozendict(baseline_path=str(baseline), baseline_timestamp=loaded.timestamp, deltas=deltas, resolved_findings=tuple(sorted(oc - nc)), new_findings=tuple(sorted(nc - oc)))
    report = frozendict(timestamp=_now_iso(), stack=stack_d, wifi=wifi_d, tailscale=ts_d, latency=lat_d, top_processes=proc_d, speed=speed_blk, findings=findings, comparison=comparison)
    return await _save_snapshot(save, report)


@app.command
async def wifi(*, scan: Annotated[_ScanMode, Parameter(help="Spectrum scan mode (active, cached, or none).")] = "active", interface: _Interface = None) -> _Out[object]:
    """Merge unredacted CoreWLAN radio and overlap scan with `wdutil info` PHY, CCA, and AWDL telemetry."""
    return Ok((await _collect_wifi(mode=scan, interface=interface))[0])


@app.command
async def tailscale(
    *,
    probe: Annotated[bool, Parameter(help="Run live `tailscale ping` path-upgrade probes against online peers.")] = False,
    peers: Annotated[tuple[str, ...], Parameter(consume_multiple=True, help="Specific peer names or IPs to probe.")] = (),
    api: Annotated[bool, Parameter(help="Include `tscli` control-plane device, DNS, and ACL/grants audit.")] = False,
) -> _Out[object]:
    """Inspect Tailscale peer paths, NAT traversal, DNS, metrics, live ping upgrades, and optional `tscli` control-plane posture."""
    summary, dns_st, peer_infos = await _collect_tailscale(include_dns=True)
    by_name = {str(p["name"]).lower(): p for p in peer_infos}
    sel = [p for p in peer_infos if p.get("online") is True] if not peers else [by_name.get(req.lower()) or frozendict(name=req, ips=(req,)) for req in peers]
    targets = tuple((str(p["name"]), str(ips[0]) if (ips := _seq(p, "ips")) else str(p["name"])) for p in sel) if (probe or peers) and summary.get("state") == "Running" else ()
    prober = anyio.amap(lambda t: _probe_ts_peer(t[0], t[1]), targets)
    raw_p, api_audit = await anyio.gather(prober, _collect_ts_api()) if api else (await prober, None)
    probes, met, derp = tuple(raw_p), summary.get("metrics"), summary.get("derp_regions_ms")
    findings = _dedupe(_classify_tailscale(summary, probes=probes, api=api_audit))
    return Ok(frozendict(timestamp=_now_iso(), summary=summary, dns=dns_st, metrics=met, derp_regions_ms=derp, peers=peer_infos, probes=probes, api_audit=api_audit, findings=findings))


@app.command
async def monitor(
    *,
    duration: Annotated[int, Parameter(validator=Number(gte=0), help="Monitoring duration in seconds (0 runs until SIGINT/SIGTERM).")] = 15,
    interval_ms: _IntervalMs = 100,
    targets: _Targets = (),
    wifi: Annotated[bool, Parameter(help="Stream periodic CoreWLAN and `wdutil` telemetry alongside pings.")] = False,
    out: Annotated[Path | None, Parameter(help="Append streaming NDJSON events and closing summary to path.")] = None,
) -> _Out[object]:
    """Run continuous latency monitoring with streaming NDJSON append, percentiles, spike bursts, and optional Wi-Fi telemetry."""
    async with AsyncExitStack() as stack:
        try:
            sink = await stack.enter_async_context(await anyio.open_file(out, "ab")) if out is not None else None
        except OSError as exc:
            return Error(f"cannot open monitor NDJSON {out}: {exc}")
        gw = _rx(r"(?m)^\s*gateway:\s*(\S+)", (await _run_cmd(("route", "-n", "get", "default"))).default_value(""))
        if not (chosen := targets or tuple(t for t in (gw, _WAN_V4, _WAN_V6) if t is not None)):
            return Error("no targets and no active default IPv4 gateway found")
        count, started_iso, started_mono = None if duration == 0 else max(1, (duration * 1000 + interval_ms - 1) // interval_ms), _now_iso(), time.monotonic()
        lock, wifi_samples, lat_rows = anyio.Lock(), list[_Obj](), tuple[_Obj, ...]()

        async def emit_ndjson(obj: object, /) -> None:
            if sink is not None:
                async with lock:
                    await sink.write(msgspec.json.encode(obj) + b"\n")
                    await sink.flush()

        async def watch_wifi() -> None:
            try:
                proc = await anyio.open_process((*_WIFI_CMD, "--watch", "2000"), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            except OSError:
                return
            try:
                async for raw in _iter_lines(proc.stdout):
                    dec, wd, ts, el = _decode(raw, dict[str, object]), _parse_wdutil(await _run_cmd(("sudo", "-n", "wdutil", "info"))), _now_iso(), round(time.monotonic() - started_mono, 3)
                    wifi_samples.append(item := frozendict(_wifi_metrics(dec.ok if isinstance(dec, Ok) else None, wd), timestamp=ts, elapsed_s=el))
                    await emit_ndjson(frozendict(kind="wifi", timestamp=ts, elapsed_s=el, wifi=item))
            finally:
                with anyio.CancelScope(shield=True):
                    if proc.returncode is None:
                        proc.terminate()
                        await proc.wait()
                    await proc.aclose()

        async with anyio.create_task_group() as tasks:
            if wifi:
                tasks.start_soon(watch_wifi)
            lat_rows = await _run_fping(chosen, count=count, interval_ms=interval_ms, emit=emit_ndjson if sink is not None else None, catch_signals=True)
            tasks.cancel_scope.cancel()
        dur_s, findings = round(time.monotonic() - started_mono, 2), _dedupe(_classify_latency(lat_rows, gw))
        report = frozendict(started_at=started_iso, duration_s=dur_s, interval_ms=interval_ms, targets=lat_rows, wifi_samples=tuple(wifi_samples), findings=findings)
        await emit_ndjson(report)
        return Ok(report)


@app.command
async def audit(*, dns_domain: Annotated[str, Parameter(help="Domain name for cached vs uncached DNS posture probes.")] = "example.com", interface: _Interface = None) -> _Out[object]:
    """Audit host stack tuning, Wi-Fi and AWDL, IPv4 and IPv6 parity, cached vs uncached DNS, Tailscale, firewall, and listeners."""
    if isinstance(rt_out := await _resolve_route(interface), Error):
        return rt_out
    rt, gw, tag = rt_out.ok, _str(rt_out.ok[0], "gateway"), f"{time.monotonic_ns() & 0xFFFFFFFF:x}"
    srv, ping_t = gw or "system", tuple(t for t in (gw, _WAN_V4, _WAN_V6) if t is not None)

    async def dns_posture() -> tuple[_Obj, ...]:
        w1 = (_probe_dns("warmup", srv, dns_domain, "warmup"), _probe_dns("local_uncached", srv, f"probe-l-{tag}.{dns_domain}", "uncached"), _probe_dns("direct_cf_udp", _WAN_V4, dns_domain, "direct"))
        w2 = (_probe_dns("direct_cf_uncached", _WAN_V4, f"probe-d-{tag}.{dns_domain}", "uncached"), _probe_dns("direct_cf_doh", "https://1.1.1.1/dns-query", dns_domain, "doh"))
        _, loc_u, cf_udp, cf_u, cf_doh = await anyio.gather(*w1, *w2)
        loc_c, sys_c = await anyio.gather(_probe_dns("local_cached", srv, dns_domain, "cached"), _probe_dns("system_cached", "system", dns_domain, "cached"))
        return (loc_c, loc_u, sys_c, cf_udp, cf_u, cf_doh)

    t_a = (_collect_stack(rt), _collect_wifi(mode="cached", include_scan_lists=False), _run_fping(ping_t, count=10, interval_ms=50))
    stack_d, (wifi_d, wf), lat_d, dns_d, (ts_d, _, _), (fw_d, ls_d) = await anyio.gather(*t_a, dns_posture(), _collect_tailscale(include_dns=False), _collect_host_posture())
    lt, dt, exp_n = _flt(dns_d[0], "time_ms"), _flt(dns_d[3], "time_ms"), _int(ls_d, "lan_or_wildcard_count") or 0
    sample = ", ".join(f"{_at(s, 'process')}:{_at(s, 'protocol')}/{_at(s, 'port')}" for s in _seq(ls_d, "lan_or_wildcard")[:8])
    base_f = (*wf, *_classify_latency(lat_d, gw), *_classify_tailscale(ts_d), *_classify_stack(stack_d, ()))
    findings = _dedupe(
        base_f,
        _finding("app_firewall_disabled", f"app_firewall=False, stealth={fw_d.get('stealth_mode')}, pf={fw_d.get('pf_enabled')}", when=fw_d.get("app_firewall_enabled") is False),
        _finding("lan_wildcard_listeners", f"privileged_lsof={ls_d.get('privileged')}, sample=[{sample}]", when=exp_n > 0, summary=f"{exp_n} listening sockets bind LAN or wildcard interfaces"),
        _finding("slow_local_dns", f"local_cached={lt} ms ({_at(dns_d[0], 'server')}), direct_1.1.1.1={dt} ms", when=lt is not None and dt is not None and lt > dt * 1.5),
    )
    return Ok(frozendict(timestamp=_now_iso(), stack=stack_d, wifi=wifi_d, latency_parity=lat_d, dns_probes=dns_d, tailscale=ts_d, firewall=fw_d, listeners=ls_d, findings=findings))


@app.command
async def lan(
    *,
    active: Annotated[bool, Parameter(help="Run active ARP discovery via `nmap -sn -PR` on private `/22+` subnets.")] = False,
    dns: Annotated[bool, Parameter(help="Perform reverse PTR and mDNS hostname lookups for discovered hosts.")] = True,
    interface: _Interface = None,
    save: _SavePath = None,
    baseline: _BaselinePath = None,
) -> _Out[object]:
    """Inventory local subnet hosts with OUI vendors, PTR, mDNS, and Bonjour services, device classes, IPv6 RA, and baseline diff."""
    if isinstance(b_out := await _load_baseline(baseline, _LanBaseline), Error):
        return b_out
    if isinstance(rt_out := await _resolve_route(interface), Error):
        return rt_out
    loaded, rt = b_out.ok, rt_out.ok
    gw, iface, iface_ip, ipv4_net = _str(rt[0], "gateway"), rt[2], rt[4], rt[5]
    safe_cidr = str(ipv4_net) if ipv4_net is not None and ipv4_net.is_private and ipv4_net.prefixlen >= 22 else None
    base_lan = (("sudo", "-n", "arp", "-an"), ("sudo", "-n", "ndp", "-an"), ("tshark", "--log-level", "warning", "-G", "manuf"))
    cmds = (*base_lan, ("sudo", "-n", "nmap", "-sn", "-PR", "-oX", "-", safe_cidr)) if active and safe_cidr is not None else base_lan
    stack_d, cmds_out, (b_svcs, b_host_svcs, b_host_mods) = await anyio.gather(_collect_stack(rt), anyio.amap(_run_cmd, cmds), _collect_bonjour(iface_ip))
    ifc, dhcp, (arp_r, ndp_r, manuf_r, *nmap_rest) = _map(stack_d, "interface"), _map(stack_d, "dhcp"), cmds_out
    self_ip, self_mac, bcast = _str(ifc, "ipv4"), _str(ifc, "mac"), ipv4_net.broadcast_address if ipv4_net is not None else None
    arp_hits = [(m.group(1), m.group(2)) for ln in arp_r.default_value("").splitlines() if (m := re.match(r"^\?\s+\((\d+\.\d+\.\d+\.\d+)\)\s+at\s+(\S+)\s+on\s+(\S+)", ln)) and m.group(3) == iface]
    arp_map = {ip: mac for ip, raw in arp_hits if (mac := _norm_mac(raw)) is not None and not int(mac[:2], 16) & 1 and not (a4 := ipaddress.IPv4Address(ip)).is_multicast and a4 != bcast}
    ndp_raw = ((m.group(1), _norm_mac(m.group(2))) for ln in ndp_r.default_value("").splitlines()[1:] if (m := re.match(r"^([0-9a-fA-F:]+)(?:%\S+)?\s+(\S+)\s+(\S+)\s+", ln)) and m.group(3) == iface)
    ndp_hits = [(mac, addr) for addr, mac in ndp_raw if mac is not None and not int(mac[:2], 16) & 1 and not addr.lower().startswith("fe80:")]
    ndp_mac = {mac: tuple(dict.fromkeys(sorted(a for _, a in grp))) for mac, grp in groupby(sorted(ndp_hits), key=lambda p: p[0])}
    try:
        n_el = defusedxml.ElementTree.fromstring(xml_t).findall("host") if nmap_rest and (xml_t := nmap_rest[0].default_value("").strip()) else ()
    except defusedxml.ElementTree.ParseError:
        n_el = ()
    nmap_map: dict[str, tuple[str | None, str | None, str | None, float | None]] = {}
    for el in (e for e in n_el if (st := e.find("status")) is None or st.get("state") == "up"):
        ad, hn, tm = {a.get("addrtype"): (a.get("addr"), a.get("vendor")) for a in el.findall("address")}, el.find("./hostnames/hostname"), el.find("times")
        if isinstance(ip := ad.get("ipv4", (None, None))[0], str):
            rm, rv, srtt = (*ad.get("mac", (None, None)), _pint(tm.get("srtt")) if tm is not None else None)
            nmap_map[ip] = (_norm_mac(rm), _str(rv), _str(hn.get("name")) if hn is not None else None, round(srtt / 1000.0, 2) if srtt is not None else None)
    all_ips = sorted({*arp_map, *nmap_map, *(ip for ip in (self_ip, gw) if ip is not None)}, key=lambda ip: (int(ipaddress.IPv4Address(ip)), ip))
    needed_oui = {m[:8] for m in (*arp_map.values(), *(v[0] for v in nmap_map.values()), self_mac) if m is not None}
    o_ps = (ln.split("\t") for ln in manuf_r.default_value("").splitlines() if len(ln) >= 8 and ln[0] != "#" and ln[:8].lower() in needed_oui)
    o_raw = ((ps, int(b) if b.isdigit() else 24, a.replace(":", "").lower().ljust(12, "0")) for ps in o_ps if len(ps) >= 2 for a, _, b in (ps[0].strip().partition("/"),))
    o_ok = ((ps, b, hx) for ps, b, hx in o_raw if len(hx) == 12 and b in {24, 28, 36} and all(c in string.hexdigits for c in hx))
    oui = {(b, int(hx, 16) >> (48 - b)): next((x.strip() for x in ps[2:0:-1] if x.strip()), "") for ps, b, hx in o_ok}
    lim, ptr_map, mdns_map = anyio.CapacityLimiter(16), dict[str, str | None](), dict[str, str | None]()

    async def rev(ip: str, srv: str, to: str, /) -> str | None:
        async with lim:
            return str(ans[0]).rstrip(".") if (ans := _seq(await _probe_dns("ptr", srv, ip, "ptr", rrtype="PTR", reverse=True, query_timeout=to), "answers")) else None

    if dns and all_ips:
        ptr_v, mdns_v = await anyio.gather(anyio.amap(lambda ip: rev(ip, gw or "system", "500ms"), all_ips), anyio.amap(lambda ip: rev(ip, "224.0.0.251:5353", "350ms"), all_ips))
        ptr_map, mdns_map = dict(zip(all_ips, ptr_v, strict=True)), dict(zip(all_ips, mdns_v, strict=True))
    hosts: list[_Obj] = []
    for ip in all_ips:
        nm_mac, nm_ven, nm_ptr, rtt = nmap_map.get(ip, (None, None, None, None))
        mac, ptr, mdns = nm_mac or arp_map.get(ip) or (self_mac if ip == self_ip else None), ptr_map.get(ip) or nm_ptr, mdns_map.get(ip)
        oui_v, v6s = int(mac.replace(":", ""), 16) if mac is not None else 0, ndp_mac.get(mac or "", ())
        priv = bool(oui_v >> 40 & 2) and not bool(oui_v >> 40 & 1)
        ven = nm_ven or (None if mac is None or priv else next((oui[b, oui_v >> (48 - b)] for b in (36, 28, 24) if (b, oui_v >> (48 - b)) in oui), None))
        bkeys = (ip, mdns.lower() if mdns is not None else "", f"{ptr.partition('.')[0].lower()}.local" if ptr is not None else "")
        svcs, mod = tuple(sorted({s for k in bkeys for s in b_host_svcs.get(k, ())})), next((b_host_mods[k] for k in bkeys if k in b_host_mods), None)
        leaf_role = "named" if ptr is not None or mdns is not None else "vendor_known" if ven is not None else "randomized_unknown" if priv else "unknown"
        txt = " ".join(p.lower() for p in (*(n.partition(".")[0] for n in (ptr, mdns) if n is not None), mod, ven) if p is not None and p)
        rule_cls = next((c for c, sv, rx in _DEVICE_RULES if (sv and set(svcs) & sv) or (rx is not None and rx.search(txt) is not None)), "unknown")
        role, cls = ("gateway" if ip == gw else "self" if ip == self_ip else leaf_role), ("gateway" if ip == gw else "workstation" if ip == self_ip else rule_cls)
        hosts.append(frozendict(ip=ip, mac=mac, private_mac=priv, vendor=ven, ptr_name=ptr, mdns_name=mdns, model=mod, services=svcs, ipv6_addresses=v6s, rtt_ms=rtt, role=role, device_class=cls))
    priv_ips, diff = tuple(str(h["ip"]) for h in hosts if h["private_mac"] is True), None
    if loaded is not None and baseline is not None:
        oip, nip = {str(h["ip"]): h for h in loaded.hosts if "ip" in h}, {str(h["ip"]): h for h in hosts}
        omac, nmac = {m: h for h in oip.values() if (m := _str(h, "mac")) is not None}, {m: h for h in hosts if (m := _str(h, "mac")) is not None}
        added, removed = tuple(h for ip, h in nip.items() if ip not in oip and _str(h, "mac") not in omac), tuple(h for ip, h in oip.items() if ip not in nip and _str(h, "mac") not in nmac)
        ip_c = tuple(frozendict(key=m, before=omac[m].get("ip"), after=h.get("ip")) for m, h in nmac.items() if m in omac and omac[m].get("ip") != h.get("ip"))
        mac_c = tuple(frozendict(key=ip, before=oip[ip].get("mac"), after=h.get("mac")) for ip, h in nip.items() if ip in oip and oip[ip].get("mac") != h.get("mac"))
        oname = {ip: _str(h, "ptr_name") or _str(h, "mdns_name") for ip, h in oip.items()}
        ren = tuple(frozendict(key=ip, before=oname[ip], after=na) for ip, h in nip.items() if dns and ip in oname and oname[ip] != (na := _str(h, "ptr_name") or _str(h, "mdns_name")))
        chg = {str(h["ip"]) for h in added} | {str(c["after"]) for c in ip_c} | {str(c["key"]) for c in (*mac_c, *ren)}
        diff = frozendict(baseline_path=str(baseline), added=added, removed=removed, ip_changed=ip_c, mac_changed=mac_c, renamed=ren, unchanged_count=sum(ip in oip and ip not in chg for ip in nip))
    is_loc = (dom := (d_raw := _str(dhcp, "domain_name") or "").strip().rstrip(".").lower()) == "local" or dom.endswith(".local")
    bad_dom = bool(dom) and dom not in {"home.arpa", "internal"} and not dom.endswith((".home.arpa", ".internal")) and (is_loc or "." not in dom)
    d_sm = "DHCP advertises `.local`, colliding with RFC 6762 mDNS" if is_loc else f"DHCP advertises unreserved `.{dom}` instead of `home.arpa` or `.internal`"
    p_ev = f"ips={', '.join(priv_ips[:8])}{f' (+{len(priv_ips) - 8} more)' if len(priv_ips) > 8 else ''}"
    gw_m = next((_map(c) for c in _seq(diff, "mac_changed") if gw is not None and _at(c, "key") == gw), None)
    fnds = _dedupe(
        _finding("non_rfc8375_domain", f"domain_name={d_raw}", when=bad_dom, severity="medium" if is_loc else "info", summary=d_sm),
        _finding("private_mac_hosts", p_ev, when=bool(priv_ips), summary=f"{len(priv_ips)} LAN hosts use private randomized MAC addresses"),
        _finding("gateway_mac_changed", f"gateway={gw}, before={_at(gw_m, 'before')}, after={_at(gw_m, 'after')}", when=gw_m is not None),
    )
    net_d = frozendict(mode="active" if active and safe_cidr is not None else "passive", interface=iface, cidr=safe_cidr, gateway=gw, self_ip=self_ip)
    named_n, v6_n, inc = sum(bool(h["ptr_name"] or h["mdns_name"]) for h in hosts), sum(bool(h["ipv6_addresses"]) for h in hosts), sum(raw == "(incomplete)" for _, raw in arp_hits)
    cnt_d = frozendict(total=len(hosts), named=named_n, private_mac=len(priv_ips), ipv6=v6_n, unknown=sum(h["role"] in {"unknown", "randomized_unknown"} for h in hosts), incomplete_arp=inc)
    cls_c, ra = frozendict(sorted(Counter(str(h["device_class"]) for h in hosts).items())), stack_d.get("ipv6_ra")
    report = frozendict(timestamp=_now_iso(), network=net_d, dhcp=dhcp, ipv6_ra=ra, counts=cnt_d, bonjour_services=b_svcs, class_counts=cls_c, hosts=hosts, diff=diff, findings=fnds)
    return await _save_snapshot(save, report)


@app.command
async def remote(host: Annotated[str, Parameter(help="SSH destination (host or user@host).")]) -> _Out[object]:
    """Audit a remote Linux VPS, VM, or router over one read-only SSH probe for BBR, pacing, UDP GRO, buffers, PMTUD, softnet, conntrack, firewall, and listeners."""
    if isinstance(res := await _run_cmd(("ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", host, _LINUX_PROBE)), Error):
        return Error(f"remote SSH probe failed for {host}: {res.error}")
    secs = dict(zip((p := re.split(r"(?m)^===([A-Z0-9]+)===$\n?", res.ok))[1::2], p[2::2], strict=True))
    nic, qdiscs = secs.get("N", "").strip() or None, [_map(x) for x in _decode(secs.get("Q", ""), list[object]).default_value([])]
    off_k = {"rx-udp-gro-forwarding", "rx-gro-list", "tx-udp-segmentation", "tx-generic-segmentation", "generic-receive-offload", "tcp-segmentation-offload"}
    offloads = frozendict({k.strip(): v.strip().startswith("on") for ln in secs.get("E", "").splitlines() if ":" in ln for k, _, v in (ln.partition(":"),) if k.strip() in off_k})
    sysctls = frozendict({k.strip(): int(v) if (v := raw.strip()).isdigit() else v for ln in secs.get("S", "").splitlines() if "=" in ln for k, _, raw in (ln.partition("="),)})
    d_cols = ("rx_bytes", "rx_packets", "rx_errs", "rx_drop", "tx_bytes", "tx_packets", "tx_errs", "tx_drop")
    d_ln = next((vals for ln in secs.get("D", "").splitlines() if nic is not None and ln.strip().startswith(f"{nic}:") and len(vals := ln.partition(":")[2].split()) >= 12), None)
    dev_stats = frozendict(zip(d_cols, (int(d_ln[i]) for i in (0, 1, 2, 3, 8, 9, 10, 11)), strict=True)) if d_ln is not None else None
    sn_rows = [c for ln in secs.get("SN", "").splitlines() if len(c := ln.split()) >= 3 and all(ch in string.hexdigits for ch in c[1] + c[2])]
    sn_drop, sn_sqz = sum(int(c[1], 16) for c in sn_rows), sum(int(c[2], 16) for c in sn_rows)
    ct_kv = {k: int(v) for ln in secs.get("CT", "").splitlines() if "=" in ln for k, _, raw in (ln.partition("="),) if (v := raw.strip()).isdigit()}
    cc_, cm, cb = ct_kv.get("count"), ct_kv.get("max"), ct_kv.get("buckets")
    ct_pct, ct_ratio = round(100.0 * cc_ / cm, 2) if cc_ is not None and cm is not None and cm > 0 else None, round(cm / cb, 2) if cm is not None and cb is not None and cb > 0 else None
    ss_p = [(cols[0], a.strip("[]").partition("%")[0], p, " ".join(cols[6:])) for ln in secs.get("L", "").splitlines() if len(cols := ln.split()) >= 5 for a, _, p in (cols[4].rpartition(":"),)]
    exp_l = [(pr, h, pt, r) for pr, h, pt, r in ss_p if not h.startswith("127.") and h not in {"::1", "localhost"}]
    exp_s = tuple(frozendict(protocol=pr, address=h, port=int(pt) if pt.isdigit() else None, process=_rx(r'"([^"]+)"', r) or "") for pr, h, pt, r in exp_l)
    fw_nft, _, fw_ufw = secs.get("F", "").partition("---U---")
    fw = frozendict(nft_tables=tuple(ln.strip() for ln in fw_nft.splitlines() if ln.strip()), ufw_status=next((ln.strip() for ln in fw_ufw.splitlines() if ln.strip()), None))
    ts_d = _decode(secs.get("T", ""), dict[str, object]).default_value(None)
    ts_sum = frozendict(state=_str(ts_d, "BackendState"), health_warnings=tuple(str(x) for x in _seq(ts_d, "Health"))) if ts_d is not None else None
    cc, dq, rm, wm = _str(sysctls, "net.ipv4.tcp_congestion_control"), _str(sysctls, "net.core.default_qdisc"), _int(sysctls, "net.core.rmem_max"), _int(sysctls, "net.core.wmem_max")
    nic_q, ct_hi, ct_med = tuple(_str(q, "kind") for q in qdiscs if nic is not None and q.get("dev") == nic), ct_pct is not None and ct_pct >= 80.0, ct_ratio is not None and ct_ratio > 8.0
    fnds = _dedupe(
        _finding("linux_no_bbr", f"tcp_congestion_control={cc}", when=cc is not None and cc != "bbr"),
        _finding("linux_no_fq_pacing", f"default_qdisc={dq}, nic_qdisc={nic_q}", when=dq is not None and dq not in {"fq", "cake"} and not any(k in {"fq", "cake"} for k in nic_q)),
        _finding("linux_udp_gro_off", f"nic={nic}, rx-udp-gro-forwarding=off, rx-gro-list={offloads.get('rx-gro-list')}", when=offloads.get("rx-udp-gro-forwarding") is False),
        _finding("linux_udp_buf_small", f"rmem_max={rm}, wmem_max={wm}", when=(rm is not None and rm < 7_340_032) or (wm is not None and wm < 7_340_032)),
        _finding("linux_no_plpmtud", "net.ipv4.tcp_mtu_probing=0", when=_int(sysctls, "net.ipv4.tcp_mtu_probing") == 0),
        _finding("linux_softnet_drops", f"dropped={sn_drop}, time_squeeze={sn_sqz}, cpus={len(sn_rows)}", when=sn_drop > 0),
        _finding("linux_conntrack_pressure", f"count={cc_}, max={cm}, buckets={cb}, used_pct={ct_pct}, chain_ratio={ct_ratio}", when=ct_hi or ct_med, severity="high" if ct_hi else "medium"),
        _finding("linux_wildcard_listeners", f"count={len(exp_s)}, sample=[{', '.join(f'{s["process"] or "?"}:{s["protocol"]}/{s["port"]}' for s in exp_s[:8])}]", when=bool(exp_s)),
    )
    raw_js = {k: msgspec.Raw((secs.get(s, "").strip() or "[]").encode("utf-8")) for k, s in (("addresses", "A"), ("routes_v4", "R4"), ("routes_v6", "R6"), ("qdiscs", "Q"))}
    sn = frozendict(cpus=len(sn_rows), dropped=sn_drop, time_squeeze=sn_sqz) if sn_rows else None
    ct = frozendict(count=cc_, max=cm, buckets=cb, used_pct=ct_pct, chain_ratio=ct_ratio) if ct_kv else None
    kernel = frozendict(sysctls=sysctls, offloads=offloads, interface_stats=dev_stats, softnet=sn, conntrack=ct)
    ls_d = frozendict(loopback_count=len(ss_p) - len(exp_s), lan_or_wildcard_count=len(exp_s), lan_or_wildcard=exp_s)
    return Ok(frozendict(raw_js, timestamp=_now_iso(), host=host, default_interface=nic, kernel=kernel, firewall=fw, listeners=ls_d, tailscale=ts_sum, findings=fnds))


if __name__ == "__main__":
    app()
