#!/usr/bin/env -S uv run --no-config --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "expression", "lxml", "more-itertools", "msgspec", "psutil", "types-lxml", "types-psutil", "zeroconf"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Diagnoses, monitors, audits, and organizes macOS and remote Linux network, Wi-Fi, LAN, and Tailscale state."""

from collections.abc import Mapping
from functools import cache
import os
from pathlib import Path
import sys
from typing import Annotated, Literal, TypeForm
lazy from collections import Counter, defaultdict
lazy from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
lazy from contextlib import AsyncExitStack, nullcontext
lazy from datetime import datetime, timedelta, UTC
lazy from functools import reduce
lazy from heapq import nlargest
lazy import ipaddress
lazy from itertools import groupby, pairwise
lazy import re
lazy import shutil
lazy import signal
lazy import socket
lazy import statistics
lazy import string
lazy import subprocess
lazy import time

from cyclopts import App, Group, Parameter
from cyclopts.types import NonNegativeInt, PositiveInt
import msgspec
lazy import anyio
lazy from anyio.abc import ByteReceiveStream, Process
lazy import anyio.itertools
lazy import anyio.lowlevel
lazy from expression import Error, Ok, Result
lazy from expression.collections import AsyncSeq
lazy from expression.extra.result import catch
lazy from lxml import etree
lazy from more_itertools import consecutive_groups, map_reduce
lazy import psutil
lazy from zeroconf import DNSIncoming, DNSOutgoing, DNSPointer, DNSQuestion, ServiceInfo, ServiceStateChange
lazy from zeroconf.asyncio import AsyncServiceBrowser, AsyncZeroconf

# --- [VALUES] ---------------------------------------------------------------------------

_WIFI_CMD = ("/usr/bin/osascript", "-l", "JavaScript", str(Path(__file__).resolve().parent / "wifi.js"))
_WAN_V4, _WAN_V6, _LOOPBACK = "1.1.1.1", "2606:4700:4700::1111", frozenset({"127.0.0.1", "::1", "[::1]", "localhost"})
_LAT_KEYS = ("min_ms", "p50_ms", "avg_ms", "p95_ms", "p99_ms", "max_ms", "jitter_ms", "spike_threshold_ms")
_SYSCTL_KEYS = (
    *(
        f"net.inet.tcp.{k}"
        for k in ("ecn", "ecn_setup_percentage", "l4s", "accurate_ecn", "delayed_ack", "doautorcvbuf", "autorcvbufmax", "autosndbufmax", "path_mtu_discovery", "fastopen", "tso", "sack")
    ),
    "net.classq.fq_codel.enable_l4s",
    "net.classq.fq_codel.enable_ecn",
    "kern.ipc.maxsockbuf",
)
_DEVICE_RULES: tuple[tuple[str, frozenset[str], str | None], ...] = (
    ("tv_media", frozenset({"_googlecast._tcp", "_androidtvremote2._tcp", "_nv_shield_remote._tcp"}), r"roku|webostv|appletv|chromecast|sonos|homepod|androidtv|\b(?:shield|tv)\b"),
    ("iot", frozenset({"_matter._tcp", "_matterc._udp", "_meshcop._udp", "_hap._tcp", "_ipp._tcp", "_printer._tcp"}), None),
    ("workstation", frozenset({"_ssh._tcp", "_smb._tcp"}), None),
    ("mobile", frozenset(), r"\b(?:iphone|ipad|watch|galaxy|pixel|android)\b"),
    ("workstation", frozenset(), r"\b(?:macbook|mbp|imac|mac-mini|mac-studio|mac|workstation|thinkpad)\b|desktop-"),
    ("iot", frozenset(), r"\b(?:lwip|espressif|tuya|shelly|nest|ring|wyze|ecobee|printer|epson|brother|canon|cctv|camera|nvr)\b|philips hue"),
    ("infrastructure", frozenset(), r"\b(?:sagemcom|ubiquiti|unifi|netgear|cisco|aruba|mikrotik|tp-link|synology|qnap|opnsense|pfsense|openwrt)\b"),
    ("tv_media", frozenset({"_airplay._tcp", "_raop._tcp", "_spotify-connect._tcp"}), None),
)
_BONJOUR_INSPECT = frozenset({"_companion-link._tcp"}).union(*(services for _, services, _ in _DEVICE_RULES))
_FINDINGS: frozendict[str, tuple[str, _Sev, str, str]] = frozendict({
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
    "tailscale_ssh_enabled": (
        "tailscale",
        "medium",
        "A node runs Tailscale SSH despite its host configuration's OpenSSH setup",
        "Redeploy the node's host configuration; the policy has no `ssh` rule. See `references/tailscale.md`.",
    ),
    "tailscale_health_warning": ("tailscale", "medium", "Tailscale daemon reported active health warnings", "Inspect `tailscale status` warnings and NAT path; see `references/tailscale.md`."),
    "tailscale_packet_drops": ("tailscale", "medium", "Tailscale metrics report drops or send errors", "Inspect `tailscale metrics print`, buffers, and MSS; see `references/tailscale.md`."),
    "tailscale_key_expiring": (
        "tailscale",
        "medium",
        "Tailscale node keys expired or expire in 30 days",
        "Renew expired logins and reconcile device keys through Pulumi. See `references/tailscale.md`.",
    ),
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

# --- [TYPES] ----------------------------------------------------------------------------

type _Obj = Mapping[str, object]
type _Sev = Literal["high", "medium", "info"]
type _ScanMode = Literal["active", "cached", "none"]


class _Failure(msgspec.Struct, frozen=True):
    error: str
    code: int = 1

    @classmethod
    def io(cls, cause: BaseException, /) -> _Failure:
        match cause:
            case OSError():
                return cls(str(cause))
            case ExceptionGroup(exceptions=[first, *_]) if cause.split(OSError)[1] is None:
                return cls.io(first)
            case _:
                raise cause


type _Out[T] = T | _Failure


class _Finding(msgspec.Struct, frozen=True, gc=False):
    layer: str
    severity: _Sev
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


class _Route(msgspec.Struct, frozen=True):
    v4: _Obj
    v6: _Obj
    interface: str
    address: str | None
    network: ipaddress.IPv4Network | None
    ipv6: tuple[str, ...]
    link: str | None


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [INPUT_OUTPUT]


def _at(obj: object, *keys: str) -> object:
    return reduce(lambda value, key: value.get(key) if isinstance(value, Mapping) else None, keys, obj)


def _reader[T](project: Callable[[object], T], /) -> Callable[[object, *tuple[str, ...]], T]:
    return lambda obj, *keys: project(_at(obj, *keys))


_map = _reader(lambda v: frozendict((k, x) for k, x in v.items() if isinstance(k, str)) if isinstance(v, Mapping) else frozendict())
_seq = _reader(lambda v: v if isinstance(v, (list, tuple)) else ())
_flt = _reader(lambda v: float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else None)
_int = _reader(lambda v: v if isinstance(v, int) and not isinstance(v, bool) else None)
_str = _reader(lambda v: v if isinstance(v, str) and v else None)


def _rx(pat: str, text: str, /) -> str | None:
    return m.group(1) if (m := re.search(pat, text)) is not None else None


def _pint(text: str | None, /) -> int | None:
    return int(value) if (value := _rx(r"(-?\d+)", text or "")) is not None else None


def _norm_mac(raw: str | None, /) -> str | None:
    parts = raw.strip().lower().split(":") if raw is not None else ()
    return ":".join(p.zfill(2) for p in parts) if len(parts) == 6 and all(1 <= len(p) <= 2 and all(c in string.hexdigits for c in p) for p in parts) else None


def _ok(res: _Out[str], /) -> str:
    return "" if isinstance(res, _Failure) else res


@cache
def _decoder[T](kind: TypeForm[T], /) -> Callable[[str | bytes], Result[T, msgspec.DecodeError]]:
    return catch(msgspec.json.Decoder(kind).decode, exception=msgspec.DecodeError)


def _decode[T](src: _Out[str] | bytes, kind: TypeForm[T], /) -> _Out[T]:
    return src if isinstance(src, _Failure) else _decoder(kind)(src).map_error(lambda exc: _Failure(str(exc))).merge() if src.strip() else _Failure("empty JSON")


def _raw_json(src: _Out[str], default: bytes = b"{}", /) -> msgspec.Raw:
    return msgspec.Raw(default) if isinstance(r := _decode(src, msgspec.Raw), _Failure) else r


def _lines(stream: ByteReceiveStream | None, /) -> AsyncIterator[bytes]:
    chunks = anyio.itertools.chain(stream or (), (b"\n",))
    frames = AsyncSeq(chunks).scan(lambda prior, chunk: (prior[-1] + chunk).split(b"\n"), [b""])
    return (line async for frame in frames for line in frame[:-1] if line)


async def _attempt[T, E: BaseException](operation: Awaitable[T], /, *kinds: type[E]) -> Result[T, E]:
    try:
        return Ok(await operation)
    except kinds as exc:
        return Error(exc)


async def _run_cmd(args: Sequence[str], /) -> _Out[str]:
    match await _attempt(anyio.run_process(args, check=False), OSError):
        case Ok(ok=subprocess.CompletedProcess(returncode=0, stdout=out)):
            return out.decode(errors="replace")
        case Ok(ok=done):
            return _Failure(done.stderr.decode(errors="replace").strip() or f"exit {done.returncode}")
        case Error(error=error):
            return _Failure.io(error)


def _now_iso() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


async def _baseline[T](schema: TypeForm[T], path: Path | None, /) -> _Out[T] | None:
    return (
        None
        if path is None
        else (await _attempt(anyio.Path(path).read_bytes(), OSError))
        .map_error(lambda exc: _Failure(f"cannot read baseline {path}: {exc}"))
        .bind(lambda data: _decoder(schema)(data).map_error(lambda exc: _Failure(f"invalid baseline JSON in {path}: {exc}")))
        .merge()
    )


def _report(payload: object, /) -> bytes:
    return msgspec.json.format(msgspec.json.encode(payload), indent=2) + b"\n"


# --- [FINDINGS]


def _finding(code: str, ev: str, /, *, when: bool = True, severity: _Sev | None = None, summary: str | None = None, action: str | None = None) -> tuple[_Finding, ...]:
    layer, dsev, dsum, dact = _FINDINGS[code]
    return (_Finding(layer, severity or dsev, code, summary or dsum, ev, action or dact),) if when else ()


def _dedupe(*groups: Sequence[_Finding]) -> tuple[_Finding, ...]:
    return tuple(sorted({f.code: f for g in reversed(groups) for f in reversed(g)}.values(), key=lambda f: (("high", "medium", "info").index(f.severity), f.layer, f.code)))


# --- [STACK]


async def _resolve_route(override: str | None, /) -> _Out[_Route]:
    texts = (_ok(text) for text in await anyio.amap(_run_cmd, (("route", "-n", "get", "default"), ("route", "-n", "get", "-inet6", "default"))))
    v4, v6 = (
        frozendict(
            gateway=(fields := dict(re.findall(r"(?m)^\s*(gateway|interface):\s*(\S+)", text))).get("gateway"),
            interface=fields.get("interface"),
            mtu=_pint(_rx(r"(?m)^\s*(?:\d+\s+){6}(\d+)\s+-?\d+\s*$", text)),
        )
        for text in texts
    )
    match (iface := override or _str(v4, "interface") or _str(v6, "interface")), psutil.net_if_addrs().get(iface) if iface is not None else None:
        case None, _:
            return _Failure("no active default IPv4 or IPv6 route found; pass --interface <name>")
        case str(), None:
            return _Failure(f"interface {iface} unavailable")
        case str(name), addrs:
            va, vm = next(((a.address or None, a.netmask or None) for a in addrs if a.family == socket.AF_INET), (None, None))
            net4 = ipaddress.IPv4Network(f"{va}/{vm}", strict=False) if va is not None and vm is not None else None
            ipv6 = tuple(dict.fromkeys(u for a in addrs if a.family == socket.AF_INET6 and (u := a.address.partition("%")[0]) and not u.lower().startswith("fe80:")))
            return _Route(v4, v6, name, va, net4, ipv6, next((_norm_mac(a.address) for a in addrs if a.family == psutil.AF_LINK), None))


async def _collect_stack(route: _Route, /) -> _Obj:
    iface = route.interface
    c_s = (("scutil", "--dns"), ("scutil", "--proxy"), ("networksetup", "-listnetworkserviceorder"), ("ipconfig", "getpacket", iface), ("ipconfig", "getra", iface))
    dns_t, proxy_t, order_t, packet_t, ra_t, sysctl_t = map(_ok, await anyio.amap(_run_cmd, (*c_s, ("sysctl", "-ie", *_SYSCTL_KEYS))))
    packet = {k: v.strip() for k, v in re.findall(r"(?m)^([a-z0-9_]+)(?: \([^)]+\): | = )(.+)$", packet_t)}
    routers, dns_servers = (tuple(p.strip() for p in packet.get(k, "").strip("{}").split(",") if p.strip()) for k in ("router", "domain_name_server"))
    lease, dhcp_mac = packet.get("lease_time", ""), _norm_mac(packet.get("chaddr"))
    dhcp_f = {k: packet.get(s) for k, s in (("ip", "yiaddr"), ("subnet_mask", "subnet_mask"), ("domain_name", "domain_name"), ("dhcp_server", "server_identifier"))}
    dhcp = frozendict(dhcp_f, router=next(iter(routers), None), dns_servers=dns_servers, lease_seconds=int(lease, 0) if lease.startswith("0x") else _pint(lease), mac=dhcp_mac)
    stats, counters = psutil.net_if_stats().get(iface), psutil.net_io_counters(pernic=True).get(iface)
    counted = counters._asdict() if counters is not None else dict.fromkeys(("bytes_sent", "bytes_recv", "packets_sent", "packets_recv", "errin", "errout", "dropin", "dropout"))
    wifi = _decode(await _run_cmd((*_WIFI_CMD, "--no-scan", "--interface", iface)), dict[str, object]) if dhcp_mac is None and route.link is None else None
    mac = dhcp_mac or route.link or (_norm_mac(_str(wifi, "current", "hardwareAddress")) if _str(wifi, "current", "name") == iface else None)
    cidr = str(route.network) if route.network is not None else None
    ifc = frozendict(counted, interface=iface, mtu=stats.mtu if stats is not None else None, ipv4=route.address or _str(dhcp, "ip"), ipv4_cidr=cidr, ipv6=route.ipv6, mac=mac)
    h, r_mac = re.search(r"from\s+([\da-fA-F:]+).*?lifetime\s+(\d+)s.*?flags\s+(0x[\da-fA-F]+)", ra_t), _norm_mac(_rx(r"source link-address.*?:\s*([\da-fA-F:]+)", ra_t))
    r_ll, r_lt, m_fl, o_fl = (h.group(1), int(h.group(2)), bool((f := int(h.group(3), 16)) & 0x80), bool(f & 0x40)) if h else (None, None, None, None)
    rdnss, pfxs, rts = (tuple(dict.fromkeys(re.findall(p, ra_t))) for p in (r"rdnss.*?addr:\s*([0-9a-fA-F:]+)", r"prefix info.*?:\s*([0-9a-fA-F:]+/\d+)", r"route info.*?:\s*([0-9a-fA-F:]+/\d+)"))
    ra = frozendict(router_ll=r_ll, router_mac=r_mac, lifetime_s=r_lt, managed_flag=m_fl, other_flag=o_fl, rdnss=rdnss, prefixes=pfxs, routes=rts) if ra_t.strip() else None
    pf = dict(re.findall(r"(?m)^\s*(\w+) : (.+?)\s*$", proxy_t))
    pac = pf.get("ProxyAutoConfigURLString") if pf.get("ProxyAutoConfigEnable") == "1" else None
    proxy = frozendict({f"{k.lower()}_enabled": pf.get(f"{k}Enable") == "1" for k in ("HTTP", "HTTPS", "SOCKS")}, pac_url=pac)
    ord_rows = re.findall(r"(?m)^\((\d+|\*)\)\s+(.+?)\n\(Hardware Port:\s*(.+?),\s*Device:\s*([^)]*)\)", order_t)
    orders = tuple(frozendict(order=None if o == "*" else int(o), name=n.strip(), hardware_port=p.strip(), device=d.strip() or None, disabled=o == "*") for o, n, p, d in ord_rows)
    blocks = (re.findall(r"(?m)^\s+([a-z_ ]+?)(?:\[\d+\])?\s*:\s*(.+?)\s*$", block) for block in dns_t.partition("(for scoped queries)")[0].split("resolver #")[1:])
    resolved = ((defaultdict(str, pairs), *(tuple(v for k, v in pairs if k == key) for key in ("nameserver", "search domain"))) for pairs in blocks)
    resolvers = tuple(
        frozendict(domain=f.get("domain"), nameservers=ns, search_domains=sd, interface=_rx(r"\(([^)]+)\)", f["if_index"]), order=_pint(f.get("order")), supplemental="Supplemental" in f["flags"])
        for f, ns, sd in resolved
        if ns
    )
    sysctls = frozendict((key, int(value)) for key, value in re.findall(r"(?m)^([\w.]+)=(-?\d+)$", sysctl_t))
    return frozendict(route_v4=route.v4, route_v6=route.v6, interface=ifc, dhcp=dhcp, ipv6_ra=ra, service_order=orders, dns_resolvers=resolvers, proxy=proxy, sysctls=sysctls)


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
    l4s_off = sysctls.get("net.inet.tcp.l4s") == 0 and sysctls.get("net.classq.fq_codel.enable_l4s") == 1
    return (
        *bw,
        *_finding("interface_errors", f"{ifc.get('interface')}: d_ierrs={io_d[0]}, d_oerrs={io_d[1]}, d_idrops={io_d[2]}, d_odrops={io_d[3]}" if io_d is not None else "", when=io_hit),
        *_finding("interface_errors", ev_s, when=not io_hit and stat_err, severity="info" if io_d is not None else "medium"),
        *_finding("tcp_l4s_disabled", f"net.inet.tcp.l4s=0, fq_codel.enable_l4s=1, tcp.ecn={sysctls.get('net.inet.tcp.ecn')}", when=l4s_off),
        *_finding("bufferbloat", ev_nq, when=sev_bloat, severity="high", summary="Responsiveness <200 RPM (Low band) proves severe bufferbloat"),
        *_finding("bufferbloat", f"{ev_nq}{f', peak_ratio={ratio:.1f}x' if ratio is not None else ''}", when=not sev_bloat and mod_bloat, action=b_act),
        *_finding("ecn_disabled_on_path", f"tcp.ecn=1, networkQuality ecn=ecn_disabled, l4s={nq.get('l4s')}", when=sysctls.get("net.inet.tcp.ecn") == 1 and nq.get("ecn") == "ecn_disabled"),
        *_finding("ipv4_throughput_penalty", f"v4_dl={v4} Mbps, v6_dl={v6} Mbps", when=v4 is not None and v6 is not None and v6 > 0.0 and v4 < v6 * 0.75),
    )


# --- [WIFI]


def _parse_wdutil(res: _Out[str], /) -> _Obj:
    if isinstance(res, _Failure):
        return frozendict(error=res.error or "wdutil failed")

    parts = re.split(r"(?m)^—+\n([A-Z0-9 ]+)\n—+\n", res)
    sections = dict(zip(parts[1::2], parts[2::2], strict=True))
    wifi_fields, awdl = ({key.strip(): value.strip() for key, value in re.findall(r"(?m)^[ \t]{4}([A-Za-z0-9 .]+?)[ \t]+:[ \t]*(.*)$", sections.get(section, ""))} for section in ("WIFI", "AWDL"))
    integers = (("rssi_dbm", "RSSI"), ("noise_dbm", "Noise"), ("cca_pct", "CCA"), ("mcs_index", "MCS Index"), ("nss", "NSS"), ("guard_interval_ns", "Guard Interval"))
    strings = (("interface", "Interface Name"), ("op_mode", "Op Mode"), ("phy_mode", "PHY Mode"), ("channel_spec", "Channel"), ("security", "Security"), ("btc_mode", "BTC Mode"))
    flags = (("supports_6e", wifi_fields.get("Supports 6e")), ("awdl_enabled", awdl.get("AWDL Enabled")), ("awdl_real_time", awdl.get("Real Time Mode")))
    faults, recoveries = (", ".join(filter(None, map(str.strip, sections.get(f"WIFI {section} LAST HOUR", "").splitlines()))) for section in ("FAULTS", "RECOVERIES"))
    optional = {"awdl_schedule_state": awdl.get("Schedule State"), "awdl_channel_sequence": awdl.get("Channel Sequence"), "faults_last_hour": faults, "recoveries_last_hour": recoveries}
    rate = _rx(r"(-?\d+(?:\.\d+)?)", wifi_fields.get("Tx Rate", ""))
    return frozendict(
        {key: _pint(wifi_fields.get(field)) for key, field in integers}
        | {key: wifi_fields.get(field) for key, field in strings}
        | {key: value.lower() == "yes" if value is not None else None for key, value in flags}
        | {key: None if value in {None, "", "n/a", "None"} else value for key, value in optional.items()},
        tx_rate_mbps=float(rate) if rate is not None else None,
        awdl_airdrop_mode=awdl.get("AirDrop Disc Mode"),
        error=None,
    )


def _wifi_metrics(view: _Obj | None, wd: _Obj, /) -> frozendict[str, object]:
    cur, coex = _map(view, "current"), _map(view, "coexistence")
    signal = {key: value if (value := _int(cur, field)) is not None else _int(wd, key) for key, field in (("rssi_dbm", "rssi"), ("noise_dbm", "noise"))}
    radio = {key: value if (value := _int(wd, key)) is not None else _int(cur, field) for key, field in (("cca_pct", "channelUtilPct"), ("mcs_index", "mcsIndex"), ("nss", "nss"))}
    direct = {
        key: _int(cur, field) for key, field in (("channel_util_pct", "channelUtilPct"), ("station_count", "stationCount"), ("ap_max_nss", "apMaxNss"), ("max_link_speed_mbps", "maxLinkSpeedMbps"))
    }
    rssi, noise = signal["rssi_dbm"], signal["noise_dbm"]
    snr = rssi - noise if rssi is not None and noise is not None else None
    core_snr = _int(cur, "snr")
    tx = _flt(wd, "tx_rate_mbps")
    return frozendict(
        signal | radio | direct,
        snr_db=core_snr if core_snr is not None else snr,
        tx_rate_mbps=tx if tx is not None else _flt(cur, "txRateMbps"),
        awdl_enabled=awdl if isinstance(awdl := wd.get("awdl_enabled"), bool) else None,
        airdrop_mode=_str(coex, "airDropMode") or _str(wd, "awdl_airdrop_mode"),
    )


async def _collect_wifi(*, mode: _ScanMode = "active", interface: str | None = None, include_scan_lists: bool = True) -> tuple[_Obj, tuple[_Finding, ...]]:
    flags = (("--no-scan",) if mode == "none" else ("--cached",) if mode == "cached" else ()) + (("--interface", interface) if interface is not None else ())
    cw_r, wd_r = await anyio.amap(_run_cmd, ((*_WIFI_CMD, *flags), ("sudo", "-n", "wdutil", "info")))
    wd, dec = _parse_wdutil(wd_r), _decode(cw_r, dict[str, object])
    view, err = (None, dec.error) if isinstance(dec, _Failure) else (dec, None)
    cur, coex, spec, m = _map(view, "current"), _map(view, "coexistence"), _map(view, "spectrum"), _wifi_metrics(view, wd)
    rssi, snr, cca = _int(m, "rssi_dbm"), _int(m, "snr_db"), _int(m, "cca_pct")
    tx_rate, max_spd, nss, ap_nss = _flt(m, "tx_rate_mbps"), _int(m, "max_link_speed_mbps"), _int(m, "nss"), _int(m, "ap_max_nss")
    severity = {name: rank for rank, name in enumerate(("none", "low", "moderate", "high", "severe"))}
    supported_bands = {"5GHz", "6GHz"} if cur.get("supports6GHz") is True else {"5GHz"}
    candidates = (
        (
            (severity.get(overlap, len(severity)), neighbors or 0, dfs, -(_int(channel, "widthMHz") or 0), band),
            f"{band}{' DFS' if dfs else ''}{' non-DFS' if band == '5GHz' and not dfs else ''} {channel.get('widthMHz')}MHz ch {channel.get('number')} ({overlap}, {neighbors} APs{', DFS' if dfs else ''})",
        )
        for rec in map(_map, _map(spec, "recommendations").values())
        if (band := _str(channel := _map(rec, "channel"), "band")) is not None and band in supported_bands
        for overlap, neighbors, dfs in ((str(rec.get("severity")), _int(rec, "overlappingCount"), bool(channel.get("dfs"))),)
    )
    tgt = [label for _, label in sorted(candidates, key=lambda candidate: candidate[0])[:3]]
    ch_act = f"Move AP channel to {'; or '.join(tgt)}." if tgt else None
    ch_d = f"{ch.get('band')} ch {ch.get('number')}/{ch.get('widthMHz')}MHz" if (ch := _map(cur, "channel")) else str(wd.get("channel_spec") or "unknown")
    sec, rcands, roam = (_str(cur, "security") or _str(wd, "security") or "").lower(), [_map(c) for c in _seq(spec, "roamCandidates")], {str(x) for x in _seq(cur, "roam")}
    assoc = (cur.get("mode") not in {None, "none"} if cur else wd.get("op_mode") not in {None, "None"}) and rssi is not None
    awdl_on = wd.get("awdl_enabled") is True or coex.get("awdlRealTimeMode") is True or m["airdrop_mode"] == "Everyone"
    ov_hit, cca_hit = (ov := _str(spec, "overlapSeverity")) in {"high", "severe"}, cca is not None and cca >= 50
    low_phy, one_nss = tx_rate is not None and max_spd is not None and max_spd > 0 and tx_rate / max_spd < 0.25, nss == 1 and ap_nss is not None and ap_nss >= 2
    _, b = max(((delta, candidate) for candidate in rcands if (delta := _int(candidate, "rssiDelta")) is not None and delta >= 12), key=lambda item: item[0], default=(0, None))
    ev_ov = f"channel={ch_d}, aps={spec.get('overlappingCount')}, co_primary={spec.get('coPrimaryCount')}, agg_rssi={spec.get('aggregateOverlapRssi')} dBm"
    ev_cca = f"cca={cca}%, qbss={m['channel_util_pct']}%, sta={m['station_count']}, ch={wd.get('channel_spec') or ch_d}"
    ev_b = f"rssi={rssi} dBm, cand={_at(b, 'channel', 'band')} ch {_at(b, 'channel', 'number')} {_at(b, 'rssi')} dBm (+{_at(b, 'rssiDelta')} dB)"
    ev_fb, ov_sm = f"rssi={rssi} dBm, tx={tx_rate}/{max_spd} Mbps, mcs={m['mcs_index']}, nss={nss}/{ap_nss}", f"Current channel has {ov} overlap ({spec.get('overlappingCount')} APs)"
    cca_act, fb_act = "See `wifi_channel_overlap` target and re-measure CCA." if ov_hit else ch_act, "Retest PHY rate after switching channels." if ov_hit or cca_hit else ch_act
    wf = (
        *_finding("awdl_active", f"awdl={wd.get('awdl_enabled')}, sched={wd.get('awdl_schedule_state')}, rt={coex.get('awdlRealTimeMode')}, airdrop={m['airdrop_mode']}", when=awdl_on),
        *_finding("wifi_weak_signal", f"rssi={rssi} dBm, snr={snr} dB", when=rssi is not None and (rssi < -75 or (snr is not None and snr < 20))),
        *_finding("usb3_rf_desense", "ccaDesenseUsbPresence=true", when=coex.get("ccaDesenseUsbPresence") is True),
        *_finding("wifi_weak_security", f"security={sec}", when=assoc and sec in {"none", "open", "wep"}),
        *_finding("wifi_bss_color_collision", f"bss_color={cur.get('bssColor')}, collisions={spec.get('bssColorCollisionCount')}", when=(_int(spec, "bssColorCollisionCount") or 0) > 0),
        *_finding("wifi_missing_roam_protocols", f"roam={sorted(roam)}, same_ess_peers={len(rcands)}", when=bool(rcands) and bool(cur) and not {"k", "v"}.issubset(roam)),
        *_finding("wifi_roam_candidate", ev_b, when=rssi is not None and rssi <= -68 and b is not None),
        *_finding("wifi_channel_overlap", ev_ov, when=ov_hit, severity="high" if ov == "severe" else "medium", summary=ov_sm, action=ch_act),
        *_finding("wifi_cca_crowded", ev_cca, when=cca_hit, severity="high" if cca is not None and cca >= 70 else "medium", action=cca_act),
        *_finding("wifi_rate_fallback", ev_fb, when=rssi is not None and rssi >= -65 and (low_phy or one_nss), action=fb_act),
    )
    core = {**view, "spectrum": {k: v for k, v in spec.items() if k not in {"networks", "candidates"}}} if not include_scan_lists and view is not None and spec else view
    return frozendict(corewlan=core, wdutil=wd, findings=wf, corewlan_error=err), wf


# --- [LATENCY]


async def _run_fping(targets: Sequence[str], /, *, count: int | None, interval_ms: int, started: float | None = None, emit: Callable[[object], Awaitable[None]] | None = None) -> tuple[_Obj, ...]:
    unique = tuple(dict.fromkeys(filter(None, targets)))
    mode = ("-l",) if count is None else ("-c", str(count))

    async def interrupt(proc: Process, signals: AsyncIterator[signal.Signals], /) -> None:
        await anext(signals)
        catch(proc.send_signal, exception=ProcessLookupError)(signal.SIGINT)

    async def sample(raw: bytes, /) -> tuple[str, tuple[int, float | None] | tuple[int, int, float]] | None:
        match _decode(raw, dict[str, object]):
            case {"summary": {"host": str(host), "xmt": int(sent), "rcv": int(received), "loss": int() | float() as loss}}:
                return host, (sent, received, float(loss))
            case {"resp": {"host": str(host), "seq": int(seq), "rtt": int() | float()}} | {"timeout": {"host": str(host), "seq": int(seq)}} as event:
                ms = _flt(event, "resp", "rtt")
                ping = frozendict(kind="ping", timestamp=_now_iso(), elapsed_s=round(time.monotonic() - started, 3), host=host, seq=seq, rtt_ms=ms, timeout=ms is None) if started is not None else None
                await (emit(ping) if emit is not None and ping is not None else anyio.lowlevel.checkpoint())
                return host, (seq, ms)
            case _:
                return None

    async def sampled(proc: Process, /) -> list[tuple[str, tuple[int, float | None] | tuple[int, int, float]]]:
        async with proc, AsyncExitStack() as cleanup:
            cleanup.callback(catch(proc.terminate, exception=ProcessLookupError))
            match started:
                case None:
                    pass
                case _:
                    group = await cleanup.enter_async_context(anyio.create_task_group())
                    signals = cleanup.enter_context(anyio.open_signal_receiver(signal.SIGINT, signal.SIGTERM))
                    cleanup.callback(group.start_soon(interrupt, proc, aiter(signals)).cancel)
            events = [entry async for raw in _lines(proc.stdout) if (entry := await sample(raw)) is not None]
            await proc.wait()
            return events

    opened = await _attempt(anyio.open_process(("fping", "-J", *mode, "-p", str(interval_ms), "--", *unique), stderr=subprocess.DEVNULL), OSError) if unique else None
    events = await sampled(opened.ok) if isinstance(opened, Ok) else [(host, (0, 0, 100.0)) for host in unique]
    summaries = {host: value for host, value in events if len(value) == 3}
    samples = map_reduce(((h, v) for h, v in events if len(v) == 2), lambda pair: pair[0], lambda pair: pair[1])
    return tuple(_summarize_latency(h, samples.get(h, ()), interval_ms, summaries.get(h)) for h in unique)


def _summarize_latency(host: str, samples: Sequence[tuple[int, float | None]], interval_ms: int, summary: tuple[int, int, float] | None, /) -> _Obj:
    ordered = sorted(samples, key=lambda item: item[0])
    rtts = tuple(ms for _, ms in ordered if ms is not None)
    sent, received, loss = summary or (len(ordered), len(rtts), 100.0 * (len(ordered) - len(rtts)) / max(1, len(ordered)))
    match rtts:
        case ():
            stats, spikes = dict.fromkeys(_LAT_KEYS), ordered
        case _:
            qs = statistics.quantiles(rtts, n=100, method="inclusive")
            p25, p50, p75, p95, p99 = (qs[i - 1] for i in (25, 50, 75, 95, 99))
            threshold = max(p75 + 3.0 * (p75 - p25), p50 * 3.0)
            jitter = statistics.fmean(abs(b - a) for a, b in pairwise(rtts)) if len(rtts) > 1 else 0.0
            metrics = (min(rtts), p50, statistics.fmean(rtts), p95, p99, max(rtts), jitter, threshold)
            stats = {k: round(v, 2) for k, v in zip(_LAT_KEYS, metrics, strict=True)}
            spikes = tuple(item for item in ordered if item[1] is None or item[1] >= threshold)
    step = float(interval_ms)
    onsets = (spikes[0], *(cur for prev, cur in pairwise(spikes) if cur[0] - prev[0] > 1)) if rtts and len(spikes) >= 3 else ()
    deltas = tuple((b[0] - a[0]) * step for a, b in pairwise(onsets))
    median = statistics.median(deltas) if len(deltas) >= 2 else 0.0
    cv = statistics.pstdev(deltas) / median if median > 0.0 else None
    awdl = 512 * 1.024 * 0.8 <= median <= 512 * 1.024 * 1.2 and cv is not None and cv <= 0.35
    interval, variation, count = (round(median, 1), round(cv, 3), len(deltas)) if cv is not None else (None, None, 0)
    per = frozendict(detected=awdl or (cv is not None and cv <= 0.25 and count >= 3), median_interval_ms=interval, cv=variation, intervals_count=count, awdl_cadence_match=awdl)
    bursts = tuple(
        frozendict(
            start_seq=run[0][0],
            end_seq=run[-1][0],
            count=len(run),
            peak_ms=round(peak, 2) if peak is not None else None,
            timeouts=sum(ms is None for _, ms in run),
            duration_ms=round(len(run) * step, 1),
        )
        for run in map(tuple, consecutive_groups(spikes, lambda item: item[0]))
        for peak in (max((ms for _, ms in run if ms is not None), default=None),)
    )
    return frozendict(stats, host=host, sent=sent, received=received, loss_pct=round(loss, 2), spike_count=len(spikes) if rtts else 0, bursts=bursts, periodicity=per)


def _classify_latency(lat: Sequence[_Obj], gateway: str | None, /, *, busy: bool = False, speed: _Obj | None = None) -> tuple[_Finding, ...]:
    by_host = {str(item["host"]): item for item in lat if item.get("sent") != 0}
    gw = by_host.get(gateway or "")
    p50, p95, loss, bursts = _flt(gw, "p50_ms"), _flt(gw, "p95_ms"), _flt(gw, "loss_pct") or 0.0, len(_seq(gw, "bursts"))
    unstable = loss > 0 or bursts >= 2 or (p95 is not None and p50 is not None and p95 >= max(p50 * 4, 20))
    per = _map(gw, "periodicity")
    ev_a = f"gw={_at(gw, 'host')}, med={per.get('median_interval_ms')} ms, cv={per.get('cv')}, spikes={_at(gw, 'spike_count')}, max={_at(gw, 'max_ms')} ms"
    ev_g = f"gw={_at(gw, 'host')}, p50={p50} ms, p95={p95} ms, bursts={bursts}, loss={_at(gw, 'loss_pct')}%"
    local = _finding("awdl_periodic_spikes", ev_a, when=per.get("awdl_cadence_match") is True) or _finding("gateway_jitter_or_loss", ev_g, when=unstable, severity="high" if loss > 0 else "medium")
    v4, v6 = by_host.get(_WAN_V4), by_host.get(_WAN_V6)
    t4, t6 = _flt(speed, "cloudflare_v4", "avg_latency_ms"), _flt(speed, "cloudflare_v6", "avg_latency_ms")
    p4, p6 = _flt(v4, "p50_ms"), _flt(v6, "p50_ms")
    lost = (_int(v4, "sent") or 0) - (_int(v4, "received") or 0)
    lag = (p4 is not None and p6 is not None and p4 >= p6 * 1.5) or (lost >= 2 and (_flt(v4, "loss_pct") or 0) >= 5 and (_flt(v6, "loss_pct") or 0) == 0)
    match v4, v6:
        case _ if unstable or busy:
            return local
        case {"p50_ms": float(a), "loss_pct": x}, {"p50_ms": float(b), "loss_pct": y} if lag and t4 is not None and t6 is not None and t4 >= t6 * 1.25:
            ev = f"icmp p50 v4={a} vs v6={b} ms (loss {x}% vs {y}%); tcp avg v4={t4} vs v6={t6} ms"
            return local + _finding(
                "ipv4_v6_gap", ev, severity="medium", summary="IPv4 lags IPv6 on ICMP and TCP (CGNAT or 464XLAT)", action="Trace hop via `trip -m json -4|-6 -p tcp -P 443 -C 5` and prefer IPv6."
            )
        case {"loss_pct": x}, {"p50_ms": float(b), "loss_pct": y} if lag:
            return local + _finding("ipv4_v6_gap", f"icmp p50 v4={p4} ms vs v6={b} ms (loss {x}% vs {y}%)")
        case {"received": int(count), "p50_ms": a}, {"sent": int(sent), "received": 0, "loss_pct": y} if count > 0 and sent > 0:
            return local + _finding("ipv6_unreachable", f"v4_p50={a} ms, v6_loss={y}%")
        case _:
            return local


# --- [TAILSCALE]


def _is_key_expiring(val: object, /, *, now: datetime, expired: bool = False, disabled: bool = False) -> bool:
    parsed = catch(datetime.fromisoformat, exception=ValueError)
    return not disabled and (expired or (isinstance(val, str) and parsed(val).map(lambda date: date.year > 1 and date.astimezone(UTC) <= now + timedelta(days=30)).default_value(value=False)))


async def _collect_tailscale(*, include_dns: bool = True) -> tuple[_Obj, msgspec.Raw | None, tuple[_Obj, ...]]:
    ts_c = ("status --json", "netcheck --format json-line", "get --json", "metrics print", "serve status --json", "funnel status --json", "lock status --json")
    match shutil.which("tailscale"):
        case None:
            return frozendict(state="not_installed"), None, ()
        case str():
            st_r, nc_r, get_r, met_r, sv_r, fn_r, lk_r, *dns_rest = await anyio.amap(_run_cmd, [("tailscale", *s.split()) for s in (*ts_c, *(("dns status --json",) if include_dns else ()))])
    match _decode(st_r, dict[str, object]):
        case _Failure(message):
            return frozendict(state="error", error=message), None, ()
        case dict(st):
            nc, cfg, sv, fn, lk = (_map(_decode(r, dict[str, object])) for r in (nc_r, get_r, sv_r, fn_r, lk_r))
    dns_raw = _raw_json(dns_rest[0]) if dns_rest and _ok(dns_rest[0]).strip() else None
    m_rows = re.findall(r'(?m)^tailscaled_([a-z0-9_]+?)(?:_total|_packets)?(?:\{[a-zA-Z0-9_]+="([^"]+)"\})?\s+(-?\d+(?:\.\d+)?)$', _ok(met_r))
    sc = {n: int(float(v)) for n, lbl, v in m_rows if not lbl}
    bks = {k: frozendict({lbl: int(float(v)) for n, lbl, v in m_rows if lbl and n == k}) for k in ("inbound_bytes", "outbound_bytes", "inbound_dropped", "outbound_dropped")}
    metrics = frozendict(bks, advertised_routes=sc.get("advertised_routes", 0), approved_routes=sc.get("approved_routes", 0), home_derp_region_id=sc.get("home_derp_region_id")) if m_rows else None
    p_keys = ("OS", "CurAddr", "PeerRelay", "Relay", "Online", "Active", "ExitNode", "Tags", "AllowedIPs", "RxBytes", "TxBytes", "LastHandshake", "KeyExpiry", "Expired")
    p_snake, now = tuple((k, re.sub(r"(?<=[a-z])(?=[A-Z])", "_", k).lower()) for k in p_keys), datetime.now(UTC)

    def peer(n: _Obj, /) -> _Obj:
        dns_n, ips = (_str(n, "DNSName") or "").rstrip("."), _seq(n, "TailscaleIPs")
        name = dns_n.partition(".")[0] or _str(n, "HostName") or (str(ips[0]) if ips else "unknown")
        pc_s = "offline" if not n.get("Online") else "idle" if not n.get("Active") else ("direct" if n.get("CurAddr") else "peer_relay" if n.get("PeerRelay") else "derp")
        return frozendict({s: n.get(k) for k, s in p_snake}, ips=n.get("TailscaleIPs"), name=name, dns_name=dns_n or None, path_class=pc_s)

    peers = (peer(_map(v)) for v in _map(st, "Peer").values())
    peers_t = tuple(sorted(peers, key=lambda p: (p["online"] is not True, p["active"] is not True, str(p["name"]))))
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


def _classify_tailscale(ts: _Obj, /, *, probes: Sequence[_Obj] = (), api: _Obj | None = None) -> tuple[_Finding, ...]:
    nc, cfg, pc, met, pol = _map(ts, "netcheck"), _map(ts, "prefs"), _map(ts, "peers", "counts"), _map(ts, "metrics"), _map(api, "policy")
    fn, hw, p_derp = _seq(ts, "exposure", "funnel"), _seq(ts, "warnings"), tuple(str(p["peer"]) for p in probes if p.get("ok") is True and p.get("path") == "derp")
    devices = _map(api, "devices")
    exp = tuple(map(str, _seq(devices or _map(ts, "peers"), "expiring")))
    ssh = tuple(map(str, _seq(devices, "tailscale_ssh"))) or (("self",) if cfg.get("ssh") is True else ())
    in_drop, out_err = sum(v for v in _map(met, "inbound_dropped").values() if isinstance(v, int)), _int(met, "outbound_dropped", "error") or 0
    pend, adv_r, app_r = _seq(api, "devices", "pending_routes"), _int(met, "advertised_routes") or 0, _int(met, "approved_routes") or 0
    derp_on, perm = ((_int(ts, "peers", "active") or 0) > 0 and (_int(pc, "derp") or 0) > 0) or bool(p_derp), pol.get("has_danger_all") is True or pol.get("has_wildcard_grant") is True
    ev_nat = f"mapping_varies=True, ipv6={nc.get('IPv6')}, upnp={nc.get('UPnP')}, pmp={nc.get('PMP')}, pcp={nc.get('PCP')}"
    ev_derp = f"direct={pc.get('direct')}/{_at(ts, 'peers', 'active')}, relay={pc.get('peer_relay')}, derp={pc.get('derp')}, probed={', '.join(p_derp) or 'none'}, pref={nc.get('PreferredDERP')}"
    return (
        ()
        if ts.get("state") in {"not_installed", "Stopped", "error"}
        else (
            *_finding("tailscale_exit_node_active", f"exit_node={ts.get('exit_node')}", when=ts.get("exit_node") is not None),
            *_finding("tailscale_hard_nat_no_ipv6", ev_nat, when=nc.get("MappingVariesByDestIP") is True and nc.get("IPv6") is not True),
            *_finding("tailscale_derp_relay", ev_derp, when=derp_on),
            *_finding("tailscale_funnel_exposed", f"funnel={', '.join(str(e) for e in fn)}", when=bool(fn)),
            *_finding("tailscale_ssh_enabled", f"nodes={', '.join(ssh)}", when=bool(ssh)),
            *_finding("tailscale_health_warning", "; ".join(str(x) for x in hw[:3]), when=bool(hw)),
            *_finding("tailscale_packet_drops", f"in_drop={in_drop}, out_err={out_err}", when=in_drop > 0 or out_err > 0),
            *_finding("tailscale_key_expiring", f"nodes={', '.join(exp[:8])}", when=bool(exp)),
            *_finding("tailscale_unapproved_routes", f"approved={app_r}/{adv_r}, pending={', '.join(str(x) for x in pend[:8]) or 'self'}", when=adv_r > app_r or bool(pend)),
            *_finding("tailscale_legacy_acls", f"uses_grants={pol.get('uses_grants')}, uses_legacy_acls=True", when=pol.get("uses_legacy_acls") is True),
            *_finding("tailscale_permissive_policy", f"wildcard={pol.get('has_wildcard_grant')}, danger_all={pol.get('has_danger_all')}", when=perm),
        )
    )


# --- [COMMANDS]


async def diagnose(
    *,
    interface: str | None = None,
    baseline: Path | None = None,
    speed: bool = False,
    family_split: bool = False,
    count: PositiveInt = 10,
    interval_ms: PositiveInt = 50,
    speed_seconds: PositiveInt = 15,
    targets: tuple[str, ...] = (),
) -> _Out[object]:
    """Parallel read-only layer triage with optional speed tests.

    Args:
        interface: Network interface override.
        baseline: Compare JSON baseline.
        speed: Run networkQuality test.
        family_split: Run IPv4 vs IPv6 cfspeedtest.
        count: ICMP probes.
        interval_ms: Ping interval ms.
        speed_seconds: Max speed duration s.
        targets: Extra ping targets.

    Returns:
        Layer triage report, or the failure that stopped it.
    """

    async def snap_nettop() -> tuple[float, dict[tuple[str, int], tuple[int, int]]]:
        res = await _run_cmd(("nettop", "-P", "-L", "1", "-n", "-x", "-t", "external", "-J", "bytes_in,bytes_out"))
        rows = (p for ln in _ok(res).splitlines() if len(p := ln.rstrip(",").rsplit(",", 2)) == 3 and "." in p[0] and p[1].isdigit() and p[2].isdigit())
        return time.monotonic(), {(n, int(pid)): (int(r[1]), int(r[2])) for r in rows for n, _, pid in (r[0].rpartition("."),) if pid.isdigit()}

    async def cf(fam: str, /) -> _Obj:
        cf_r = _decode(await _run_cmd(("cfspeedtest", "-o", "json", f"--{fam}", "-n", "2", "-m", "10m")), dict[str, object])
        match cf_r:
            case _Failure(message):
                return frozendict(family=fam, error=message)
            case dict():
                rows = [_map(item) for item in _seq(cf_r, "speed_measurements")]
        dl, ul = (max(((_int(r, "payload_size") or 0, m) for r in rows if r.get("test_type") == k and (m := _flt(r, "median")) is not None), default=(0, None))[1] for k in ("Download", "Upload"))
        avg_ms, dl_m, ul_m = (round(v, 2) if v is not None else None for v in (_flt(cf_r, "latency_measurement", "avg_latency_ms"), dl, ul))
        return frozendict(family=fam, ip=_str(cf_r, "metadata", "ip"), colo=_str(cf_r, "metadata", "colo"), avg_latency_ms=avg_ms, dl_mbps=dl_m, ul_mbps=ul_m, error=None)

    match await anyio.gather(_baseline(_DiagBaseline, baseline), _resolve_route(interface), snap_nettop()):
        case (_Failure() as fault, _, _) | (_, _Failure() as fault, _):
            return fault
        case loaded, _Route() as route, (t0, nt0):
            gw, iface = _str(route.v4, "gateway"), route.interface
    c0, ping_t = psutil.net_io_counters(pernic=True).get(iface), (*(t for t in (gw, _WAN_V4, _WAN_V6) if t is not None), *targets)
    t_a = (_collect_stack(route), _collect_wifi(mode="cached", include_scan_lists=False), _collect_tailscale(include_dns=False))
    stack_d, (wifi_d, wf), (ts_d, _, _), lat_d = await anyio.gather(*t_a, _run_fping(ping_t, count=count, interval_ms=interval_ms))
    (t1, nt1), c1 = await snap_nettop(), psutil.net_io_counters(pernic=True).get(iface)
    dt = max(t1 - t0, 0.05)
    raw_p = ((n, pid, max(0, rx2 - rx1) / dt, max(0, tx2 - tx1) / dt) for (n, pid), (rx2, tx2) in nt1.items() for rx1, tx1 in (nt0.get((n, pid), (rx2, tx2)),))
    p_rows = (frozendict(process=n, pid=pid, rx_bytes_per_s=round(rx, 1), tx_bytes_per_s=round(tx, 1), total_bytes_per_s=round(rx + tx, 1)) for n, pid, rx, tx in raw_p if rx + tx > 0.0)
    proc_d = tuple(nlargest(10, p_rows, key=lambda r: _flt(r, "total_bytes_per_s") or 0.0))
    io_d = (max(0, c1.errin - c0.errin), max(0, c1.errout - c0.errout), max(0, c1.dropin - c0.dropin), max(0, c1.dropout - c0.dropout)) if c0 is not None and c1 is not None else None
    busy = any((_flt(p, "total_bytes_per_s") or 0.0) >= 1_048_576.0 for p in proc_d[:3])
    pre_lat, run_cf = (pl := _classify_latency(lat_d, gw, busy=busy)), family_split or (speed and any(f.code == "ipv4_v6_gap" for f in pl))
    nq_c = ("networkQuality", "-s", "-c", "-M", str(speed_seconds), *(("-I", interface) if interface is not None else ()))
    match _decode(await _run_cmd(nq_c), dict[str, object]) if speed else None:
        case None:
            nq = None
        case _Failure(message):
            nq = frozendict(error=message)
        case d:
            dl_m, ul_m, br = (round(v / s, 2) if (v := _flt(d, k)) is not None else None for k, s in (("dl_throughput", 1e6), ("ul_throughput", 1e6), ("base_rtt", 1.0)))
            dl_rm, ul_rm, ep = *(round(v, 1) if (v := _flt(d, k)) is not None else None for k in ("dl_responsiveness", "ul_responsiveness")), _str(d, "test_endpoint")
            p_dl, p_ul = (round(mv, 2) if (mv := max((v for x in _seq(d, f"lud_self_{s}_h2_req_resp") if (v := _flt(x)) is not None), default=None)) is not None else None for s in ("dl", "ul"))
            pr, ec, l4 = (max(((x, _flt(v) or 0.0) for x, v in _map(d, "other", s).items()), key=lambda p: p[1], default=(None, 0.0))[0] for s in ("protocols_seen", "ecn_values", "l4s_enablement"))
            nq = frozendict[str, object](dl_mbps=dl_m, ul_mbps=ul_m, base_rtt_ms=br, dl_rpm=dl_rm, ul_rpm=ul_rm, peak_dl_ms=p_dl, peak_ul_ms=p_ul, protocol=pr, ecn=ec, l4s=l4, endpoint=ep, error=None)
    cf_v4, cf_v6 = (await cf("ipv4"), await cf("ipv6")) if run_cf else (None, None)
    speed_blk = frozendict(network_quality=nq, cloudflare_v4=cf_v4, cloudflare_v6=cf_v6) if speed or family_split else None
    lat_f = _classify_latency(lat_d, gw, busy=busy, speed=speed_blk) if speed_blk is not None else pre_lat
    findings = _dedupe(wf, lat_f, _classify_tailscale(ts_d), _classify_stack(stack_d, proc_d, io_d=io_d, speed=speed_blk))
    match loaded:
        case _DiagBaseline() as held:
            ol = {str(x["host"]): x for x in held.latency if "host" in x}
            lm = {str(x["host"]): x for x in lat_d}
            og, ng, bn, an = ol.get(_str(held.stack, "route_v4", "gateway") or ""), lm.get(gw or ""), _at(held.speed, "network_quality"), _at(speed_blk, "network_quality")
            m_gw = ((f"gateway_{k}", _flt(og, f"{k}_ms"), _flt(ng, f"{k}_ms"), "ms") for k in ("p50", "p95", "max"))
            m_wn = ((f"wan_{t}_p50", _flt(ol.get(h), "p50_ms"), _flt(lm.get(h), "p50_ms"), "ms") for t, h in (("v4", _WAN_V4), ("v6", _WAN_V6)))
            m_wf = ((m, _flt(held.wifi, "wdutil", k), _flt(wifi_d, "wdutil", k), u) for m, k, u in (("wifi_cca", "cca_pct", "%"), ("wifi_tx_rate", "tx_rate_mbps", "Mbps")))
            m_nq = ((m, _flt(bn, k), _flt(an, k), u) for m, k, u in (("download", "dl_mbps", "Mbps"), ("upload", "ul_mbps", "Mbps"), ("dl_rpm", "dl_rpm", "RPM"), ("ul_rpm", "ul_rpm", "RPM")))
            oc, nc = {f.code for f in held.findings}, {f.code for f in findings}
            metrics = ((n, b, a, u) for n, b, a, u in (*m_gw, *m_wn, *m_wf, *m_nq) if b is not None or a is not None)
            deltas = tuple(frozendict(metric=n, before=b, after=a, delta=round(a - b, 2) if b is not None and a is not None else None, unit=u) for n, b, a, u in metrics)
            comparison = frozendict(baseline_path=str(baseline), baseline_timestamp=held.timestamp, deltas=deltas, resolved_findings=tuple(sorted(oc - nc)), new_findings=tuple(sorted(nc - oc)))
        case _:
            comparison = None
    return frozendict(timestamp=_now_iso(), stack=stack_d, wifi=wifi_d, tailscale=ts_d, latency=lat_d, top_processes=proc_d, speed=speed_blk, findings=findings, comparison=comparison)


async def wifi(*, interface: str | None = None, scan: _ScanMode = "active") -> _Out[object]:
    """Merge CoreWLAN radio/overlap scan with wdutil.

    Args:
        interface: Network interface override.
        scan: Scan mode.

    Returns:
        Radio, coexistence, spectrum, and wdutil report with findings.
    """
    return (await _collect_wifi(mode=scan, interface=interface))[0]


async def tailscale(*, probe: bool = False, api: bool = False, peers: tuple[str, ...] = ()) -> _Out[object]:
    """Inspect Tailscale paths, NAT, DNS, metrics, probes, policy.

    Args:
        probe: Live tailscale ping probes.
        api: Include tscli policy/device audit.
        peers: Peers to probe.

    Returns:
        Tailnet summary, probes, and policy audit with findings.
    """

    async def probe_peer(spec: tuple[str, str], /) -> _Obj:
        peer, target = spec
        res = await _run_cmd(("tailscale", "ping", "--c", "5", target))
        scales, rx = {"ns": 1e-6, "\u00b5s": 1e-3, "\u03bcs": 1e-3, "us": 1e-3, "ms": 1.0, "s": 1000.0}, r"^pong from \S+ \([^)]+\) via (\S+) in (\d+(?:\.\d+)?)(ns|\u00b5s|\u03bcs|us|ms|s)$"
        pongs = tuple((m.group(1), round(float(m.group(2)) * scales[m.group(3)], 2)) for ln in _ok(res).splitlines() if (m := re.match(rx, ln.strip())) is not None)
        match pongs:
            case (*earlier, (route, rtt)):
                path = "derp" if route.startswith("DERP(") else "peer_relay" if route.startswith("peer-relay") else ("direct_ipv6" if route.startswith("[") else "direct_ipv4")
                upg = any(r.startswith("DERP(") for r, _ in earlier) and path != "derp"
                return frozendict(peer=peer, target=target, ok=True, path=path, endpoint=route, rtt_ms=rtt, attempts=len(pongs), upgraded_from_derp=upg, error=None)
            case _:
                err = res.error if isinstance(res, _Failure) else (res.strip() or "no pong received")
                return frozendict(peer=peer, target=target, ok=False, path="unreachable", endpoint=None, rtt_ms=None, attempts=0, upgraded_from_derp=False, error=err)

    async def ts_api() -> _Obj:
        dev_r, dns_r, pol_r = await anyio.amap(_run_cmd, [("tscli", *s.split()) for s in ("list devices --all -o json", "get dns configuration -o json", "get policy --json")])
        match shutil.which("tscli"), dev_r, dns_r, pol_r:
            case None, _, _, _:
                return frozendict(error="tscli not installed")
            case _, _Failure(dev), _Failure(dns), _Failure(pol):
                return frozendict(error=dev or dns or pol or "tscli failed")
            case _:
                devs, pol = tuple(map(_map, _seq(_decode(dev_r, list[object])))), _map(_decode(pol_r, dict[str, object]))
        grants, named, now = [_map(g) for g in _seq(pol, "grants")], [((_str(d, "name") or "").partition(".")[0] or (_str(d, "hostname") or "unknown"), d) for d in devs], datetime.now(UTC)
        unauth, outd = tuple(n for n, d in named if d.get("authorized") is False), tuple(n for n, d in named if d.get("updateAvailable") is True)
        exp = tuple(n for n, d in named if _is_key_expiring(d.get("expires"), now=now, disabled=bool(d.get("keyExpiryDisabled"))))
        pend = tuple(n for n, d in named if {str(x) for x in _seq(d, "advertisedRoutes")} - {str(x) for x in _seq(d, "enabledRoutes")})
        wild = any(any(str(x) == "*" for x in _seq(g, "src")) and any(str(x) == "*" for x in _seq(g, "dst")) for g in grants)
        d_all, owners = "autogroup:danger-all" in _ok(pol_r), tuple(sorted(str(k) for k in _map(pol, "tagOwners")))
        dev_d = frozendict(
            total=len(devs),
            tagged=sum(bool(d.get("tags")) for d in devs),
            tailscale_ssh=tuple(n for n, d in named if d.get("sshEnabled") is True),
            incoming_blocked=tuple(n for n, d in named if d.get("blocksIncomingConnections") is True),
            exit_nodes=tuple(n for n, d in named if {"0.0.0.0/0", "::/0"}.issubset(_seq(d, "enabledRoutes"))),
            unauthorized=unauth,
            expiring=exp,
            pending_routes=pend,
            outdated=outd,
        )
        pol_d = frozendict(uses_grants=bool(grants), uses_legacy_acls=bool(pol.get("acls")), has_ssh_rules=bool(pol.get("ssh")), has_wildcard_grant=wild, has_danger_all=d_all, tag_owners=owners)
        return frozendict(devices=dev_d, dns=_raw_json(dns_r), policy=pol_d, error=None)

    summary, dns_st, peer_infos = await _collect_tailscale()
    by_name = {str(p["name"]).lower(): p for p in peer_infos}
    sel = [p for p in peer_infos if p.get("online") is True] if not peers else [by_name.get(req.lower()) or frozendict(name=req, ips=(req,)) for req in peers]
    targets = tuple((str(p["name"]), str(ips[0]) if (ips := _seq(p, "ips")) else str(p["name"])) for p in sel) if (probe or peers) and summary.get("state") == "Running" else ()
    prober = anyio.amap(probe_peer, targets)
    raw_p, api_audit = await anyio.gather(prober, ts_api()) if api else (await prober, None)
    probes, met, derp = tuple(raw_p), summary.get("metrics"), summary.get("derp_regions_ms")
    findings = _dedupe(_classify_tailscale(summary, probes=probes, api=api_audit))
    return frozendict(timestamp=_now_iso(), summary=summary, dns=dns_st, metrics=met, derp_regions_ms=derp, peers=peer_infos, probes=probes, api_audit=api_audit, findings=findings)


async def monitor(*, wifi: bool = False, duration: NonNegativeInt = 15, interval_ms: PositiveInt = 100, targets: tuple[str, ...] = (), out: Path | None = None) -> _Out[object]:
    """Stream latency monitor and optional Wi-Fi telemetry.

    Args:
        wifi: Stream Wi-Fi.
        duration: Seconds (0 until SIGINT/SIGTERM).
        interval_ms: Ping interval ms.
        targets: Ping targets.
        out: Append NDJSON events and summary to path.

    Returns:
        Latency, Wi-Fi sample, and finding summary of the whole run.
    """
    async with await anyio.open_file(out, "ab") if out is not None else nullcontext() as sink:
        gw = _rx(r"(?m)^\s*gateway:\s*(\S+)", _ok(await _run_cmd(("route", "-n", "get", "default"))))
        chosen = targets or tuple(t for t in (gw, _WAN_V4, _WAN_V6) if t is not None)
        count, started_iso, started_mono = None if duration == 0 else max(1, (duration * 1000 + interval_ms - 1) // interval_ms), _now_iso(), time.monotonic()
        lock, encoder = anyio.Lock(), msgspec.json.Encoder()

        async def emit_ndjson(obj: object, /) -> None:
            match sink:
                case None:
                    return
                case _:
                    async with lock:
                        await sink.write(encoder.encode_lines((obj,)))
                        await sink.flush()

        async def sample(raw: bytes, /) -> _Obj:
            ts, elapsed = _now_iso(), round(time.monotonic() - started_mono, 3)
            view = _decoder(dict[str, object])(raw).default_value(None)
            wd = _parse_wdutil(await _run_cmd(("sudo", "-n", "wdutil", "info")))
            item = frozendict(_wifi_metrics(view, wd), timestamp=ts, elapsed_s=elapsed)
            await emit_ndjson(frozendict(kind="wifi", timestamp=ts, elapsed_s=elapsed, wifi=item))
            return item

        async def watch_wifi(stream: ByteReceiveStream | None, /) -> tuple[_Obj, ...]:
            return tuple([await sample(raw) async for raw in _lines(stream)])

        opened = await _attempt(anyio.open_process((*_WIFI_CMD, "--watch", "2000"), stderr=subprocess.DEVNULL), OSError) if wifi else None
        readings: Awaitable[tuple[_Obj, ...]] | None
        async with AsyncExitStack() as cleanup:
            match opened:
                case Ok(proc):
                    radio = await cleanup.enter_async_context(proc)
                    tasks = await cleanup.enter_async_context(anyio.create_task_group())
                    cleanup.callback(catch(radio.terminate, exception=ProcessLookupError))
                    readings = tasks.start_soon(watch_wifi, radio.stdout)
                case _:
                    readings = None
            lat_rows = await _run_fping(chosen, count=count, interval_ms=interval_ms, started=started_mono, emit=emit_ndjson if sink is not None else None)
        dur_s, findings = round(time.monotonic() - started_mono, 2), _dedupe(_classify_latency(lat_rows, gw))
        report = frozendict(started_at=started_iso, duration_s=dur_s, interval_ms=interval_ms, targets=lat_rows, wifi_samples=await readings if readings is not None else (), findings=findings)
        await emit_ndjson(report)
        return report


async def audit(*, interface: str | None = None, dns_domain: str = "example.com") -> _Out[object]:
    """Audit stack, Wi-Fi, parity, DNS, Tailscale, firewall, listeners.

    Args:
        interface: Network interface override.
        dns_domain: DNS probe domain.

    Returns:
        Host audit report with findings, or the failure that stopped it.
    """
    match await _resolve_route(interface):
        case _Failure() as fault:
            return fault
        case _Route() as route:
            gw, tag, dom = _str(route.v4, "gateway"), f"{time.monotonic_ns() & 0xFFFFFFFF:x}", dns_domain
    srv, ping_t = gw or "system", tuple(t for t in (gw, _WAN_V4, _WAN_V6) if t is not None)

    async def probe_dns(spec: tuple[str, str, str, str], /) -> _Obj:
        lbl, s, q, exp = spec
        rows = _decode(await _run_cmd(("q", "--format=json", "--timeout=2s", "A", q, *((f"@{s}",) if s != "system" else ()))), list[object])
        row = _map(rows[0]) if isinstance(rows, list) and rows else frozendict()
        reply = _map(replies[0]) if (replies := _seq(row, "replies")) else frozendict()
        error = rows.error if isinstance(rows, _Failure) else None if rows else "empty q response"
        ans = tuple(val for a in _seq(reply, "answer") for k in ("a", "aaaa", "ptr", "cname") if (val := _str(a, k)) is not None)
        t_ms = round(t / 1e6, 2) if (t := _flt(row, "time")) is not None else None
        return frozendict(label=lbl, server=_str(row, "server") or s, query=q, cached_expectation=exp, time_ms=t_ms, rcode=_int(reply, "rcode"), answers=ans, error=error)

    async def dns_posture() -> tuple[_Obj, ...]:
        w1 = (("warmup", srv, dom, "warmup"), ("local_uncached", srv, f"probe-l-{tag}.{dom}", "uncached"), ("direct_cf_udp", _WAN_V4, dom, "direct"))
        w2 = (("direct_cf_uncached", _WAN_V4, f"probe-d-{tag}.{dom}", "uncached"), ("direct_cf_doh", "https://1.1.1.1/dns-query", dom, "doh"))
        _, loc_u, cf_udp, cf_u, cf_doh = await anyio.amap(probe_dns, (*w1, *w2))
        loc_c, sys_c = await anyio.amap(probe_dns, (("local_cached", srv, dom, "cached"), ("system_cached", "system", dom, "cached")))
        return (loc_c, loc_u, sys_c, cf_udp, cf_u, cf_doh)

    async def host_posture() -> tuple[_Obj, _Obj]:
        tcp_c, udp_c = ("lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcunPT"), ("lsof", "-nP", "-iUDP", "-F", "pcunPT")
        fw_c = ("/usr/libexec/ApplicationFirewall/socketfilterfw", "--getglobalstate", "--getstealthmode", "--getblockall", "--getallowsigned")
        fw_r, pf_r, tcp, udp = await anyio.amap(_run_cmd, (fw_c, ("sudo", "-n", "pfctl", "-s", "info"), ("sudo", "-n", *tcp_c), ("sudo", "-n", *udp_c)))
        priv = isinstance(tcp, str) and isinstance(udp, str)
        tcp, udp = (tcp, udp) if priv else await anyio.amap(_run_cmd, (tcp_c, udp_c))
        text = _ok(fw_r).lower()
        fields = {"app_firewall_enabled": r"(?:state = |firewall is )([012]|enabled|disabled)", "stealth_mode": r"stealth mode (?:is )?(on|off|enabled|disabled)"}
        block = _rx(r"block all state set to (enabled|disabled)", text)
        signed = {f"allow_signed_{key}": rf"{name} signed software (enabled|disabled|on|off)" for key, name in (("builtin", "built-in"), ("downloaded", "downloaded"))}
        states = {key: value in {"1", "2", "enabled", "on"} if (value := _rx(pattern, text)) is not None else None for key, pattern in (fields | signed).items()}
        pf = _rx(r"status: (enabled|disabled)", _ok(pf_r).lower())
        blocked = block == "enabled" if block is not None else True if "block all incoming connections" in text else None
        fw = frozendict(states, block_all=blocked, pf_enabled=pf == "enabled" if pf is not None else None, error=fw_r.error if isinstance(fw_r, _Failure) else None)
        blks = ((p, lns[0], lns) for p, r in (("tcp", tcp), ("udp", udp)) for blk in f"\n{_ok(r)}".split("\np")[1:] if (lns := blk.splitlines()))
        meta = ((p, int(p0) if p0.isdigit() else 0, next((s[1:] for s in lns if s.startswith("c")), ""), next((s[1:] for s in lns if s.startswith("u")), ""), lns) for p, p0, lns in blks)
        ends = ((p, c, i, u, h, pr) for p, i, c, u, lns in meta for s in lns if s.startswith("n") and "->" not in s and s != "n*:*" and ":" in s for h, _, pr in (s[1:].rpartition(":"),))
        s_rows = {
            frozendict(protocol=p, process=c, pid=i, user=u, address=h, port=int(r) if r.isdigit() else None, scope="loopback" if h in _LOOPBACK else "lan_or_wildcard") for p, c, i, u, h, r in ends
        }
        socks = tuple(sorted(s_rows, key=lambda r: (str(r["scope"]), str(r["protocol"]), _int(r, "port") or 0, str(r["process"]))))
        exp, lo = tuple(s for s in socks if s["scope"] == "lan_or_wildcard"), tuple(s for s in socks if s["scope"] == "loopback")
        return fw, frozendict(privileged=priv, loopback_count=len(lo), lan_or_wildcard_count=len(exp), lan_or_wildcard=exp, loopback=lo)

    t_a = (_collect_stack(route), _collect_wifi(mode="cached", include_scan_lists=False), _run_fping(ping_t, count=10, interval_ms=50))
    stack_d, (wifi_d, wf), lat_d, dns_d, (ts_d, _, _), (fw_d, ls_d) = await anyio.gather(*t_a, dns_posture(), _collect_tailscale(include_dns=False), host_posture())
    lt, dt, exp_n = _flt(dns_d[0], "time_ms"), _flt(dns_d[3], "time_ms"), _int(ls_d, "lan_or_wildcard_count") or 0
    sample = ", ".join(f"{_at(s, 'process')}:{_at(s, 'protocol')}/{_at(s, 'port')}" for s in _seq(ls_d, "lan_or_wildcard")[:8])
    base_f = (*wf, *_classify_latency(lat_d, gw), *_classify_tailscale(ts_d), *_classify_stack(stack_d, ()))
    findings = _dedupe(
        base_f,
        _finding("app_firewall_disabled", f"app_firewall=False, stealth={fw_d.get('stealth_mode')}, pf={fw_d.get('pf_enabled')}", when=fw_d.get("app_firewall_enabled") is False),
        _finding("lan_wildcard_listeners", f"privileged_lsof={ls_d.get('privileged')}, sample=[{sample}]", when=exp_n > 0, summary=f"{exp_n} listening sockets bind LAN or wildcard interfaces"),
        _finding("slow_local_dns", f"local_cached={lt} ms ({_at(dns_d[0], 'server')}), direct_1.1.1.1={dt} ms", when=lt is not None and dt is not None and lt > dt * 1.5),
    )
    return frozendict(timestamp=_now_iso(), stack=stack_d, wifi=wifi_d, latency_parity=lat_d, dns_probes=dns_d, tailscale=ts_d, firewall=fw_d, listeners=ls_d, findings=findings)


async def lan(*, interface: str | None = None, baseline: Path | None = None, active: bool = False, dns: bool = True) -> _Out[object]:
    """Inventory LAN hosts, vendors, PTR, mDNS, Bonjour, classes, diff.

    Args:
        interface: Network interface override.
        baseline: Compare JSON baseline.
        active: Active nmap ARP scan on private /22+.
        dns: Reverse PTR and mDNS lookups.

    Returns:
        LAN host inventory with findings and baseline diff, or the failure that stopped it.
    """
    match await anyio.gather(_baseline(_LanBaseline, baseline), _resolve_route(interface)):
        case (_Failure() as fault, _) | (_, _Failure() as fault):
            return fault
        case loaded, _Route() as route:
            gw, iface, iface_ip, ipv4_net = _str(route.v4, "gateway"), route.interface, route.address, route.network

    async def bonjour(iface_ip: str | None, /) -> tuple[tuple[str, ...], frozendict[str, tuple[str, ...]], frozendict[str, str]]:
        found = set[tuple[str, str]]()

        def on_svc(service_type: str, name: str, state_change: ServiceStateChange, **_context: object) -> None:
            match state_change:
                case ServiceStateChange.Added | ServiceStateChange.Updated:
                    found.add((service_type, name))
                case ServiceStateChange.Removed:
                    found.discard((service_type, name))

        async with AsyncZeroconf(interfaces=[iface_ip]) if iface_ip is not None else AsyncZeroconf() as azc:
            await azc.zeroconf.async_wait_for_start()
            svc_q = ["_services._dns-sd._udp.local.", *(f"{s}.local." for s in sorted(_BONJOUR_INSPECT))]
            async with AsyncServiceBrowser(azc.zeroconf, svc_q, handlers=[on_svc]):
                await anyio.sleep(0.4)
            advertised = {n.removesuffix(".local.") for s, n in found if s == svc_q[0]}
            ordered = sorted(p for p in found if p[0] != svc_q[0])
            infos = await anyio.amap(lambda p: azc.async_get_service_info(p[0], p[1], timeout=250), ordered)

        def service(svc: str, info: ServiceInfo, /) -> tuple[str, tuple[str, ...], str | None]:
            srv = (info.server.rstrip(".").lower(),) if info.server is not None and info.server else ()
            keys = (*(ip for ip in info.parsed_addresses() if ip not in _LOOPBACK and not ip.lower().startswith("fe80:")), *srv)
            props = info.decoded_properties
            parts, md = tuple(dict.fromkeys(p for k in ("manufacturer", "integrator", "model") if (p := props.get(k)) is not None and p)), props.get("md")
            model = " ".join(parts) if parts else (props.get("am") or (md if md is not None and md and (svc == "_googlecast._tcp" or not all(c in "0123456789," for c in md)) else props.get("fn")))
            return svc, keys, model

        services = tuple(service(s.removesuffix(".local."), info) for (s, _), info in zip(ordered, infos, strict=True) if info is not None)
        rows = tuple((key, svc, model) for svc, keys, model in services for key in keys)
        by_host = frozendict(map_reduce(rows, lambda r: r[0], lambda r: r[1], lambda services: tuple(sorted(set(services)))))
        models = frozendict((key, model) for key, _, model in reversed(rows) if model is not None and model)
        return tuple(sorted(advertised.union(svc for svc, _, _ in services))), by_host, models

    def parse_nmap(raw: bytes, /) -> dict[str, tuple[str | None, str | None, str | None, float | None]]:
        parsed = catch(etree.fromstring, exception=etree.XMLSyntaxError)(raw)
        up = (node for node in parsed.ok.iterfind("host") if (status := node.find("status")) is None or status.get("state") == "up") if isinstance(parsed, Ok) else ()
        addresses = ((node, {a.get("addrtype"): a.attrib for a in node.iterfind("address")}) for node in up)
        rows = ((ip, a.get("mac", {}), node) for node, a in addresses if (ip := a.get("ipv4", {}).get("addr")) is not None and ip)
        return {
            ip: (
                _norm_mac(mac.get("addr")),
                mac.get("vendor") or None,
                next((name for n in node.iterfind(".//hostname") if (name := n.get("name")) is not None and name), None),
                round(ms / 1000, 2) if ms is not None else None,
            )
            for ip, mac, node in rows
            for ms in (next((_pint(t.get("srtt")) for t in reversed(node.findall("times"))), None),)
        }

    safe_cidr = str(ipv4_net) if ipv4_net is not None and ipv4_net.is_private and ipv4_net.prefixlen >= 22 else None
    base_lan = (("sudo", "-n", "arp", "-an"), ("sudo", "-n", "ndp", "-an"), ("tshark", "--log-level", "warning", "-G", "manuf"))
    cmds = (*base_lan, ("sudo", "-n", "nmap", "-sn", "-PR", "-oX", "-", safe_cidr)) if active and safe_cidr is not None else base_lan
    stack_d, cmds_out, (b_svcs, b_host_svcs, b_host_mods) = await anyio.gather(_collect_stack(route), anyio.amap(_run_cmd, cmds), bonjour(iface_ip))
    ifc, dhcp, (arp_r, ndp_r, manuf_r, *nmap_rest) = _map(stack_d, "interface"), _map(stack_d, "dhcp"), cmds_out
    self_ip, self_mac, bcast = _str(ifc, "ipv4"), _str(ifc, "mac"), ipv4_net.broadcast_address if ipv4_net is not None else None
    arp_hits = [(m.group(1), m.group(2)) for ln in _ok(arp_r).splitlines() if (m := re.match(r"^\?\s+\((\d+\.\d+\.\d+\.\d+)\)\s+at\s+(\S+)\s+on\s+(\S+)", ln)) and m.group(3) == iface]
    arp_map = {ip: mac for ip, raw in arp_hits if (mac := _norm_mac(raw)) is not None and not int(mac[:2], 16) & 1 and not (a4 := ipaddress.IPv4Address(ip)).is_multicast and a4 != bcast}
    ndp_raw = ((m.group(1), _norm_mac(m.group(2))) for ln in _ok(ndp_r).splitlines()[1:] if (m := re.match(r"^([0-9a-fA-F:]+)(?:%\S+)?\s+(\S+)\s+(\S+)\s+", ln)) and m.group(3) == iface)
    ndp_hits = [(mac, addr) for addr, mac in ndp_raw if mac is not None and not int(mac[:2], 16) & 1 and not addr.lower().startswith("fe80:")]
    ndp_mac = {mac: tuple(dict.fromkeys(sorted(a for _, a in grp))) for mac, grp in groupby(sorted(ndp_hits), key=lambda p: p[0])}
    nmap_map = parse_nmap(xml_t.encode()) if nmap_rest and (xml_t := _ok(nmap_rest[0]).strip()) else {}
    addresses = {*arp_map, *nmap_map, *(ip for ip in (self_ip, gw) if ip is not None)}
    parse_ip = catch(ipaddress.IPv4Address, exception=ipaddress.AddressValueError)
    all_ips = tuple(map(str, sorted(parsed.ok for ip in addresses if isinstance(parsed := parse_ip(ip), Ok))))
    needed_oui = frozenset(m[:8].upper() for m in (*arp_map.values(), *(v[0] for v in nmap_map.values()), self_mac) if m is not None)
    o_ps = (ln.split("\t") for ln in _ok(manuf_r).splitlines() if len(ln) >= 8 and ln[0] != "#" and ln[:8] in needed_oui)
    o_raw = ((ps, int(b) if b.isdigit() else 24, a.replace(":", "").ljust(12, "0")) for ps in o_ps if len(ps) >= 2 for a, _, b in (ps[0].strip().partition("/"),))
    o_ok = ((ps, b, hx) for ps, b, hx in o_raw if len(hx) == 12 and b in {24, 28, 36} and all(c in string.hexdigits for c in hx))
    oui = {(b, int(hx, 16) >> (48 - b)): next((x.strip() for x in ps[2:0:-1] if x.strip()), "") for ps, b, hx in o_ok}
    first_ns = next((str(x) for r in _seq(stack_d, "dns_resolvers") for x in _seq(r, "nameservers")[:1]), None)
    mdns_t = _udp_ptr_batch(all_ips, "224.0.0.251", 5353, 0.35, multicast=True) if dns and all_ips else None
    ptr_map, mdns_map = ({}, {}) if mdns_t is None else (await anyio.gather(_udp_ptr_batch(all_ips, u, 53, 0.5), mdns_t) if (u := gw or first_ns) is not None else ({}, await mdns_t))

    def host(ip: str, /) -> _Obj:
        nm_mac, nm_ven, nm_ptr, rtt = nmap_map.get(ip, (None, None, None, None))
        mac, ptr, mdns = nm_mac or arp_map.get(ip) or (self_mac if ip == self_ip else None), ptr_map.get(ip) or nm_ptr, mdns_map.get(ip)
        oui_v, v6s = int(mac.replace(":", ""), 16) if mac is not None else 0, ndp_mac.get(mac or "", ())
        priv = bool(oui_v >> 40 & 2) and not bool(oui_v >> 40 & 1)
        ven = nm_ven or (None if mac is None or priv else next((oui[b, oui_v >> (48 - b)] for b in (36, 28, 24) if (b, oui_v >> (48 - b)) in oui), None))
        bkeys = (ip, mdns.lower() if mdns is not None else "", f"{ptr.partition('.')[0].lower()}.local" if ptr is not None else "")
        svcs, mod = tuple(sorted({s for k in bkeys for s in b_host_svcs.get(k, ())})), next((b_host_mods[k] for k in bkeys if k in b_host_mods), None)
        leaf = "named" if ptr is not None or mdns is not None else "vendor_known" if ven is not None else "randomized_unknown" if priv else "unknown"
        txt = " ".join(p.lower() for p in (*(n.partition(".")[0] for n in (ptr, mdns) if n is not None), mod, ven) if p is not None and p)
        rc = next((c for c, sv, pat in _DEVICE_RULES if (sv and set(svcs) & sv) or (pat is not None and re.search(pat, txt) is not None)), "unknown")
        role, cls = ("gateway", "gateway") if ip == gw else ("self", "workstation") if ip == self_ip else (leaf, rc)
        return frozendict(ip=ip, mac=mac, private_mac=priv, vendor=ven, ptr_name=ptr, mdns_name=mdns, model=mod, services=svcs, ipv6_addresses=v6s, rtt_ms=rtt, role=role, device_class=cls)

    hosts = tuple(map(host, all_ips))
    priv_ips = tuple(str(h["ip"]) for h in hosts if h["private_mac"] is True)
    match loaded:
        case None:
            diff = None
        case _LanBaseline():
            oip, nip = {str(h["ip"]): h for h in loaded.hosts if "ip" in h}, {str(h["ip"]): h for h in hosts}
            omac, nmac = {m: h for h in oip.values() if (m := _str(h, "mac")) is not None}, {m: h for h in hosts if (m := _str(h, "mac")) is not None}
            added, removed = tuple(h for ip, h in nip.items() if ip not in oip and _str(h, "mac") not in omac), tuple(h for ip, h in oip.items() if ip not in nip and _str(h, "mac") not in nmac)
            ip_c = tuple(frozendict(key=m, before=omac[m].get("ip"), after=h.get("ip")) for m, h in nmac.items() if m in omac and omac[m].get("ip") != h.get("ip"))
            mac_c = tuple(frozendict(key=ip, before=oip[ip].get("mac"), after=h.get("mac")) for ip, h in nip.items() if ip in oip and oip[ip].get("mac") != h.get("mac"))
            oname = {ip: _str(h, "ptr_name") or _str(h, "mdns_name") for ip, h in oip.items()}
            ren = tuple(frozendict(key=ip, before=oname[ip], after=na) for ip, h in nip.items() if dns and ip in oname and oname[ip] != (na := _str(h, "ptr_name") or _str(h, "mdns_name")))
            chg = {str(h["ip"]) for h in added} | {str(c["after"]) for c in ip_c} | {str(c["key"]) for c in (*mac_c, *ren)}
            diff = frozendict(
                baseline_path=str(baseline), added=added, removed=removed, ip_changed=ip_c, mac_changed=mac_c, renamed=ren, unchanged_count=sum(ip in oip and ip not in chg for ip in nip)
            )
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
    return frozendict(timestamp=_now_iso(), network=net_d, dhcp=dhcp, ipv6_ra=ra, counts=cnt_d, bonjour_services=b_svcs, class_counts=cls_c, hosts=hosts, diff=diff, findings=fnds)


async def _udp_ptr_batch(ips: Sequence[str], server: str, port: int, timeout_s: float, /, *, multicast: bool = False) -> dict[str, str]:
    base = int.from_bytes(os.urandom(2), "big")
    by_name = {f"{ipaddress.IPv4Address(ip).reverse_pointer}.": ip for ip in ips}

    def question(name: str, txid: int, /) -> bytes:
        query = DNSOutgoing(0 if multicast else 0x0100, multicast=multicast, id_=txid)
        query.add_question(DNSQuestion(name, 12, 0x8001 if multicast else 1))
        return query.packets()[0]

    queries = tuple((name, 0 if multicast else (base + idx) & 0xFFFF) for idx, name in enumerate(by_name, 1))
    by_id = {txid.to_bytes(2, "big"): by_name[name] for name, txid in queries if not multicast}

    def answers(data: bytes, /) -> dict[str, str | None]:
        known = {ip: None for ip in (by_id.get(data[:2]),) if ip is not None}
        records = DNSIncoming(data).answers() if multicast or known else ()
        return {**known, **{ip: ptr.alias.rstrip(".") for ptr in records if isinstance(ptr, DNSPointer) and ptr.alias and (ip := by_name.get(ptr.name.lower())) is not None}}

    sock = (await _attempt(anyio.create_udp_socket(family=socket.AF_INET6 if ":" in server else socket.AF_INET), OSError)).default_value(None)
    match sock:
        case None:
            return {}
        case _:
            pass
    async with sock:
        sent = (await _attempt(sock.sendto(question(name, txid), server, port), OSError) for name, txid in queries)
        match await anext((failure async for failure in sent if isinstance(failure, Error)), None):
            case Error():
                return {}
            case _:
                pass
        deadline = anyio.current_time() + timeout_s

        async def receive() -> dict[str, str | None] | None:
            with anyio.CancelScope(deadline=deadline):
                return (await _attempt(sock.receive(), OSError)).map(lambda packet: answers(packet[0])).default_value(None)
            return None

        responses = AsyncSeq(await receive() async for _ in anyio.itertools.count())
        states = responses.scan(lambda state, reply: ((reply or {}) | state[0], reply is None), (dict[str, str | None](), False))
        resolved = await anext(result async for result, done in states if done or len(result) == len(by_name))
        return {ip: name for ip, name in resolved.items() if name is not None}


async def remote(host: str, /) -> _Out[object]:
    """Audit remote Linux host over one SSH probe.

    Args:
        host: SSH host or user@host.

    Returns:
        Remote stack, firewall, listener, and Tailscale report, or the failure of the SSH probe.
    """
    res = await _run_cmd((
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=5",
        host,
        (
            "{ printf '===A===\\n';ip -j addr||echo '[]';printf '\\n===R4===\\n';ip -j -4 route||echo '[]';printf '\\n===R6===\\n';ip -j -6 route||echo '[]';printf '\\n===Q===\\n';tc -j -s qdisc show||echo '[]';"
            'printf \'\\n===N===\\n\';NIC=$(ip -4 route show default|awk \'{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}\');echo "$NIC";printf \'===E===\\n\';[ -n "$NIC" ]&&ethtool -k "$NIC";'
            "printf '===S===\\n';sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max net.core.wmem_max net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle "
            "net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.ipv4.conf.all.rp_filter;printf '===L===\\n';ss -H -tulnp||ss -H -tuln;printf '===D===\\n';cat /proc/net/dev;printf '===SN===\\n';"
            "cat /proc/net/softnet_stat;printf '===CT===\\n';for f in count max buckets;do printf '%s=' \"$f\";cat /proc/sys/net/netfilter/nf_conntrack_$f||echo;done;printf '===F===\\n';nft list tables;"
            "echo '---U---';ufw status;printf '===T===\\n';tailscale status --json; } 2>/dev/null;true"
        ),
    ))
    match res:
        case _Failure(message):
            return _Failure(f"remote SSH probe failed for {host}: {message}")
        case str():
            secs = dict(zip((p := re.split(r"(?m)^===([A-Z0-9]+)===$\n?", res))[1::2], p[2::2], strict=True))
    nic = secs.get("N", "").strip() or None
    qdiscs = map(_map, _seq(_decode(secs.get("Q", ""), list[object])))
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
    ts_d = _decoder(dict[str, object])(secs.get("T", "")).default_value(None)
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
    raw_js = {k: _raw_json(secs.get(s, ""), b"[]") for k, s in (("addresses", "A"), ("routes_v4", "R4"), ("routes_v6", "R6"), ("qdiscs", "Q"))}
    sn = frozendict(cpus=len(sn_rows), dropped=sn_drop, time_squeeze=sn_sqz) if sn_rows else None
    ct = frozendict(count=cc_, max=cm, buckets=cb, used_pct=ct_pct, chain_ratio=ct_ratio) if ct_kv else None
    kernel = frozendict(sysctls=sysctls, offloads=offloads, interface_stats=dev_stats, softnet=sn, conntrack=ct)
    ls_d = frozendict(loopback_count=len(ss_p) - len(exp_s), lan_or_wildcard_count=len(exp_s), lan_or_wildcard=exp_s)
    return frozendict(raw_js, timestamp=_now_iso(), host=host, default_interface=nic, kernel=kernel, firewall=fw, listeners=ls_d, tailscale=ts_sum, findings=fnds)


# --- [COMPOSITION] ----------------------------------------------------------------------

app = App(name="network", help=__doc__, default_parameter=Parameter(negative_iterable=(), consume_multiple=True))
app.meta.group_parameters = Group("Session")
app.command(diagnose)
app.command(wifi)
app.command(monitor)
app.command(audit)
app.command(lan)
app.command(tailscale)
app.command(remote)


@app.meta.default
async def session(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], save: Path | None = None) -> int:
    """Run one subcommand and write its JSON result, or its failure on stderr.

    Args:
        tokens: Subcommand and its arguments.
        save: Save JSON snapshot.

    Returns:
        Exit status, the failure's own code for a failed subcommand.
    """
    command, bound, _ = app.parse_args(tokens)
    result = (await _attempt(command(*bound.args, **bound.kwargs), OSError, ExceptionGroup)).map_error(_Failure.io).merge()
    body = _report(result)
    saved = catch(Path.write_bytes, exception=OSError)(save, body) if save is not None and not isinstance(result, _Failure) else None
    fault = _Failure(f"cannot write snapshot {save}: {saved.error}") if isinstance(saved, Error) else result if isinstance(result, _Failure) else None
    (sys.stderr if fault else sys.stdout).buffer.write(_report(fault) if fault is not None else body)
    return fault.code if fault is not None else 0


# --- [ENTRY_POINTS] ---------------------------------------------------------------------

if __name__ == "__main__":
    app.meta()
