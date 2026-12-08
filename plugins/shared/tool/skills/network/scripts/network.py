#!/usr/bin/env -S uv run --locked --script
# /// script
# requires-python = ">=3.15"
# dependencies = ["anyio", "cyclopts", "defusedxml", "msgspec"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Diagnoses, monitors, audits, and organizes macOS network, Wi-Fi, LAN, and Tailscale state."""

from collections import Counter
from collections.abc import AsyncIterator, Iterable, Mapping, Sequence
import csv
from datetime import datetime, UTC
from enum import StrEnum
import io
import ipaddress
from itertools import groupby, pairwise
import math
from pathlib import Path
import re
import secrets
import shutil
import signal
import statistics
import subprocess
import sys
import time
from typing import Annotated

import anyio
from anyio.abc import ByteReceiveStream
from anyio.streams.buffered import BufferedByteReceiveStream
import cyclopts
import defusedxml.ElementTree
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class _Severity(StrEnum):
    HIGH = "high"
    MEDIUM = "medium"
    INFO = "info"


class _HostRole(StrEnum):
    GATEWAY = "gateway"
    SELF = "self"
    NAMED = "named"
    VENDOR_KNOWN = "vendor_known"
    RANDOMIZED_UNKNOWN = "randomized_unknown"
    UNKNOWN = "unknown"


class _DeviceClass(StrEnum):
    GATEWAY = "gateway"
    WORKSTATION = "workstation"
    MOBILE = "mobile"
    TV_MEDIA = "tv_media"
    IOT = "iot"
    INFRASTRUCTURE = "infrastructure"
    UNKNOWN = "unknown"


class _BindScope(StrEnum):
    LOOPBACK = "loopback"
    LAN_OR_WILDCARD = "lan_or_wildcard"


class _WifiScanMode(StrEnum):
    ACTIVE = "active"
    CACHED = "cached"
    NONE = "none"


# --- [CONSTANTS] ------------------------------------------------------------------------

_WIFI_SWIFT = Path(__file__).resolve().parent / "wifi.swift"
_SWIFT_BIN = "/usr/bin/swift"
_SOCKETFILTERFW = "/usr/libexec/ApplicationFirewall/socketfilterfw"
_WAN_V4 = "1.1.1.1"
_WAN_V6 = "2606:4700:4700::1111"
_MDNS_SERVER = "224.0.0.251:5353"
_AWDL_PERIOD_MS = 512 * 1.024
_APPLE_RPM_LOW = 200.0
_APPLE_RPM_MEDIUM = 800.0
_APPLE_ROAM_RSSI = -75

_SYSCTL_KEYS: tuple[str, ...] = (
    "net.inet.tcp.ecn",
    "net.inet.tcp.ecn_setup_percentage",
    "net.inet.tcp.l4s",
    "net.inet.tcp.accurate_ecn",
    "net.classq.fq_codel.enable_l4s",
    "net.classq.fq_codel.enable_ecn",
    "net.inet.tcp.delayed_ack",
    "net.inet.tcp.doautorcvbuf",
    "net.inet.tcp.autorcvbufmax",
    "net.inet.tcp.autosndbufmax",
    "kern.ipc.maxsockbuf",
    "net.inet.tcp.path_mtu_discovery",
    "net.inet.tcp.fastopen",
    "net.inet.tcp.tso",
    "net.inet.tcp.sack",
)

_BONJOUR_INSPECT: frozenset[str] = frozenset({
    "_airplay._tcp",
    "_androidtvremote2._tcp",
    "_googlecast._tcp",
    "_hap._tcp",
    "_ipp._tcp",
    "_nv_shield_remote._tcp",
    "_printer._tcp",
    "_raop._tcp",
    "_smb._tcp",
    "_spotify-connect._tcp",
    "_ssh._tcp",
})

_OVERLAP_RANK: frozendict[str, int] = frozendict({"none": 0, "low": 1, "moderate": 2, "high": 3, "severe": 4})

_ROUTE_KV_RE = re.compile(r"^\s*(gateway|interface):\s*(\S+)", re.MULTILINE)
_ROUTE_MTU_RE = re.compile(r"^\s*\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+\d+\s+(\d+)\s+\d+\s*$", re.MULTILINE)
_IFCONFIG_MTU_RE = re.compile(r"\bmtu\s+(\d+)")
_IFCONFIG_INET_RE = re.compile(r"^\s*inet\s+(\d+\.\d+\.\d+\.\d+)\s+netmask\s+(0x[0-9a-fA-F]+)", re.MULTILINE)
_IFCONFIG_INET6_RE = re.compile(r"^\s*inet6\s+([0-9a-fA-F:]+)(?:%\S+)?\s+prefixlen", re.MULTILINE)
_ARP_LINE_RE = re.compile(r"^\?\s+\((\d+\.\d+\.\d+\.\d+)\)\s+at\s+(\S+)\s+on\s+(\S+)")
_NDP_LINE_RE = re.compile(r"^([0-9a-fA-F:]+)(?:%(\S+))?\s+(\S+)\s+(\S+)\s+")
_SERVICE_ORDER_RE = re.compile(r"^\((\d+|\*)\)\s+(.+?)\n\(Hardware Port:\s*(.+?),\s*Device:\s*([^)]*)\)", re.MULTILINE)
_WDUTIL_KV_RE = re.compile(r"^\s{4}([A-Za-z0-9 .]+?)\s+:\s*(.*)$")
_NUMBER_RE = re.compile(r"-?\d+(?:\.\d+)?")
_DNS_SD_SERVICE_RE = re.compile(r"\bAdd\s+\d+\s+\d+\s+\S+\s+(_(?:tcp|udp))\.local\.\s+(\S+)")
_DNS_SD_SRV_RE = re.compile(r"^(\S+)\s+SRV\s+\d+\s+\d+\s+\d+\s+(\S+)\.local\.")
_DNS_SD_TXT_RE = re.compile(r"^(\S+)\s+TXT\s+(.*)$")
_TXT_KV_RE = re.compile(r'"(model|manufacturer|integrator)=([^"]+)"')
_LOOPBACK_HOSTS: frozenset[str] = frozenset({"127.0.0.1", "::1", "[::1]", "localhost"})

# --- [MODELS] ---------------------------------------------------------------------------

# --- [COMMAND]


class _CmdResult(msgspec.Struct, frozen=True):
    ok: bool
    stdout: str
    error: str | None = None


class _ErrorResult(msgspec.Struct, frozen=True):
    error: str
    code: int = 1


class _Finding(msgspec.Struct, frozen=True):
    layer: str
    severity: _Severity
    code: str
    summary: str
    evidence: str
    action: str


# --- [STACK]


class _RouteInfo(msgspec.Struct, frozen=True):
    interface: str | None = None
    gateway: str | None = None
    mtu: int | None = None


class _DhcpLease(msgspec.Struct, frozen=True):
    ip: str | None = None
    subnet_mask: str | None = None
    router: str | None = None
    dns_servers: tuple[str, ...] = ()
    domain_name: str | None = None
    lease_seconds: int | None = None
    mac: str | None = None
    dhcp_server: str | None = None


class _InterfaceStats(msgspec.Struct, frozen=True):
    interface: str
    mtu: int | None = None
    ipv4: str | None = None
    ipv4_cidr: str | None = None
    ipv6: tuple[str, ...] = ()
    mac: str | None = None
    ipkts: int | None = None
    ierrs: int | None = None
    ibytes: int | None = None
    opkts: int | None = None
    oerrs: int | None = None
    obytes: int | None = None


class _ServiceEntry(msgspec.Struct, frozen=True):
    order: int | None
    name: str
    hardware_port: str
    device: str | None = None
    disabled: bool = False


class _DnsResolver(msgspec.Struct, frozen=True):
    domain: str | None = None
    nameservers: tuple[str, ...] = ()
    search_domains: tuple[str, ...] = ()
    interface: str | None = None
    order: int | None = None
    supplemental: bool = False


class _ProxyInfo(msgspec.Struct, frozen=True):
    http_enabled: bool = False
    https_enabled: bool = False
    socks_enabled: bool = False
    pac_url: str | None = None


class _StackPosture(msgspec.Struct, frozen=True):
    route_v4: _RouteInfo
    route_v6: _RouteInfo
    interface: _InterfaceStats
    dhcp: _DhcpLease
    service_order: tuple[_ServiceEntry, ...]
    dns_resolvers: tuple[_DnsResolver, ...]
    proxy: _ProxyInfo
    sysctls: frozendict[str, int]


# --- [WIFI]


class _WifiChannelView(msgspec.Struct, frozen=True, rename="camel"):
    band: str
    number: int
    width_mhz: int = msgspec.field(name="widthMHz")
    dfs: bool = False


class _WifiCurrentView(msgspec.Struct, frozen=True, rename="camel"):
    rssi: int | None = None
    noise: int | None = None
    snr: int | None = None
    tx_rate_mbps: float | None = None
    max_link_speed_mbps: int | None = None
    security: str = "unknown"
    mcs_index: int | None = None
    nss: int | None = None
    ap_max_nss: int | None = None
    supports_6ghz: bool = msgspec.field(default=False, name="supports6GHz")
    channel: _WifiChannelView | None = None


class _WifiCoexView(msgspec.Struct, frozen=True, rename="camel"):
    airdrop_mode: str | None = msgspec.field(default=None, name="airDropMode")
    awdl_real_time_mode: bool | None = None
    cca_desense_usb_presence: bool | None = None


class _WifiCandidateView(msgspec.Struct, frozen=True, rename="camel"):
    channel: _WifiChannelView
    overlapping_count: int
    severity: str = "none"


class _WifiRecsView(msgspec.Struct, frozen=True, rename="camel"):
    ghz5_non_dfs_width80: _WifiCandidateView | None = None
    ghz5_dfs_width80: _WifiCandidateView | None = None
    ghz5_non_dfs_width160: _WifiCandidateView | None = None
    ghz5_dfs_width160: _WifiCandidateView | None = None
    ghz6_width160: _WifiCandidateView | None = None


class _WifiSpectrumView(msgspec.Struct, frozen=True, rename="camel"):
    scan_count: int = 0
    overlapping_count: int = 0
    co_primary_count: int = 0
    strongest_overlap_rssi: int | None = None
    aggregate_overlap_rssi: int | None = None
    overlap_severity: str = "none"
    recommendations: _WifiRecsView | None = None


class _WifiCompactSpectrum(msgspec.Struct, frozen=True, rename="camel"):
    scan_count: int = 0
    overlapping_count: int = 0
    co_primary_count: int = 0
    strongest_overlap_rssi: int | None = None
    aggregate_overlap_rssi: int | None = None
    overlap_severity: str = "none"
    recommendations: msgspec.Raw = msgspec.Raw(b"null")


class _WifiSwiftView(msgspec.Struct, frozen=True, rename="camel"):
    current: _WifiCurrentView
    coexistence: _WifiCoexView
    spectrum: _WifiSpectrumView | None = None


class _WifiSwiftCompact(msgspec.Struct, frozen=True, rename="camel"):
    scan_mode: str
    current: msgspec.Raw
    coexistence: msgspec.Raw
    spectrum: _WifiCompactSpectrum | None = None


class _WdutilWifi(msgspec.Struct, frozen=True):
    interface: str | None = None
    op_mode: str | None = None
    rssi_dbm: int | None = None
    noise_dbm: int | None = None
    cca_pct: int | None = None
    tx_rate_mbps: float | None = None
    phy_mode: str | None = None
    mcs_index: int | None = None
    nss: int | None = None
    guard_interval_ns: int | None = None
    channel_spec: str | None = None
    security: str | None = None
    btc_mode: str | None = None
    supports_6e: bool | None = None
    awdl_enabled: bool | None = None
    awdl_airdrop_mode: str | None = None
    awdl_schedule_state: str | None = None
    awdl_channel_sequence: str | None = None
    awdl_real_time: bool | None = None
    faults_last_hour: str | None = None
    recoveries_last_hour: str | None = None
    error: str | None = None


class _WifiMerged(msgspec.Struct, frozen=True):
    corewlan: msgspec.Raw
    wdutil: _WdutilWifi
    findings: tuple[_Finding, ...] = ()
    corewlan_error: str | None = None


# --- [LATENCY]


class _FpingResp(msgspec.Struct, frozen=True):
    host: str
    seq: int
    rtt: float


class _FpingTimeout(msgspec.Struct, frozen=True):
    host: str
    seq: int


class _FpingSummary(msgspec.Struct, frozen=True):
    host: str
    xmt: int
    rcv: int
    loss: float


class _FpingLine(msgspec.Struct, frozen=True):
    resp: _FpingResp | None = None
    timeout: _FpingTimeout | None = None
    summary: _FpingSummary | None = None


class _SamplePoint(msgspec.Struct, frozen=True):
    seq: int
    at_s: float
    rtt_ms: float | None


class _SpikeBurst(msgspec.Struct, frozen=True):
    start_seq: int
    end_seq: int
    count: int
    peak_ms: float | None
    timeouts: int
    duration_ms: float


class _Periodicity(msgspec.Struct, frozen=True):
    detected: bool
    median_interval_ms: float | None = None
    cv: float | None = None
    intervals_count: int = 0
    awdl_cadence_match: bool = False


class _TargetLatency(msgspec.Struct, frozen=True):
    host: str
    sent: int
    received: int
    loss_pct: float
    min_ms: float | None = None
    p50_ms: float | None = None
    avg_ms: float | None = None
    p95_ms: float | None = None
    p99_ms: float | None = None
    max_ms: float | None = None
    jitter_ms: float | None = None
    spike_threshold_ms: float | None = None
    spike_count: int = 0
    bursts: tuple[_SpikeBurst, ...] = ()
    periodicity: _Periodicity = _Periodicity(detected=False)


class _WifiSample(msgspec.Struct, frozen=True):
    timestamp: str
    elapsed_s: float
    rssi_dbm: int | None
    noise_dbm: int | None
    snr_db: int | None
    cca_pct: int | None
    mcs_index: int | None
    nss: int | None
    tx_rate_mbps: float | None
    awdl_enabled: bool | None
    airdrop_mode: str | None


class _MonitorEvent(msgspec.Struct, frozen=True):
    kind: str
    timestamp: str
    elapsed_s: float
    host: str | None = None
    seq: int | None = None
    rtt_ms: float | None = None
    timeout: bool = False
    wifi: _WifiSample | None = None


class _MonitorReport(msgspec.Struct, frozen=True):
    started_at: str
    duration_s: float
    interval_ms: int
    targets: tuple[_TargetLatency, ...]
    wifi_samples: tuple[_WifiSample, ...] = ()
    findings: tuple[_Finding, ...] = ()


# --- [SPEED]


class _NqOther(msgspec.Struct, frozen=True):
    ecn_values: Mapping[str, int] = frozendict()
    l4s_enablement: Mapping[str, int] = frozendict()
    protocols_seen: Mapping[str, int] = frozendict()


class _NqRaw(msgspec.Struct, frozen=True):
    dl_throughput: float | None = None
    ul_throughput: float | None = None
    base_rtt: float | None = None
    dl_responsiveness: float | None = None
    ul_responsiveness: float | None = None
    lud_self_dl_h2_req_resp: tuple[float, ...] = ()
    lud_self_ul_h2_req_resp: tuple[float, ...] = ()
    test_endpoint: str | None = None
    other: _NqOther | None = None


class _CfMeta(msgspec.Struct, frozen=True):
    ip: str | None = None
    colo: str | None = None


class _CfLatency(msgspec.Struct, frozen=True):
    avg_latency_ms: float | None = None


class _CfSpeedItem(msgspec.Struct, frozen=True):
    test_type: str
    payload_size: int = 0
    median: float | None = None


class _CfRaw(msgspec.Struct, frozen=True):
    metadata: _CfMeta | None = None
    latency_measurement: _CfLatency | None = None
    speed_measurements: tuple[_CfSpeedItem, ...] = ()


class _SpeedSummary(msgspec.Struct, frozen=True):
    dl_mbps: float | None = None
    ul_mbps: float | None = None
    base_rtt_ms: float | None = None
    dl_rpm: float | None = None
    ul_rpm: float | None = None
    peak_dl_ms: float | None = None
    peak_ul_ms: float | None = None
    protocol: str | None = None
    ecn: str | None = None
    l4s: str | None = None
    endpoint: str | None = None
    error: str | None = None


class _FamilySpeed(msgspec.Struct, frozen=True):
    family: str
    ip: str | None = None
    colo: str | None = None
    avg_latency_ms: float | None = None
    dl_mbps: float | None = None
    ul_mbps: float | None = None
    error: str | None = None


class _SpeedBlock(msgspec.Struct, frozen=True):
    network_quality: _SpeedSummary | None = None
    cloudflare_v4: _FamilySpeed | None = None
    cloudflare_v6: _FamilySpeed | None = None


# --- [TAILSCALE]


class _TsNodeRaw(msgspec.Struct, frozen=True):
    host_name: str = msgspec.field(default="", name="HostName")
    tailscale_ips: tuple[str, ...] = msgspec.field(default=(), name="TailscaleIPs")
    cur_addr: str = msgspec.field(default="", name="CurAddr")
    online: bool = msgspec.field(default=False, name="Online")
    active: bool = msgspec.field(default=False, name="Active")
    exit_node_option: bool = msgspec.field(default=False, name="ExitNodeOption")
    key_expiry: str | None = msgspec.field(default=None, name="KeyExpiry")
    expired: bool | None = msgspec.field(default=None, name="Expired")


class _TsExitStatusRaw(msgspec.Struct, frozen=True):
    id: str = msgspec.field(default="", name="ID")
    tailscale_ips: tuple[str, ...] = msgspec.field(default=(), name="TailscaleIPs")


class _TsTailnetRaw(msgspec.Struct, frozen=True):
    magic_dns_enabled: bool = msgspec.field(default=False, name="MagicDNSEnabled")
    magic_dns_suffix: str | None = msgspec.field(default=None, name="MagicDNSSuffix")


class _TsStatusRaw(msgspec.Struct, frozen=True):
    backend_state: str = msgspec.field(default="Unknown", name="BackendState")
    self_node: _TsNodeRaw | None = msgspec.field(default=None, name="Self")
    exit_node_status: _TsExitStatusRaw | None = msgspec.field(default=None, name="ExitNodeStatus")
    current_tailnet: _TsTailnetRaw | None = msgspec.field(default=None, name="CurrentTailnet")
    health: tuple[str, ...] | None = msgspec.field(default=None, name="Health")
    peer: Mapping[str, _TsNodeRaw] | None = msgspec.field(default=None, name="Peer")


class _TsNetcheckRaw(msgspec.Struct, frozen=True):
    udp: bool | None = msgspec.field(default=None, name="UDP")
    ipv4: bool | None = msgspec.field(default=None, name="IPv4")
    ipv6: bool | None = msgspec.field(default=None, name="IPv6")
    mapping_varies: bool | None = msgspec.field(default=None, name="MappingVariesByDestIP")
    upnp: bool | None = msgspec.field(default=None, name="UPnP")
    captive_portal: bool | None = msgspec.field(default=None, name="CaptivePortal")
    preferred_derp: int | None = msgspec.field(default=None, name="PreferredDERP")


class _TsPrefsRaw(msgspec.Struct, frozen=True):
    run_ssh: bool = msgspec.field(default=False, name="RunSSH")
    shields_up: bool = msgspec.field(default=False, name="ShieldsUp")
    no_stateful_filtering: bool | None = msgspec.field(default=None, name="NoStatefulFiltering")


class _TsLockRaw(msgspec.Struct, frozen=True):
    enabled: bool | None = msgspec.field(default=None, name="Enabled")


class _TsServeRaw(msgspec.Struct, frozen=True):
    tcp: Mapping[str, object] | None = msgspec.field(default=None, name="TCP")
    web: Mapping[str, object] | None = msgspec.field(default=None, name="Web")
    allow_funnel: Mapping[str, bool] | None = msgspec.field(default=None, name="AllowFunnel")


class _TailscaleSummary(msgspec.Struct, frozen=True):
    state: str
    self_hostname: str | None = None
    self_ips: tuple[str, ...] = ()
    magic_dns_enabled: bool = False
    magic_dns_suffix: str | None = None
    exit_node_active: str | None = None
    exit_node_option: bool = False
    run_ssh: bool = False
    shields_up: bool = False
    stateful_filtering: bool | None = None
    tailnet_lock_enabled: bool | None = None
    serve_active: bool = False
    funnel_active: bool = False
    serve_endpoints: tuple[str, ...] = ()
    funnel_endpoints: tuple[str, ...] = ()
    key_expiry: str | None = None
    expiring_peers: tuple[str, ...] = ()
    online_peers: int = 0
    active_peers: int = 0
    direct_peers: int = 0
    derp_peers: int = 0
    preferred_derp: int | None = None
    udp_ok: bool | None = None
    ipv4_ok: bool | None = None
    ipv6_ok: bool | None = None
    mapping_varies: bool | None = None
    upnp: bool | None = None
    captive_portal: bool | None = None
    health_warnings: tuple[str, ...] = ()
    error: str | None = None


# --- [PROCESSES_AND_DNS]


class _ProcessTraffic(msgspec.Struct, frozen=True):
    process: str
    pid: int
    rx_bytes_per_s: float
    tx_bytes_per_s: float
    total_bytes_per_s: float


class _QAnswerRaw(msgspec.Struct, frozen=True):
    a: str | None = None
    aaaa: str | None = None
    ptr: str | None = None
    cname: str | None = None


class _QReplyRaw(msgspec.Struct, frozen=True):
    rcode: int = 0
    answer: tuple[_QAnswerRaw, ...] | None = None


class _QResponseRaw(msgspec.Struct, frozen=True):
    replies: tuple[_QReplyRaw, ...] | None = None
    server: str | None = None
    time: int | None = None


class _DnsProbe(msgspec.Struct, frozen=True):
    label: str
    server: str
    query: str
    cached_expectation: str
    time_ms: float | None = None
    rcode: int | None = None
    answers: tuple[str, ...] = ()
    error: str | None = None


# --- [POSTURE_AND_LAN]


class _FirewallState(msgspec.Struct, frozen=True):
    app_firewall_enabled: bool | None = None
    stealth_mode: bool | None = None
    block_all: bool | None = None
    allow_signed_builtin: bool | None = None
    allow_signed_downloaded: bool | None = None
    pf_enabled: bool | None = None
    error: str | None = None


class _ListeningSocket(msgspec.Struct, frozen=True):
    protocol: str
    process: str
    pid: int
    user: str
    address: str
    port: int | None
    scope: _BindScope


class _ListenerSummary(msgspec.Struct, frozen=True):
    privileged: bool
    loopback_count: int
    lan_or_wildcard_count: int
    lan_or_wildcard: tuple[_ListeningSocket, ...]
    loopback: tuple[_ListeningSocket, ...]


class _AuditReport(msgspec.Struct, frozen=True):
    timestamp: str
    stack: _StackPosture
    wifi: _WifiMerged
    latency_parity: tuple[_TargetLatency, ...]
    dns_probes: tuple[_DnsProbe, ...]
    tailscale: _TailscaleSummary
    firewall: _FirewallState
    listeners: _ListenerSummary
    findings: tuple[_Finding, ...]


class _LanHost(msgspec.Struct, frozen=True):
    ip: str
    mac: str | None = None
    private_mac: bool = False
    vendor: str | None = None
    ptr_name: str | None = None
    mdns_name: str | None = None
    model: str | None = None
    services: tuple[str, ...] = ()
    ipv6_addresses: tuple[str, ...] = ()
    rtt_ms: float | None = None
    is_gateway: bool = False
    is_self: bool = False
    role: _HostRole = _HostRole.UNKNOWN
    device_class: _DeviceClass = _DeviceClass.UNKNOWN


class _LanChange(msgspec.Struct, frozen=True):
    key: str
    before: str | None
    after: str | None


class _LanDiff(msgspec.Struct, frozen=True):
    baseline_path: str
    added: tuple[_LanHost, ...]
    removed: tuple[_LanHost, ...]
    ip_changed: tuple[_LanChange, ...]
    mac_changed: tuple[_LanChange, ...]
    renamed: tuple[_LanChange, ...]
    unchanged_count: int


class _LanReport(msgspec.Struct, frozen=True):
    timestamp: str
    mode: str
    interface: str
    cidr: str | None
    gateway: str | None
    self_ip: str | None
    dhcp: _DhcpLease
    total_hosts: int
    named_hosts: int
    private_mac_hosts: int
    ipv6_hosts: int
    unknown_hosts: int
    incomplete_arp_count: int
    bonjour_services: tuple[str, ...]
    class_counts: frozendict[str, int]
    hosts: tuple[_LanHost, ...]
    diff: _LanDiff | None = None
    findings: tuple[_Finding, ...] = ()


# --- [DIAGNOSE]


class _MetricDelta(msgspec.Struct, frozen=True):
    metric: str
    before: float | None
    after: float | None
    delta: float | None
    unit: str


class _DiagnoseComparison(msgspec.Struct, frozen=True):
    baseline_path: str
    baseline_timestamp: str
    deltas: tuple[_MetricDelta, ...]
    resolved_findings: tuple[str, ...]
    new_findings: tuple[str, ...]


class _DiagnoseReport(msgspec.Struct, frozen=True):
    timestamp: str
    stack: _StackPosture
    wifi: _WifiMerged
    tailscale: _TailscaleSummary
    latency: tuple[_TargetLatency, ...]
    top_processes: tuple[_ProcessTraffic, ...]
    speed: _SpeedBlock | None = None
    findings: tuple[_Finding, ...] = ()
    comparison: _DiagnoseComparison | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PROCESS]


def _now_iso() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


async def _iter_lines(stream: ByteReceiveStream | None, /) -> AsyncIterator[bytes]:
    if stream is None:
        return
    buffered = BufferedByteReceiveStream(stream)
    while True:
        try:
            yield await buffered.receive_until(b"\n", 65536)
        except anyio.EndOfStream, anyio.IncompleteRead:
            break


async def _run_cmd(args: Sequence[str], /) -> _CmdResult:
    try:
        done = await anyio.run_process(args, check=False, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        return _CmdResult(ok=False, stdout="", error=f"{exc}")
    stdout = done.stdout.decode("utf-8", errors="replace")
    stderr = done.stderr.decode("utf-8", errors="replace")
    return _CmdResult(ok=done.returncode == 0, stdout=stdout, error=None if done.returncode == 0 else (stderr.strip() or f"exit {done.returncode}"))


async def _run_many(commands: Sequence[Sequence[str]], /) -> tuple[_CmdResult, ...]:
    return tuple(await anyio.amap(_run_cmd, commands))


def _round_opt(value: float | None, digits: int = 2, /) -> float | None:
    return None if value is None else round(value, digits)


def _normalize_mac(raw: str, /) -> str | None:
    parts = raw.strip().lower().split(":")
    if len(parts) != 6 or any(not (1 <= len(part) <= 2) or any(ch not in "0123456789abcdef" for ch in part) for part in parts):
        return None
    return ":".join(part.zfill(2) for part in parts)


def _is_multicast_mac(mac: str, /) -> bool:
    return mac == "ff:ff:ff:ff:ff:ff" or bool(int(mac[:2], 16) & 0x01)


def _ipv4_sort_key(ip: str, /) -> tuple[int, str]:
    try:
        return (int(ipaddress.IPv4Address(ip)), ip)
    except ValueError:
        return (0, ip)


def _parse_float(text: str | None, /) -> float | None:
    if text is None or not text:
        return None
    match = _NUMBER_RE.search(text)
    return None if match is None else float(match.group(0))


def _parse_int(text: str | None, /) -> int | None:
    value = _parse_float(text)
    return None if value is None else int(value)


def _decode_optional[T](raw: str | bytes, kind: type[T], /) -> T | None:
    data = raw.encode("utf-8") if isinstance(raw, str) else raw
    if not data.strip():
        return None
    try:
        return msgspec.json.decode(data, type=kind)
    except msgspec.DecodeError:
        return None


# --- [STACK_PARSERS]


def _parse_route(text: str, /) -> _RouteInfo:
    fields = dict(_ROUTE_KV_RE.findall(text))
    mtu_match = _ROUTE_MTU_RE.search(text)
    return _RouteInfo(interface=fields.get("interface"), gateway=fields.get("gateway"), mtu=int(mtu_match.group(1)) if mtu_match else None)


def _parse_dhcp(text: str, /) -> _DhcpLease:
    kv: dict[str, str] = {}
    for line in text.splitlines():
        if " = " in line:
            key, _, val = line.partition(" = ")
            kv[key.strip()] = val.strip()
        elif "): " in line:
            head, _, val = line.partition("): ")
            kv[head.partition(" (")[0].strip()] = val.strip()
    dns_raw = kv.get("domain_name_server", "").strip("{}")
    router_raw = kv.get("router", "").strip("{}")
    lease_raw = kv.get("lease_time", "")
    lease_seconds = int(lease_raw, 0) if lease_raw.startswith("0x") else _parse_int(lease_raw)
    return _DhcpLease(
        ip=kv.get("yiaddr") or None,
        subnet_mask=kv.get("subnet_mask") or None,
        router=router_raw.split(",")[0].strip() or None,
        dns_servers=tuple(part.strip() for part in dns_raw.split(",") if part.strip()),
        domain_name=kv.get("domain_name") or None,
        lease_seconds=lease_seconds,
        mac=_normalize_mac(kv["chaddr"]) if "chaddr" in kv else None,
        dhcp_server=kv.get("server_identifier") or None,
    )


def _parse_interface_stats(interface: str, ifconfig_text: str, netstat_text: str, dhcp: _DhcpLease, /) -> _InterfaceStats:
    mtu_match = _IFCONFIG_MTU_RE.search(ifconfig_text)
    inet_match = _IFCONFIG_INET_RE.search(ifconfig_text)
    ipv4 = inet_match.group(1) if inet_match else dhcp.ip
    cidr: str | None = None
    if inet_match is not None:
        mask = ipaddress.IPv4Address(int(inet_match.group(2), 16))
        cidr = str(ipaddress.IPv4Network(f"{inet_match.group(1)}/{mask}", strict=False))
    elif dhcp.ip is not None and dhcp.subnet_mask is not None:
        cidr = str(ipaddress.IPv4Network(f"{dhcp.ip}/{dhcp.subnet_mask}", strict=False))
    ipv6 = tuple(dict.fromkeys(addr for addr in _IFCONFIG_INET6_RE.findall(ifconfig_text) if not addr.lower().startswith("fe80:")))
    ipkts = ierrs = ibytes = opkts = oerrs = obytes = None
    for line in netstat_text.splitlines():
        cols = line.split()
        if len(cols) >= 10 and cols[0] == interface and cols[2].startswith("<Link#"):
            ipkts, ierrs, ibytes = int(cols[4]), int(cols[5]), int(cols[6])
            opkts, oerrs, obytes = int(cols[7]), int(cols[8]), int(cols[9])
            break
    return _InterfaceStats(
        interface=interface,
        mtu=int(mtu_match.group(1)) if mtu_match else None,
        ipv4=ipv4,
        ipv4_cidr=cidr,
        ipv6=ipv6,
        mac=dhcp.mac,
        ipkts=ipkts,
        ierrs=ierrs,
        ibytes=ibytes,
        opkts=opkts,
        oerrs=oerrs,
        obytes=obytes,
    )


def _parse_scutil_dns(text: str, /) -> tuple[_DnsResolver, ...]:
    blocks = text.partition("DNS configuration (for scoped queries)")[0].split("resolver #")[1:]
    resolvers: list[_DnsResolver] = []
    for block in blocks:
        domain: str | None = None
        nameservers: list[str] = []
        searches: list[str] = []
        interface: str | None = None
        order: int | None = None
        supplemental = False
        for line in block.splitlines():
            key, sep, val = line.partition(":")
            if not sep:
                continue
            k, v = key.strip(), val.strip()
            if k == "domain":
                domain = v
            elif k.startswith("nameserver["):
                nameservers.append(v)
            elif k.startswith("search domain["):
                searches.append(v)
            elif k == "if_index" and "(" in v:
                interface = v.partition("(")[2].rstrip(")")
            elif k == "order":
                order = _parse_int(v)
            elif k == "flags" and "Supplemental" in v:
                supplemental = True
        if nameservers:
            resolvers.append(_DnsResolver(domain, tuple(nameservers), tuple(searches), interface, order, supplemental))
    return tuple(resolvers)


def _parse_scutil_proxy(text: str, /) -> _ProxyInfo:
    kv = {k.strip(): v.strip() for line in text.splitlines() if " : " in line for k, _, v in (line.partition(" : "),)}
    return _ProxyInfo(
        http_enabled=kv.get("HTTPEnable") == "1",
        https_enabled=kv.get("HTTPSEnable") == "1",
        socks_enabled=kv.get("SOCKSEnable") == "1",
        pac_url=kv.get("ProxyAutoConfigURLString") if kv.get("ProxyAutoConfigEnable") == "1" else None,
    )


async def _collect_stack(interface_override: str | None = None, /) -> _StackPosture | _ErrorResult:
    r4_res, r6_res, dns_res, proxy_res, order_res, sysctl_res = await _run_many((
        ("route", "-n", "get", "default"),
        ("route", "-n", "get", "-inet6", "default"),
        ("scutil", "--dns"),
        ("scutil", "--proxy"),
        ("networksetup", "-listnetworkserviceorder"),
        ("sysctl", *_SYSCTL_KEYS),
    ))
    route_v4, route_v6 = _parse_route(r4_res.stdout), _parse_route(r6_res.stdout)
    iface = interface_override or route_v4.interface or route_v6.interface
    if iface is None:
        return _ErrorResult(error="no active default IPv4 or IPv6 route found; pass --interface <name>")
    if_res, ns_res, dhcp_res = await _run_many((("ifconfig", iface), ("netstat", "-bn", "-I", iface), ("ipconfig", "getpacket", iface)))
    if not if_res.ok:
        return _ErrorResult(error=f"interface {iface} unavailable: {if_res.error}")
    dhcp = _parse_dhcp(dhcp_res.stdout) if dhcp_res.ok else _DhcpLease()
    service_order = tuple(_ServiceEntry(None if o == "*" else int(o), n.strip(), p.strip(), d.strip() or None, o == "*") for o, n, p, d in _SERVICE_ORDER_RE.findall(order_res.stdout))
    sysctls = frozendict({k.strip(): num for line in sysctl_res.stdout.splitlines() if ":" in line for k, _, v in (line.partition(":"),) if (num := _parse_int(v)) is not None})
    return _StackPosture(
        route_v4=route_v4,
        route_v6=route_v6,
        interface=_parse_interface_stats(iface, if_res.stdout, ns_res.stdout, dhcp),
        dhcp=dhcp,
        service_order=service_order,
        dns_resolvers=_parse_scutil_dns(dns_res.stdout),
        proxy=_parse_scutil_proxy(proxy_res.stdout),
        sysctls=sysctls,
    )


# --- [WIFI]


def _parse_wdutil(res: _CmdResult, /) -> _WdutilWifi:
    if not res.ok:
        return _WdutilWifi(error=res.error or "wdutil failed")
    sections: dict[str, dict[str, str]] = {}
    section_lines: dict[str, list[str]] = {}
    current = ""
    for line in res.stdout.splitlines():
        stripped = line.strip()
        if not stripped or set(stripped) == {"—"}:
            continue
        if not line.startswith(" "):
            current = stripped
            sections.setdefault(current, {})
            section_lines.setdefault(current, [])
            continue
        if match := _WDUTIL_KV_RE.match(line):
            sections.setdefault(current, {})[match.group(1).strip()] = match.group(2).strip()
        else:
            section_lines.setdefault(current, []).append(stripped)
    wifi, awdl = sections.get("WIFI", {}), sections.get("AWDL", {})
    faults = ", ".join(section_lines.get("WIFI FAULTS LAST HOUR", ())) or None
    recoveries = ", ".join(section_lines.get("WIFI RECOVERIES LAST HOUR", ())) or None
    return _WdutilWifi(
        interface=wifi.get("Interface Name"),
        op_mode=wifi.get("Op Mode"),
        rssi_dbm=_parse_int(wifi.get("RSSI")),
        noise_dbm=_parse_int(wifi.get("Noise")),
        cca_pct=_parse_int(wifi.get("CCA")),
        tx_rate_mbps=_parse_float(wifi.get("Tx Rate")),
        phy_mode=wifi.get("PHY Mode"),
        mcs_index=_parse_int(wifi.get("MCS Index")),
        nss=_parse_int(wifi.get("NSS")),
        guard_interval_ns=_parse_int(wifi.get("Guard Interval")),
        channel_spec=wifi.get("Channel"),
        security=wifi.get("Security"),
        btc_mode=wifi.get("BTC Mode"),
        supports_6e=wifi.get("Supports 6e", "").lower() == "yes" if "Supports 6e" in wifi else None,
        awdl_enabled=awdl.get("AWDL Enabled", "").lower() == "yes" if "AWDL Enabled" in awdl else None,
        awdl_airdrop_mode=awdl.get("AirDrop Disc Mode"),
        awdl_schedule_state=None if awdl.get("Schedule State") in {None, "", "n/a"} else awdl.get("Schedule State"),
        awdl_channel_sequence=None if awdl.get("Channel Sequence") in {None, "", "n/a"} else awdl.get("Channel Sequence"),
        awdl_real_time=awdl.get("Real Time Mode", "").lower() == "yes" if "Real Time Mode" in awdl else None,
        faults_last_hour=None if faults == "None" else faults,
        recoveries_last_hour=None if recoveries == "None" else recoveries,
    )


def _format_channel_action(recs: _WifiRecsView | None, *, supports_6ghz: bool) -> str:
    if recs is None:
        return "Run `network.py wifi --scan active` to rank clean 5 GHz and 6 GHz channels."
    raw_items: tuple[tuple[str, _WifiCandidateView | None], ...] = (
        ("5GHz non-DFS 80MHz", recs.ghz5_non_dfs_width80),
        ("5GHz non-DFS 160MHz", recs.ghz5_non_dfs_width160),
        ("5GHz DFS 80MHz", recs.ghz5_dfs_width80),
        ("5GHz DFS 160MHz", recs.ghz5_dfs_width160),
        ("6GHz 160MHz", recs.ghz6_width160 if supports_6ghz else None),
    )
    ranked = sorted(
        ((label, cand) for label, cand in raw_items if cand is not None),
        key=lambda pair: (_OVERLAP_RANK.get(pair[1].severity, 9), pair[1].overlapping_count, int(pair[1].channel.dfs), -pair[1].channel.width_mhz),
    )
    if not ranked:
        return "Run `network.py wifi --scan active` to rank clean 5 GHz and 6 GHz channels."
    parts = [
        f"{label} ch {cand.channel.number} (overlap={cand.severity}, aps={cand.overlapping_count}{', verify clients via lan --baseline' if cand.channel.dfs else ''})" for label, cand in ranked[:3]
    ]
    return f"Move AP channel to {'; or '.join(parts)}."


def _classify_wifi(view: _WifiSwiftView | None, wd: _WdutilWifi, /) -> tuple[_Finding, ...]:
    findings: list[_Finding] = []
    cur = view.current if view is not None else None
    coex = view.coexistence if view is not None else None
    spec = view.spectrum if view is not None else None
    airdrop = (coex.airdrop_mode if coex is not None else None) or wd.awdl_airdrop_mode
    awdl_active = wd.awdl_enabled is True or (coex is not None and coex.awdl_real_time_mode is True)
    if awdl_active or airdrop == "Everyone":
        findings.append(
            _Finding(
                "wifi",
                _Severity.HIGH,
                "awdl_active",
                "AWDL or AirDrop Everyone is active and can trigger 524 ms off-channel stalls",
                f"awdl_enabled={wd.awdl_enabled}, schedule={wd.awdl_schedule_state}, awdl_real_time={coex.awdl_real_time_mode if coex is not None else None}, airdrop_mode={airdrop}",
                'Set `defaults write com.apple.sharingd DiscoverableMode "Contacts Only" && killall sharingd`, then verify `wdutil info` reports `AWDL Enabled : No`.',
            )
        )
    rssi = cur.rssi if cur is not None and cur.rssi is not None else wd.rssi_dbm
    noise = cur.noise if cur is not None and cur.noise is not None else wd.noise_dbm
    snr = cur.snr if cur is not None and cur.snr is not None else (None if rssi is None or noise is None else rssi - noise)
    mcs = wd.mcs_index if wd.mcs_index is not None else (cur.mcs_index if cur is not None else None)
    nss = wd.nss if wd.nss is not None else (cur.nss if cur is not None else None)
    ap_max_nss = cur.ap_max_nss if cur is not None else None
    tx_rate = wd.tx_rate_mbps if wd.tx_rate_mbps is not None else (cur.tx_rate_mbps if cur is not None else None)
    max_speed = cur.max_link_speed_mbps if cur is not None else None
    channel_action = _format_channel_action(spec.recommendations if spec is not None else None, supports_6ghz=cur.supports_6ghz if cur is not None else False)
    emitted_channel_action = False
    if rssi is not None and (rssi < _APPLE_ROAM_RSSI or (snr is not None and snr < 20)):
        findings.append(
            _Finding(
                "wifi",
                _Severity.HIGH,
                "wifi_weak_signal",
                "Signal below Apple roam threshold (-75 dBm) or SNR under 20 dB indicates physical attenuation",
                f"rssi={rssi} dBm, snr={snr} dB",
                "Move closer to the AP, add a wired backhaul AP, or switch to Ethernet.",
            )
        )
    if spec is not None and spec.overlap_severity in {"high", "severe"}:
        ch_desc = f"{cur.channel.band} ch {cur.channel.number}/{cur.channel.width_mhz}MHz" if cur is not None and cur.channel is not None else (wd.channel_spec or "unknown")
        findings.append(
            _Finding(
                "wifi",
                _Severity.HIGH if spec.overlap_severity == "severe" else _Severity.MEDIUM,
                "wifi_channel_overlap",
                f"Current channel has {spec.overlap_severity} neighbor overlap ({spec.overlapping_count} APs)",
                f"channel={ch_desc}, overlapping_aps={spec.overlapping_count}, co_primary={spec.co_primary_count}, aggregate_rssi={spec.aggregate_overlap_rssi} dBm",
                channel_action,
            )
        )
        emitted_channel_action = True
    if wd.cca_pct is not None and wd.cca_pct >= 50:
        findings.append(
            _Finding(
                "wifi",
                _Severity.HIGH if wd.cca_pct >= 70 else _Severity.MEDIUM,
                "wifi_cca_crowded",
                "Over half of channel airtime is occupied (CCA >= 50%)",
                f"cca={wd.cca_pct}%, channel={wd.channel_spec}",
                "See `wifi_channel_overlap` channel target and re-measure CCA after switching." if emitted_channel_action else channel_action,
            )
        )
        emitted_channel_action = True
    low_phy = tx_rate is not None and max_speed is not None and max_speed > 0 and (tx_rate / max_speed) < 0.25
    low_nss = nss == 1 and ap_max_nss is not None and ap_max_nss >= 2
    if rssi is not None and rssi >= -65 and (low_phy or low_nss):
        findings.append(
            _Finding(
                "wifi",
                _Severity.MEDIUM,
                "wifi_rate_fallback",
                "PHY rate is below 25% of negotiated max link speed or down to 1 spatial stream despite strong RSSI",
                f"rssi={rssi} dBm, tx_rate={tx_rate}/{max_speed} Mbps, mcs={mcs}, nss={nss}/{ap_max_nss}, channel={wd.channel_spec}",
                "Retest PHY rate and throughput after moving off the overlapped channel." if emitted_channel_action else channel_action,
            )
        )
    if coex is not None and coex.cca_desense_usb_presence is True:
        findings.append(
            _Finding(
                "wifi",
                _Severity.MEDIUM,
                "usb3_rf_desense",
                "USB 3 peripheral interference is triggering Wi-Fi CCA desense",
                "ccaDesenseUsbPresence=true",
                "Move unshielded USB 3 hubs or dongles away from Wi-Fi antennas or use shielded cables.",
            )
        )
    sec = (cur.security if cur is not None else wd.security or "").lower()
    if sec in {"none", "open", "wep"}:
        findings.append(_Finding("wifi", _Severity.HIGH, "wifi_weak_security", "Wi-Fi uses open or legacy WEP security", f"security={sec}", "Enable WPA3 Personal or WPA2/WPA3 Transition on the AP."))
    return tuple(findings)


async def _collect_wifi(*, mode: _WifiScanMode = _WifiScanMode.ACTIVE, interface: str | None = None, include_scan_lists: bool = True) -> tuple[_WifiMerged, _WifiSwiftView | None]:
    mode_flag: tuple[str, ...] = ("--no-scan",) if mode is _WifiScanMode.NONE else ("--cached",) if mode is _WifiScanMode.CACHED else ()
    iface_flag: tuple[str, ...] = ("--interface", interface) if interface is not None else ()
    sw_res, wd_res = await _run_many(((_SWIFT_BIN, str(_WIFI_SWIFT), *mode_flag, *iface_flag), ("sudo", "-n", "wdutil", "info")))
    wd = _parse_wdutil(wd_res)
    corewlan = msgspec.Raw(b"null")
    view: _WifiSwiftView | None = None
    corewlan_error: str | None = None
    if sw_res.ok:
        raw_bytes = sw_res.stdout.encode("utf-8")
        try:
            view = msgspec.json.decode(raw_bytes, type=_WifiSwiftView)
            corewlan = msgspec.Raw(raw_bytes) if include_scan_lists else msgspec.Raw(msgspec.json.encode(msgspec.json.decode(raw_bytes, type=_WifiSwiftCompact)))
        except msgspec.DecodeError as exc:
            corewlan_error = f"decode wifi.swift failed: {exc}"
    else:
        corewlan_error = sw_res.error
    return _WifiMerged(corewlan=corewlan, wdutil=wd, findings=_classify_wifi(view, wd), corewlan_error=corewlan_error), view


# --- [LATENCY_AND_PERIODICITY]


def _detect_periodicity(spikes: Sequence[_SamplePoint], interval_ms: int, /) -> _Periodicity:
    if len(spikes) < 3:
        return _Periodicity(detected=False)
    onsets = [spikes[0], *(cur for prev, cur in pairwise(spikes) if cur.seq - prev.seq > 1)]
    if len(onsets) < 3:
        return _Periodicity(detected=False)
    deltas = tuple((b.seq - a.seq) * float(interval_ms) for a, b in pairwise(onsets) if b.seq > a.seq)
    if len(deltas) < 2 or (med := statistics.median(deltas)) <= 0.0:
        return _Periodicity(detected=False)
    cv = statistics.pstdev(deltas) / med
    awdl_match = (_AWDL_PERIOD_MS * 0.8) <= med <= (_AWDL_PERIOD_MS * 1.2) and cv <= 0.35
    return _Periodicity(detected=(cv <= 0.25 and len(deltas) >= 3) or awdl_match, median_interval_ms=round(med, 1), cv=round(cv, 3), intervals_count=len(deltas), awdl_cadence_match=awdl_match)


def _group_bursts(spikes: Sequence[_SamplePoint], interval_ms: int, /) -> tuple[_SpikeBurst, ...]:
    groups = (tuple(item for _, item in grp) for _, grp in groupby(enumerate(spikes), key=lambda pair: pair[1].seq - pair[0]))
    return tuple(
        _SpikeBurst(
            start_seq=run[0].seq,
            end_seq=run[-1].seq,
            count=len(run),
            peak_ms=_round_opt(max((p.rtt_ms for p in run if p.rtt_ms is not None), default=None)),
            timeouts=sum(p.rtt_ms is None for p in run),
            duration_ms=round(len(run) * float(interval_ms), 1),
        )
        for run in groups
    )


def _summarize_samples(host: str, samples: Sequence[_SamplePoint], interval_ms: int, summary: _FpingSummary | None = None, /) -> _TargetLatency:
    ordered = tuple(sorted(samples, key=lambda item: item.seq))
    rtts = tuple(item.rtt_ms for item in ordered if item.rtt_ms is not None)
    sent = summary.xmt if summary is not None else len(ordered)
    received = summary.rcv if summary is not None else len(rtts)
    loss = round(summary.loss if summary is not None else (100.0 * (sent - received) / sent if sent else 0.0), 2)
    if not rtts:
        return _TargetLatency(host=host, sent=sent, received=received, loss_pct=loss, bursts=_group_bursts(ordered, interval_ms))
    if len(rtts) >= 2:
        qs = statistics.quantiles(rtts, n=100, method="inclusive")
        p25, p50, p75, p95, p99 = qs[24], qs[49], qs[74], qs[94], qs[98]
    else:
        p25 = p50 = p75 = p95 = p99 = rtts[0]
    threshold = max(p75 + 3.0 * (p75 - p25), p50 * 3.0)
    diffs = tuple(abs(b - a) for a, b in pairwise(rtts))
    spikes = tuple(item for item in ordered if item.rtt_ms is None or item.rtt_ms >= threshold)
    return _TargetLatency(
        host=host,
        sent=sent,
        received=received,
        loss_pct=loss,
        min_ms=round(min(rtts), 2),
        p50_ms=round(p50, 2),
        avg_ms=round(statistics.fmean(rtts), 2),
        p95_ms=round(p95, 2),
        p99_ms=round(p99, 2),
        max_ms=round(max(rtts), 2),
        jitter_ms=round(statistics.fmean(diffs) if diffs else 0.0, 2),
        spike_threshold_ms=round(threshold, 2),
        spike_count=len(spikes),
        bursts=_group_bursts(spikes, interval_ms),
        periodicity=_detect_periodicity(spikes, interval_ms),
    )


async def _write_ndjson(sink: anyio.AsyncFile[bytes] | None, lock: anyio.Lock | None, payload: bytes, /) -> None:
    if sink is None or lock is None:
        return
    async with lock:
        await sink.write(payload + b"\n")
        await sink.flush()


async def _run_fping(
    targets: Sequence[str], /, *, count: int | None, interval_ms: int, sink: anyio.AsyncFile[bytes] | None = None, sink_lock: anyio.Lock | None = None, stop_event: anyio.Event | None = None
) -> tuple[_TargetLatency, ...]:
    unique_targets = tuple(dict.fromkeys(target for target in targets if target))
    if not unique_targets:
        return ()
    samples: dict[str, list[_SamplePoint]] = {host: [] for host in unique_targets}
    summaries: dict[str, _FpingSummary] = {}
    started = time.monotonic()
    mode_args = ("-l",) if count is None else ("-c", str(count))
    try:
        proc = await anyio.open_process(("fping", "-J", *mode_args, "-p", str(interval_ms), *unique_targets), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        return tuple(_TargetLatency(host=host, sent=0, received=0, loss_pct=100.0) for host in unique_targets)

    async def watch_stop() -> None:
        if stop_event is None:
            return
        await stop_event.wait()
        try:
            proc.send_signal(signal.SIGINT)
        except ProcessLookupError:
            return

    async def drain() -> None:
        async for raw_line in _iter_lines(proc.stdout):
            if (parsed := _decode_optional(raw_line, _FpingLine)) is None:
                continue
            elapsed = round(time.monotonic() - started, 3)
            if parsed.resp is not None:
                samples.setdefault(parsed.resp.host, []).append(_SamplePoint(parsed.resp.seq, elapsed, parsed.resp.rtt))
                await _write_ndjson(sink, sink_lock, msgspec.json.encode(_MonitorEvent("ping", _now_iso(), elapsed, host=parsed.resp.host, seq=parsed.resp.seq, rtt_ms=parsed.resp.rtt)))
            elif parsed.timeout is not None:
                samples.setdefault(parsed.timeout.host, []).append(_SamplePoint(parsed.timeout.seq, elapsed, None))
                await _write_ndjson(sink, sink_lock, msgspec.json.encode(_MonitorEvent("ping", _now_iso(), elapsed, host=parsed.timeout.host, seq=parsed.timeout.seq, timeout=True)))
            elif parsed.summary is not None:
                summaries[parsed.summary.host] = parsed.summary
        await proc.wait()

    async with proc, anyio.create_task_group() as tasks:
        if stop_event is not None:
            watcher = tasks.create_task(watch_stop())
            await drain()
            watcher.cancel()
        else:
            await drain()
    return tuple(_summarize_samples(host, samples.get(host, ()), interval_ms, summaries.get(host)) for host in unique_targets)


# --- [PROCESSES_AND_SPEED]


def _parse_nettop_delta(text: str, interval_s: float, /) -> tuple[_ProcessTraffic, ...]:
    blocks = text.split(",bytes_in,bytes_out,")
    if len(blocks) < 3:
        return ()

    def snapshot(block: str, /) -> dict[tuple[str, int], tuple[int, int]]:
        rows: dict[tuple[str, int], tuple[int, int]] = {}
        for row in csv.reader(io.StringIO(block)):
            if len(row) < 3 or "." not in row[0]:
                continue
            name, _, pid_text = row[0].rpartition(".")
            if pid_text.isdigit() and row[1].isdigit() and row[2].isdigit():
                rows[name, int(pid_text)] = (int(row[1]), int(row[2]))
        return rows

    first, second = snapshot(blocks[1]), snapshot(blocks[2])
    active = (
        _ProcessTraffic(name, pid, round(rx, 1), round(tx, 1), round(rx + tx, 1))
        for (name, pid), (rx2, tx2) in second.items()
        for rx1, tx1 in (first.get((name, pid), (rx2, tx2)),)
        if (rx := max(0, rx2 - rx1) / interval_s) + (tx := max(0, tx2 - tx1) / interval_s) > 0.0
    )
    return tuple(sorted(active, key=lambda item: item.total_bytes_per_s, reverse=True)[:10])


async def _collect_nettop(*, interval_s: int = 1) -> tuple[_ProcessTraffic, ...]:
    res = await _run_cmd(("nettop", "-P", "-L", "2", "-s", str(interval_s), "-n", "-x", "-J", "bytes_in,bytes_out"))
    return _parse_nettop_delta(res.stdout, float(interval_s)) if res.ok else ()


async def _run_network_quality(*, max_seconds: int = 15, interface: str | None = None) -> _SpeedSummary:
    res = await _run_cmd(("networkQuality", "-s", "-c", "-M", str(max_seconds), *(("-I", interface) if interface is not None else ())))
    if not res.ok:
        return _SpeedSummary(error=res.error)
    try:
        raw = msgspec.json.decode(res.stdout.encode("utf-8"), type=_NqRaw)
    except msgspec.DecodeError as exc:
        return _SpeedSummary(error=f"decode networkQuality failed: {exc}")
    other = raw.other
    return _SpeedSummary(
        dl_mbps=_round_opt(raw.dl_throughput / 1_000_000.0 if raw.dl_throughput is not None else None),
        ul_mbps=_round_opt(raw.ul_throughput / 1_000_000.0 if raw.ul_throughput is not None else None),
        base_rtt_ms=_round_opt(raw.base_rtt),
        dl_rpm=_round_opt(raw.dl_responsiveness, 1),
        ul_rpm=_round_opt(raw.ul_responsiveness, 1),
        peak_dl_ms=_round_opt(max(raw.lud_self_dl_h2_req_resp, default=None)),
        peak_ul_ms=_round_opt(max(raw.lud_self_ul_h2_req_resp, default=None)),
        protocol=max(other.protocols_seen, key=other.protocols_seen.__getitem__) if other is not None and other.protocols_seen else None,
        ecn=max(other.ecn_values, key=other.ecn_values.__getitem__) if other is not None and other.ecn_values else None,
        l4s=max(other.l4s_enablement, key=other.l4s_enablement.__getitem__) if other is not None and other.l4s_enablement else None,
        endpoint=raw.test_endpoint,
    )


async def _run_cfspeedtest(family: str, /) -> _FamilySpeed:
    res = await _run_cmd(("cfspeedtest", "-o", "json", "--ipv4" if family == "ipv4" else "--ipv6", "-n", "2", "-m", "10m"))
    if not res.ok:
        return _FamilySpeed(family=family, error=res.error)
    try:
        raw = msgspec.json.decode(res.stdout.encode("utf-8"), type=_CfRaw)
    except msgspec.DecodeError as exc:
        return _FamilySpeed(family=family, error=f"decode cfspeedtest failed: {exc}")
    dl = [item for item in raw.speed_measurements if item.test_type == "Download" and item.median is not None]
    ul = [item for item in raw.speed_measurements if item.test_type == "Upload" and item.median is not None]
    return _FamilySpeed(
        family=family,
        ip=raw.metadata.ip if raw.metadata is not None else None,
        colo=raw.metadata.colo if raw.metadata is not None else None,
        avg_latency_ms=_round_opt(raw.latency_measurement.avg_latency_ms if raw.latency_measurement is not None else None),
        dl_mbps=_round_opt(max(dl, key=lambda item: item.payload_size).median if dl else None),
        ul_mbps=_round_opt(max(ul, key=lambda item: item.payload_size).median if ul else None),
    )


# --- [TAILSCALE]


def _extract_serve_endpoints(raw: _TsServeRaw | None, /) -> tuple[tuple[str, ...], tuple[str, ...]]:
    if raw is None:
        return (), ()
    return tuple(sorted((*(raw.tcp or ()), *(raw.web or ())))), tuple(sorted(key for key, enabled in (raw.allow_funnel or {}).items() if enabled))


async def _collect_tailscale() -> _TailscaleSummary:
    if shutil.which("tailscale") is None:
        return _TailscaleSummary(state="not_installed")
    st_res, nc_res, pr_res, sv_res, fn_res, lk_res = await _run_many((
        ("tailscale", "status", "--json"),
        ("tailscale", "netcheck", "--format", "json"),
        ("tailscale", "debug", "prefs"),
        ("tailscale", "serve", "status", "--json"),
        ("tailscale", "funnel", "status", "--json"),
        ("tailscale", "lock", "status", "--json"),
    ))
    if not st_res.ok:
        return _TailscaleSummary(state="error", error=st_res.error)
    try:
        st = msgspec.json.decode(st_res.stdout.encode("utf-8"), type=_TsStatusRaw)
    except msgspec.DecodeError as exc:
        return _TailscaleSummary(state="error", error=f"decode tailscale status failed: {exc}")
    nc_text = "\n".join(line for line in nc_res.stdout.splitlines() if not line.lstrip().startswith("#"))
    nc = _decode_optional(nc_text, _TsNetcheckRaw) if nc_res.ok else None
    prefs = _decode_optional(pr_res.stdout, _TsPrefsRaw) if pr_res.ok else None
    serve_eps, serve_funnels = _extract_serve_endpoints(_decode_optional(sv_res.stdout, _TsServeRaw) if sv_res.ok else None)
    _, funnel_eps = _extract_serve_endpoints(_decode_optional(fn_res.stdout, _TsServeRaw) if fn_res.ok else None)
    all_funnels = tuple(sorted({*serve_funnels, *funnel_eps}))
    lock_raw = _decode_optional(lk_res.stdout, _TsLockRaw) if lk_res.ok else None
    peers = tuple((st.peer or {}).values())
    online = tuple(peer for peer in peers if peer.online)
    active = tuple(peer for peer in online if peer.active)
    direct = sum(bool(peer.cur_addr) for peer in active)
    expiring = tuple(peer.host_name for peer in peers if peer.expired is True or peer.key_expiry is not None)
    exit_active = (
        st.exit_node_status.tailscale_ips[0] if st.exit_node_status is not None and st.exit_node_status.tailscale_ips else (st.exit_node_status.id if st.exit_node_status is not None else None)
    )
    return _TailscaleSummary(
        state=st.backend_state,
        self_hostname=st.self_node.host_name if st.self_node is not None else None,
        self_ips=st.self_node.tailscale_ips if st.self_node is not None else (),
        magic_dns_enabled=st.current_tailnet.magic_dns_enabled if st.current_tailnet is not None else False,
        magic_dns_suffix=st.current_tailnet.magic_dns_suffix if st.current_tailnet is not None else None,
        exit_node_active=exit_active,
        exit_node_option=st.self_node.exit_node_option if st.self_node is not None else False,
        run_ssh=prefs.run_ssh if prefs is not None else False,
        shields_up=prefs.shields_up if prefs is not None else False,
        stateful_filtering=(not prefs.no_stateful_filtering) if prefs is not None and prefs.no_stateful_filtering is not None else None,
        tailnet_lock_enabled=lock_raw.enabled if lock_raw is not None else None,
        serve_active=bool(serve_eps),
        funnel_active=bool(all_funnels),
        serve_endpoints=serve_eps,
        funnel_endpoints=all_funnels,
        key_expiry=st.self_node.key_expiry if st.self_node is not None else None,
        expiring_peers=expiring,
        online_peers=len(online),
        active_peers=len(active),
        direct_peers=direct,
        derp_peers=len(active) - direct,
        preferred_derp=nc.preferred_derp if nc is not None else None,
        udp_ok=nc.udp if nc is not None else None,
        ipv4_ok=nc.ipv4 if nc is not None else None,
        ipv6_ok=nc.ipv6 if nc is not None else None,
        mapping_varies=nc.mapping_varies if nc is not None else None,
        upnp=nc.upnp if nc is not None else None,
        captive_portal=nc.captive_portal if nc is not None else None,
        health_warnings=st.health or (),
    )


# --- [DNS_AND_POSTURE]


async def _probe_dns(label: str, server: str, query: str, cached_expectation: str, /, *, rrtype: str = "A", reverse: bool = False, query_timeout: str = "2s") -> _DnsProbe:
    args = ("q", "--format=json", f"--timeout={query_timeout}", *(("-x",) if reverse else ()), rrtype, query, *((f"@{server}",) if server != "system" else ()))
    res = await _run_cmd(args)
    if not res.ok:
        return _DnsProbe(label, server, query, cached_expectation, error=res.error)
    try:
        rows = msgspec.json.decode(res.stdout.encode("utf-8"), type=tuple[_QResponseRaw, ...])
    except msgspec.DecodeError as exc:
        return _DnsProbe(label, server, query, cached_expectation, error=f"decode q failed: {exc}")
    if not rows:
        return _DnsProbe(label, server, query, cached_expectation, error="empty q response")
    row = rows[0]
    reply = row.replies[0] if row.replies is not None and row.replies else None
    answer_rows = reply.answer if reply is not None and reply.answer is not None else ()
    answers = tuple(val for ans in answer_rows for val in (ans.a, ans.aaaa, ans.ptr, ans.cname) if val is not None and val)
    return _DnsProbe(label, row.server or server, query, cached_expectation, _round_opt(row.time / 1_000_000.0 if row.time is not None else None), reply.rcode if reply is not None else None, answers)


async def _collect_dns_posture(domain: str, gateway: str | None, /) -> tuple[_DnsProbe, ...]:
    nonce = f"probe-{secrets.token_hex(4)}.{domain}"
    local_server = gateway or "system"
    await _probe_dns("warmup", local_server, domain, "warmup")
    specs = (
        ("local_cached", local_server, domain, "cached"),
        ("local_uncached", local_server, nonce, "uncached"),
        ("system_cached", "system", domain, "cached"),
        ("direct_cf_udp", _WAN_V4, domain, "direct"),
        ("direct_cf_uncached", _WAN_V4, nonce, "uncached"),
        ("direct_cf_doh", "https://1.1.1.1/dns-query", domain, "doh"),
    )
    return tuple(await anyio.amap(lambda s: _probe_dns(s[0], s[1], s[2], s[3]), specs))


async def _collect_firewall() -> _FirewallState:
    fw_res, pf_res = await _run_many(((_SOCKETFILTERFW, "--getglobalstate", "--getstealthmode", "--getblockall", "--getallowsigned"), ("sudo", "-n", "pfctl", "-s", "info")))
    text, pf_text = fw_res.stdout.lower(), pf_res.stdout.lower()
    return _FirewallState(
        app_firewall_enabled=("state = 1" in text or "state = 2" in text or "firewall is enabled" in text) if fw_res.ok else None,
        stealth_mode=("stealth mode is on" in text or "stealth mode enabled" in text) if fw_res.ok else None,
        block_all=("block all state set to enabled" in text or "block all incoming connections" in text) if fw_res.ok else None,
        allow_signed_builtin=("built-in signed software enabled" in text) if fw_res.ok else None,
        allow_signed_downloaded=("downloaded signed software enabled" in text) if fw_res.ok else None,
        pf_enabled=("status: enabled" in pf_text) if pf_res.ok else None,
        error=fw_res.error if not fw_res.ok else None,
    )


def _parse_lsof_sockets(text: str, protocol: str, /) -> tuple[_ListeningSocket, ...]:
    seen: set[tuple[str, str, int, str, int | None]] = set()
    sockets: list[_ListeningSocket] = []
    pid, proc, user = 0, "", ""
    for line in text.splitlines():
        if not line:
            continue
        tag, val = line[0], line[1:]
        if tag == "p":
            pid = int(val) if val.isdigit() else 0
        elif tag == "c":
            proc = val
        elif tag == "u":
            user = val
        elif tag == "n" and "->" not in val and val != "*:*" and ":" in val:
            host, _, port_raw = val.rpartition(":")
            port = int(port_raw) if port_raw.isdigit() else None
            key = (protocol, proc, pid, host, port)
            scope = _BindScope.LOOPBACK if host in _LOOPBACK_HOSTS else _BindScope.LAN_OR_WILDCARD
            if key not in seen:
                seen.add(key)
                sockets.append(_ListeningSocket(protocol, proc, pid, user, host, port, scope))
    return tuple(sorted(sockets, key=lambda item: (item.scope.value, item.protocol, item.port or 0, item.process)))


async def _collect_listeners() -> _ListenerSummary:
    tcp, udp = await _run_many((("sudo", "-n", "lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcunPT"), ("sudo", "-n", "lsof", "-nP", "-iUDP", "-F", "pcunPT")))
    privileged = tcp.ok and udp.ok
    if not privileged:
        tcp, udp = await _run_many((("lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcunPT"), ("lsof", "-nP", "-iUDP", "-F", "pcunPT")))
    all_sockets = (*_parse_lsof_sockets(tcp.stdout, "tcp"), *_parse_lsof_sockets(udp.stdout, "udp"))
    exposed = tuple(sock for sock in all_sockets if sock.scope is _BindScope.LAN_OR_WILDCARD)
    loopback = tuple(sock for sock in all_sockets if sock.scope is _BindScope.LOOPBACK)
    return _ListenerSummary(privileged, len(loopback), len(exposed), exposed, loopback)


# --- [LAN_AND_OUI]


def _parse_manuf(text: str, /) -> tuple[frozendict[int, str], frozendict[int, str], frozendict[int, str]]:
    oui24: dict[int, str] = {}
    oui28: dict[int, str] = {}
    oui36: dict[int, str] = {}
    for line in text.splitlines():
        if not line or line.startswith("#") or len(parts := line.split("\t")) < 2:
            continue
        vendor = (parts[2] if len(parts) >= 3 and parts[2].strip() else parts[1]).strip()
        addr_part, sep, bits_str = parts[0].strip().partition("/")
        octets = addr_part.split(":")
        if len(octets) not in {3, 6} or (norm := _normalize_mac(":".join((*octets, *("00",) * (6 - len(octets)))))) is None:
            continue
        bits = int(bits_str) if sep and bits_str.isdigit() else 24
        key = int(norm.replace(":", ""), 16) >> (48 - bits)
        if bits == 36:
            oui36[key] = vendor
        elif bits == 28:
            oui28[key] = vendor
        elif bits == 24:
            oui24[key] = vendor
    return frozendict(oui36), frozendict(oui28), frozendict(oui24)


def _parse_arp(text: str, interface: str, /) -> tuple[dict[str, str], int]:
    entries: dict[str, str] = {}
    incomplete = 0
    for line in text.splitlines():
        if (match := _ARP_LINE_RE.match(line)) is None or match.group(3) != interface:
            continue
        ip, mac_raw = match.group(1), match.group(2)
        if mac_raw == "(incomplete)":
            incomplete += 1
            continue
        if (mac := _normalize_mac(mac_raw)) is None or _is_multicast_mac(mac) or ip.endswith(".255") or ipaddress.IPv4Address(ip).is_multicast:
            continue
        entries[ip] = mac
    return entries, incomplete


def _parse_ndp(text: str, interface: str, /) -> dict[str, tuple[str, ...]]:
    by_mac: dict[str, list[str]] = {}
    for line in text.splitlines()[1:]:
        if (match := _NDP_LINE_RE.match(line)) is None or match.group(4) != interface:
            continue
        addr, mac_raw = match.group(1), match.group(3)
        if (mac := _normalize_mac(mac_raw)) is None or _is_multicast_mac(mac) or addr.lower().startswith("fe80:"):
            continue
        by_mac.setdefault(mac, []).append(addr)
    return {mac: tuple(dict.fromkeys(sorted(addrs))) for mac, addrs in by_mac.items()}


def _parse_nmap_xml(xml_text: str, /) -> dict[str, tuple[str | None, str | None, str | None, float | None]]:
    found: dict[str, tuple[str | None, str | None, str | None, float | None]] = {}
    if not xml_text.strip():
        return found
    try:
        root = defusedxml.ElementTree.fromstring(xml_text)
    except defusedxml.ElementTree.ParseError:
        return found
    for host in root.findall("host"):
        status = host.find("status")
        if status is not None and status.attrib.get("state") != "up":
            continue
        ip: str | None = None
        mac: str | None = None
        vendor: str | None = None
        for addr in host.findall("address"):
            kind = addr.attrib.get("addrtype")
            raw_addr = addr.attrib.get("addr")
            raw_vendor = addr.attrib.get("vendor")
            vendor_str = raw_vendor if isinstance(raw_vendor, str) else None
            if kind == "ipv4" and isinstance(raw_addr, str):
                ip = raw_addr
            elif kind == "mac" and isinstance(raw_addr, str):
                mac, vendor = _normalize_mac(raw_addr), vendor_str
        if ip is None:
            continue
        ptr_elem = host.find("./hostnames/hostname")
        raw_ptr = ptr_elem.attrib.get("name") if ptr_elem is not None else None
        ptr = raw_ptr if isinstance(raw_ptr, str) else None
        times = host.find("times")
        raw_srtt = times.attrib.get("srtt") if times is not None else None
        srtt = _parse_int(raw_srtt) if isinstance(raw_srtt, str) else None
        found[ip] = (mac, vendor, ptr, round(srtt / 1000.0, 2) if srtt is not None else None)
    return found


def _safe_local_cidr(cidr: str | None, /) -> str | None:
    if cidr is None or not cidr:
        return None
    try:
        net = ipaddress.IPv4Network(cidr, strict=False)
    except ValueError:
        return None
    return str(net) if net.is_private and net.prefixlen >= 22 else None


async def _dns_sd_lines(args: Sequence[str], /, *, wait_s: float = 1.2) -> tuple[str, ...]:
    buf = bytearray()
    try:
        proc = await anyio.open_process(("dns-sd", *args), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return ()
    async with proc:
        with anyio.move_on_after(wait_s):
            if proc.stdout is not None:
                async for chunk in proc.stdout:
                    buf.extend(chunk)
        proc.terminate()
    return tuple(buf.decode("utf-8", errors="replace").splitlines())


def _index_bonjour_zone(svc: str, lines: Sequence[str], host_services: dict[str, set[str]], host_models: dict[str, str], /) -> None:
    instance_host: dict[str, str] = {}
    for line in lines:
        if (srv := _DNS_SD_SRV_RE.match(line)) is not None:
            host = f"{srv.group(2)}.local".lower()
            instance_host[srv.group(1)] = host
            host_services.setdefault(host, set()).add(svc)
        elif (txt := _DNS_SD_TXT_RE.match(line)) is not None and (host := instance_host.get(txt.group(1))) is not None:
            pairs = dict(_TXT_KV_RE.findall(txt.group(2)))
            label = " ".join(part for part in (pairs.get("manufacturer"), pairs.get("integrator"), pairs.get("model")) if part)
            if label and host not in host_models:
                host_models[host] = label


async def _collect_bonjour() -> tuple[tuple[str, ...], frozendict[str, tuple[str, ...]], frozendict[str, str]]:
    browse_lines = await _dns_sd_lines(("-B", "_services._dns-sd._udp", "local."), wait_s=1.2)
    services = tuple(sorted({f"{m.group(2)}.{m.group(1)}" for line in browse_lines if (m := _DNS_SD_SERVICE_RE.search(line)) is not None}))
    inspect_types = tuple(svc for svc in services if svc in _BONJOUR_INSPECT)
    host_services: dict[str, set[str]] = {}
    host_models: dict[str, str] = {}
    if inspect_types:
        zone_blocks = await anyio.amap(lambda svc: _dns_sd_lines(("-Z", svc, "local."), wait_s=1.0), inspect_types)
        for svc, lines in zip(inspect_types, zone_blocks):
            _index_bonjour_zone(svc, lines, host_services, host_models)
    return services, frozendict({host: tuple(sorted(svcs)) for host, svcs in host_services.items()}), frozendict(host_models)


def _classify_device(*, is_gateway: bool, is_self: bool, vendor: str | None, ptr_name: str | None, mdns_name: str | None, model: str | None, services: tuple[str, ...]) -> _DeviceClass:
    if is_gateway:
        return _DeviceClass.GATEWAY
    if is_self:
        return _DeviceClass.WORKSTATION
    text = " ".join(part.lower() for part in (ptr_name, mdns_name, model, vendor) if part is not None)
    svc_set = set(services)
    if any(tok in text for tok in ("roku", "webostv", "appletv", "shield", "chromecast", "sonos", "homepod", "tv", "entertainment")) or bool(
        svc_set & {"_googlecast._tcp", "_androidtvremote2._tcp", "_nv_shield_remote._tcp"}
    ):
        return _DeviceClass.TV_MEDIA
    if any(tok in text for tok in ("iphone", "ipad", "watch", "galaxy", "pixel", "s26", "s25", "s24", "android")):
        return _DeviceClass.MOBILE
    if any(tok in text for tok in ("macbook", "mbp", "imac", "mac-mini", "mac-studio", "mac.lan", "desktop-", "workstation", "thinkpad")) or bool(svc_set & {"_ssh._tcp", "_smb._tcp"}):
        return _DeviceClass.WORKSTATION
    if any(tok in text for tok in ("lwip", "espressif", "tuya", "shelly", "philips hue", "nest", "ring", "wyze", "ecobee", "printer", "epson", "brother", "canon")) or bool(
        svc_set & {"_hap._tcp", "_ipp._tcp", "_printer._tcp"}
    ):
        return _DeviceClass.IOT
    if any(tok in text for tok in ("sagemcom", "ubiquiti", "netgear", "cisco", "aruba", "mikrotik", "tp-link", "synology", "qnap", "asus")):
        return _DeviceClass.INFRASTRUCTURE
    return _DeviceClass.UNKNOWN


async def _reverse_name(ip: str, server: str, limiter: anyio.CapacityLimiter, /, *, query_timeout: str) -> str | None:
    async with limiter:
        probe = await _probe_dns("ptr", server, ip, "ptr", rrtype="PTR", reverse=True, query_timeout=query_timeout)
    return probe.answers[0].rstrip(".") if probe.answers else None


def _diff_lan(baseline_path: str, old: _LanReport, new_hosts: Sequence[_LanHost], /, *, compare_names: bool = True) -> _LanDiff:
    old_ip, new_ip = {h.ip: h for h in old.hosts}, {h.ip: h for h in new_hosts}
    old_mac, new_mac = {h.mac: h for h in old.hosts if h.mac is not None}, {h.mac: h for h in new_hosts if h.mac is not None}
    added = tuple(h for ip, h in new_ip.items() if ip not in old_ip and (h.mac is None or h.mac not in old_mac))
    removed = tuple(h for ip, h in old_ip.items() if ip not in new_ip and (h.mac is None or h.mac not in new_mac))
    ip_changed = tuple(_LanChange(mac, old_mac[mac].ip, h.ip) for mac, h in new_mac.items() if mac in old_mac and old_mac[mac].ip != h.ip)
    mac_changed = tuple(_LanChange(ip, old_ip[ip].mac, h.mac) for ip, h in new_ip.items() if ip in old_ip and old_ip[ip].mac != h.mac)
    renamed = (
        tuple(
            _LanChange(ip, old_ip[ip].ptr_name or old_ip[ip].mdns_name, h.ptr_name or h.mdns_name)
            for ip, h in new_ip.items()
            if ip in old_ip and (old_ip[ip].ptr_name or old_ip[ip].mdns_name) != (h.ptr_name or h.mdns_name)
        )
        if compare_names
        else ()
    )
    changed = {h.ip for h in added} | {m.after for m in ip_changed if m.after is not None} | {s.key for s in mac_changed} | {r.key for r in renamed}
    return _LanDiff(baseline_path, added, removed, ip_changed, mac_changed, renamed, sum(ip in old_ip and ip not in changed for ip in new_ip))


# --- [CLASSIFIERS]


def _gateway_degraded(gw: _TargetLatency | None, /) -> bool:
    if gw is None:
        return False
    tail_inflated = gw.p95_ms is not None and gw.p50_ms is not None and gw.p95_ms >= max(gw.p50_ms * 4.0, 20.0)
    return gw.loss_pct > 0.0 or len(gw.bursts) >= 2 or tail_inflated


def _classify_latency(latency: Sequence[_TargetLatency], gateway: str | None, /, *, local_busy: bool = False, speed: _SpeedBlock | None = None) -> tuple[_Finding, ...]:
    findings: list[_Finding] = []
    by_host = {item.host: item for item in latency}
    gw = by_host.get(gateway) if gateway is not None else None
    gw_bad = _gateway_degraded(gw)
    if gw is not None and gw.periodicity.awdl_cadence_match:
        findings.append(
            _Finding(
                "wifi",
                _Severity.HIGH,
                "awdl_periodic_spikes",
                "Gateway RTT spikes repeat near the 524.3 ms AWDL 512-TU cadence",
                f"gw={gw.host}, median_interval={gw.periodicity.median_interval_ms} ms, cv={gw.periodicity.cv}, spikes={gw.spike_count}, max={gw.max_ms} ms",
                'Set `com.apple.sharingd DiscoverableMode` to `"Contacts Only"` and restart `sharingd`.',
            )
        )
    elif gw is not None and gw_bad:
        findings.append(
            _Finding(
                "link",
                _Severity.HIGH if gw.loss_pct > 0.0 else _Severity.MEDIUM,
                "gateway_jitter_or_loss",
                "Sustained gateway tail jitter, bursts, or packet loss on the local hop",
                f"gw={gw.host}, p50={gw.p50_ms} ms, p95={gw.p95_ms} ms, bursts={len(gw.bursts)}, loss={gw.loss_pct}%",
                "Inspect Wi-Fi CCA/overlap via `network.py wifi` or test wired Ethernet.",
            )
        )
    if not gw_bad and not local_busy:
        cf_v4 = speed.cloudflare_v4 if speed is not None else None
        cf_v6 = speed.cloudflare_v6 if speed is not None else None
        tcp_pair = (
            (cf_v4.avg_latency_ms, cf_v6.avg_latency_ms)
            if cf_v4 is not None and cf_v6 is not None and cf_v4.avg_latency_ms is not None and cf_v6.avg_latency_ms is not None and cf_v4.avg_latency_ms >= cf_v6.avg_latency_ms * 1.25
            else None
        )
        match (by_host.get(_WAN_V4), by_host.get(_WAN_V6)):
            case (_TargetLatency(p50_ms=float(v4_p50), loss_pct=v4_loss), _TargetLatency(p50_ms=float(v6_p50), loss_pct=v6_loss)) if (
                v4_p50 >= v6_p50 * 1.5 or (v4_loss - v6_loss >= 5.0 and v6_loss == 0.0) or tcp_pair is not None
            ):
                if tcp_pair is not None:
                    v4_tcp, v6_tcp = tcp_pair
                    findings.append(
                        _Finding(
                            "wan",
                            _Severity.MEDIUM,
                            "ipv4_v6_gap",
                            "IPv4 lags IPv6 on both ICMP and TCP (consistent with ISP CGNAT or 464XLAT)",
                            f"icmp p50 v4={v4_p50} ms vs v6={v6_p50} ms (loss {v4_loss}% vs {v6_loss}%); tcp avg v4={v4_tcp} ms vs v6={v6_tcp} ms",
                            "Localize the translation hop with `trip -m json -4|-6 -p tcp -P 443 -C 5` and prefer native IPv6 peering.",
                        )
                    )
                else:
                    findings.append(
                        _Finding(
                            "wan",
                            _Severity.INFO,
                            "ipv4_v6_gap",
                            "IPv4 ICMP trails IPv6 on a clean local hop (uncorroborated by TCP)",
                            f"icmp p50 v4={v4_p50} ms vs v6={v6_p50} ms (loss {v4_loss}% vs {v6_loss}%)",
                            "Corroborate over TCP with `network.py diagnose --speed --family-split` and `trip -m json -4|-6 -p tcp -P 443 -C 5`.",
                        )
                    )
            case (_TargetLatency(received=v4_rcv, p50_ms=v4_p50), _TargetLatency(received=0, loss_pct=v6_loss)) if v4_rcv > 0:
                findings.append(
                    _Finding(
                        "wan",
                        _Severity.INFO,
                        "ipv6_unreachable",
                        "IPv6 WAN target is unreachable while IPv4 succeeds",
                        f"v4_p50={v4_p50} ms, v6_loss={v6_loss}%",
                        "Verify router IPv6 Passthrough or SLAAC delegation if the ISP provides IPv6.",
                    )
                )
            case _:
                pass
    return tuple(findings)


def _classify_speed(speed: _SpeedBlock | None, sysctls: Mapping[str, int], /) -> tuple[_Finding, ...]:
    if speed is None:
        return ()
    findings: list[_Finding] = []
    nq = speed.network_quality
    if nq is not None:
        rpms = tuple(val for val in (nq.dl_rpm, nq.ul_rpm) if val is not None)
        min_rpm = min(rpms, default=None)
        ul_ratio = (nq.peak_ul_ms / nq.base_rtt_ms) if nq.peak_ul_ms is not None and nq.base_rtt_ms is not None and nq.base_rtt_ms > 0.0 else None
        medium_rpm = min_rpm is not None and min_rpm < _APPLE_RPM_MEDIUM
        inflated_ul = ul_ratio is not None and ul_ratio >= 4.0 and nq.peak_ul_ms is not None and nq.peak_ul_ms >= 200.0
        if min_rpm is not None and min_rpm < _APPLE_RPM_LOW:
            findings.append(
                _Finding(
                    "wan",
                    _Severity.HIGH,
                    "bufferbloat",
                    "Responsiveness is in Apple's Low band (<200 RPM), proving severe bufferbloat under load",
                    f"dl={nq.dl_mbps} Mbps ({nq.dl_rpm} RPM), ul={nq.ul_mbps} Mbps ({nq.ul_rpm} RPM), base_rtt={nq.base_rtt_ms} ms, peak_ul={nq.peak_ul_ms} ms",
                    "Enable SQM (CAKE or fq_codel) shaped to 85-95% of clean line rate on the router and re-measure.",
                )
            )
        elif medium_rpm or inflated_ul:
            ratio_text = f", peak_ul_ratio={ul_ratio:.1f}x" if ul_ratio is not None else ""
            findings.append(
                _Finding(
                    "wan",
                    _Severity.MEDIUM,
                    "bufferbloat",
                    "Responsiveness is in Apple's Medium band (200-800 RPM) or loaded latency inflates >=4x over base RTT",
                    f"dl={nq.dl_mbps} Mbps ({nq.dl_rpm} RPM), ul={nq.ul_mbps} Mbps ({nq.ul_rpm} RPM), base_rtt={nq.base_rtt_ms} ms, peak_ul={nq.peak_ul_ms} ms{ratio_text}",
                    "Shape uplink/downlink with SQM (CAKE or fq_codel) and A/B test `networkQuality -s -c -f h3,L4S` vs `noL4S`.",
                )
            )
        if sysctls.get("net.inet.tcp.ecn") == 1 and nq.ecn == "ecn_disabled":
            findings.append(
                _Finding(
                    "stack",
                    _Severity.INFO,
                    "ecn_disabled_on_path",
                    "Host enables TCP ECN (`net.inet.tcp.ecn=1`) but `networkQuality` negotiated `ecn_disabled`",
                    f"sysctl net.inet.tcp.ecn=1, networkQuality ecn={nq.ecn}, l4s={nq.l4s}",
                    "Test `networkQuality -s -c -f h3,L4S` vs `noL4S` and inspect gateway/ISP ECN marking.",
                )
            )
    match (speed.cloudflare_v4, speed.cloudflare_v6):
        case (_FamilySpeed(dl_mbps=float(v4_dl)), _FamilySpeed(dl_mbps=float(v6_dl))) if v6_dl > 0.0 and v4_dl < v6_dl * 0.75:
            findings.append(
                _Finding(
                    "wan",
                    _Severity.MEDIUM,
                    "ipv4_throughput_penalty",
                    "IPv4 download throughput trails IPv6 by >25% (CGNAT/464XLAT overhead)",
                    f"v4_dl={v4_dl} Mbps, v6_dl={v6_dl} Mbps",
                    "Prefer native IPv6 peering and verify router IPv6 Passthrough is enabled.",
                )
            )
        case _:
            pass
    return tuple(findings)


def _classify_tailscale(ts: _TailscaleSummary, /) -> tuple[_Finding, ...]:
    if ts.state in {"not_installed", "Stopped", "error"}:
        return ()
    findings: list[_Finding] = []
    if ts.exit_node_active is not None:
        findings.append(
            _Finding(
                "tailscale",
                _Severity.MEDIUM,
                "tailscale_exit_node_active",
                "Internet traffic routes through a Tailscale exit node",
                f"exit_node={ts.exit_node_active}",
                "Retest with exit node off before attributing WAN slowness to local Wi-Fi or ISP.",
            )
        )
    if ts.mapping_varies is True or (ts.active_peers > 0 and ts.derp_peers > 0):
        findings.append(
            _Finding(
                "tailscale",
                _Severity.MEDIUM if ts.mapping_varies is True else _Severity.INFO,
                "tailscale_derp_relay",
                "Active Tailscale peer traffic is DERP-relayed or behind endpoint-dependent NAT mapping",
                f"active_direct={ts.direct_peers}/{ts.active_peers}, active_derp={ts.derp_peers}, mapping_varies={ts.mapping_varies}, preferred_derp={ts.preferred_derp}",
                "Test `tailscale ping --until-direct <peer>` and ensure UDP/IPv6 direct path is permitted.",
            )
        )
    if ts.funnel_active:
        findings.append(
            _Finding(
                "tailscale",
                _Severity.HIGH,
                "tailscale_funnel_exposed",
                "Tailscale Funnel exposes local service(s) to the public internet",
                f"funnel={', '.join(ts.funnel_endpoints)}",
                "Confirm public exposure is intentional or disable via `tailscale funnel reset`.",
            )
        )
    if ts.run_ssh:
        findings.append(
            _Finding(
                "tailscale",
                _Severity.INFO,
                "tailscale_ssh_enabled",
                "Tailscale SSH server is enabled on this host",
                "RunSSH=true",
                "Verify tailnet ACL ssh rules restrict access to intended users and tags.",
            )
        )
    return tuple(findings)


def _classify_stack_and_processes(stack: _StackPosture, processes: Sequence[_ProcessTraffic], /) -> tuple[_Finding, ...]:
    findings: list[_Finding] = []
    if (stack.interface.ierrs or 0) > 0 or (stack.interface.oerrs or 0) > 0:
        findings.append(
            _Finding(
                "link",
                _Severity.MEDIUM,
                "interface_errors",
                "Primary interface reports link-level packet errors",
                f"{stack.interface.interface}: ierrs={stack.interface.ierrs}, oerrs={stack.interface.oerrs}",
                "Check cable, adapter, or PHY link health and monitor error delta under traffic.",
            )
        )
    findings.extend(
        _Finding(
            "host",
            _Severity.MEDIUM,
            "local_bandwidth_consumer",
            f"Active local process `{proc.process}` is transferring >1 MiB/s during measurement",
            f"pid={proc.pid}, rx={proc.rx_bytes_per_s / 1_048_576.0:.2f} MiB/s, tx={proc.tx_bytes_per_s / 1_048_576.0:.2f} MiB/s",
            "Pause bulk sync or uploads before attributing latency or throughput drops to the network.",
        )
        for proc in processes[:3]
        if proc.total_bytes_per_s >= 1_048_576.0
    )
    if stack.sysctls.get("net.inet.tcp.l4s") == 0 and stack.sysctls.get("net.classq.fq_codel.enable_l4s") == 1:
        findings.append(
            _Finding(
                "stack",
                _Severity.INFO,
                "tcp_l4s_disabled",
                "macOS fq_codel L4S is enabled while TCP L4S (`net.inet.tcp.l4s`) is off",
                "net.inet.tcp.l4s=0, net.classq.fq_codel.enable_l4s=1, net.inet.tcp.ecn=1",
                "A/B test L4S responsiveness with `networkQuality -s -c -f h3,L4S` vs `noL4S` before tuning sysctls.",
            )
        )
    return tuple(findings)


def _classify_audit_extras(fw: _FirewallState, listeners: _ListenerSummary, dns: Sequence[_DnsProbe], /) -> tuple[_Finding, ...]:
    findings: list[_Finding] = []
    if fw.app_firewall_enabled is False:
        findings.append(
            _Finding(
                "host_security",
                _Severity.MEDIUM,
                "app_firewall_disabled",
                "macOS Application Firewall is disabled",
                f"app_firewall={fw.app_firewall_enabled}, stealth={fw.stealth_mode}, pf={fw.pf_enabled}",
                "Enable via `sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on` if unintended.",
            )
        )
    if listeners.lan_or_wildcard_count > 0:
        sample = ", ".join(f"{sock.process}:{sock.protocol}/{sock.port}" for sock in listeners.lan_or_wildcard[:8])
        findings.append(
            _Finding(
                "host_security",
                _Severity.INFO,
                "lan_wildcard_listeners",
                f"{listeners.lan_or_wildcard_count} listening socket(s) bind LAN or wildcard interfaces",
                f"privileged_lsof={listeners.privileged}, sample=[{sample}]",
                "Rebind dev services to `127.0.0.1` or `[::1]` unless LAN/tailnet access is required.",
            )
        )
    by_label = {probe.label: probe for probe in dns}
    local_c, direct_c = by_label.get("local_cached"), by_label.get("direct_cf_udp")
    if local_c is not None and direct_c is not None and local_c.time_ms is not None and direct_c.time_ms is not None and local_c.time_ms > direct_c.time_ms * 1.5:
        findings.append(
            _Finding(
                "dns",
                _Severity.MEDIUM,
                "slow_local_dns",
                "Local resolver cached lookup exceeds 1.5x direct WAN UDP latency",
                f"local_cached={local_c.time_ms} ms ({local_c.server}), direct_1.1.1.1={direct_c.time_ms} ms",
                "Inspect router or MagicDNS forwarding overhead and compare against `q --format=json @https://1.1.1.1/dns-query`.",
            )
        )
    return tuple(findings)


def _compare_diagnose(baseline_path: str, old: _DiagnoseReport, new: _DiagnoseReport, /) -> _DiagnoseComparison:
    old_lat, new_lat = {i.host: i for i in old.latency}, {i.host: i for i in new.latency}
    old_gw, new_gw = old_lat.get(old.stack.route_v4.gateway or ""), new_lat.get(new.stack.route_v4.gateway or "")
    old_v4, new_v4 = old_lat.get(_WAN_V4), new_lat.get(_WAN_V4)
    old_v6, new_v6 = old_lat.get(_WAN_V6), new_lat.get(_WAN_V6)
    old_nq = old.speed.network_quality if old.speed is not None else None
    new_nq = new.speed.network_quality if new.speed is not None else None
    pairs: tuple[tuple[str, float | None, float | None, str], ...] = (
        ("gateway_p50", old_gw.p50_ms if old_gw is not None else None, new_gw.p50_ms if new_gw is not None else None, "ms"),
        ("gateway_p95", old_gw.p95_ms if old_gw is not None else None, new_gw.p95_ms if new_gw is not None else None, "ms"),
        ("gateway_max", old_gw.max_ms if old_gw is not None else None, new_gw.max_ms if new_gw is not None else None, "ms"),
        ("wan_v4_p50", old_v4.p50_ms if old_v4 is not None else None, new_v4.p50_ms if new_v4 is not None else None, "ms"),
        ("wan_v6_p50", old_v6.p50_ms if old_v6 is not None else None, new_v6.p50_ms if new_v6 is not None else None, "ms"),
        ("wifi_cca", float(old.wifi.wdutil.cca_pct) if old.wifi.wdutil.cca_pct is not None else None, float(new.wifi.wdutil.cca_pct) if new.wifi.wdutil.cca_pct is not None else None, "%"),
        ("wifi_tx_rate", old.wifi.wdutil.tx_rate_mbps, new.wifi.wdutil.tx_rate_mbps, "Mbps"),
        ("download", old_nq.dl_mbps if old_nq is not None else None, new_nq.dl_mbps if new_nq is not None else None, "Mbps"),
        ("upload", old_nq.ul_mbps if old_nq is not None else None, new_nq.ul_mbps if new_nq is not None else None, "Mbps"),
        ("dl_rpm", old_nq.dl_rpm if old_nq is not None else None, new_nq.dl_rpm if new_nq is not None else None, "RPM"),
        ("ul_rpm", old_nq.ul_rpm if old_nq is not None else None, new_nq.ul_rpm if new_nq is not None else None, "RPM"),
    )
    deltas = tuple(_MetricDelta(n, b, a, round(a - b, 2) if b is not None and a is not None else None, u) for n, b, a, u in pairs if b is not None or a is not None)
    old_codes, new_codes = {item.code for item in old.findings}, {item.code for item in new.findings}
    return _DiagnoseComparison(baseline_path, old.timestamp, deltas, tuple(sorted(old_codes - new_codes)), tuple(sorted(new_codes - old_codes)))


async def _load_snapshot[T](path: Path, kind: type[T], /) -> T | _ErrorResult:
    try:
        raw = await anyio.Path(path).read_bytes()
    except OSError as exc:
        return _ErrorResult(error=f"cannot read baseline {path}: {exc}")
    try:
        return msgspec.json.decode(raw, type=kind)
    except msgspec.DecodeError as exc:
        return _ErrorResult(error=f"invalid baseline JSON in {path}: {exc}")


async def _save_snapshot(path: Path, record: msgspec.Struct, /) -> _ErrorResult | None:
    try:
        await anyio.Path(path).write_bytes(msgspec.json.format(msgspec.json.encode(record), indent=2) + b"\n")
    except OSError as exc:
        return _ErrorResult(error=f"cannot write snapshot {path}: {exc}")
    return None


def _dedupe_findings(groups: Iterable[Sequence[_Finding]], /) -> tuple[_Finding, ...]:
    rank = {_Severity.HIGH: 0, _Severity.MEDIUM: 1, _Severity.INFO: 2}
    flat = [item for group in groups for item in group]
    unique = [next(group) for _, group in groupby(sorted(flat, key=lambda f: f.code), key=lambda f: f.code)]
    return tuple(sorted(unique, key=lambda f: (rank[f.severity], f.layer, f.code)))


# --- [COMPOSITION] ----------------------------------------------------------------------


def _emit(result: msgspec.Struct | int | None, /) -> int:
    match result:
        case None:
            return 0
        case int():
            return result
        case _ErrorResult(code=code):
            sys.stderr.buffer.write(msgspec.json.format(msgspec.json.encode(result), indent=2) + b"\n")
            return code
        case _:
            sys.stdout.buffer.write(msgspec.json.format(msgspec.json.encode(result), indent=2) + b"\n")
            return 0


app = cyclopts.App(name="network", help=__doc__, result_action=(_emit, "sys_exit"))

type _PositiveInt = Annotated[int, cyclopts.Parameter(validator=cyclopts.validators.Number(gt=0))]
type _NonNegativeInt = Annotated[int, cyclopts.Parameter(validator=cyclopts.validators.Number(gte=0))]


@app.command
async def diagnose(
    *,
    speed: bool = False,
    family_split: bool = False,
    count: _PositiveInt = 20,
    interval_ms: _PositiveInt = 100,
    speed_seconds: _PositiveInt = 15,
    targets: Annotated[tuple[str, ...], cyclopts.Parameter(consume_multiple=True)] = (),
    interface: str | None = None,
    save: Path | None = None,
    baseline: Path | None = None,
) -> _DiagnoseReport | _ErrorResult:
    """Run parallel read-only layer triage with optional post-latency speed tests and bottleneck classification.

    Args:
        speed: Run `networkQuality` strictly after latency sampling to measure DL/UL throughput and bufferbloat RPM.
        family_split: Run sequential IPv4 and IPv6 `cfspeedtest` passes to quantify CGNAT or 464XLAT throughput penalties.
        count: ICMP echo count per target for `fping -J`.
        interval_ms: Milliseconds between pings per target.
        speed_seconds: Maximum duration in seconds for `networkQuality`.
        targets: Extra hosts or IPs to include beside the gateway, 1.1.1.1, and 2606:4700:4700::1111.
        interface: Network interface to inspect instead of the active default-route interface.
        save: Write the resulting JSON report to this path for later before/after comparison.
        baseline: Load a prior `diagnose` JSON snapshot and emit before/after metric deltas.

    Returns:
        Structured diagnostic report or an error result if baseline/route/save fails.
    """
    loaded_baseline: _DiagnoseReport | None = None
    if baseline is not None:
        loaded = await _load_snapshot(baseline, _DiagnoseReport)
        if isinstance(loaded, _ErrorResult):
            return loaded
        loaded_baseline = loaded
    stack = await _collect_stack(interface)
    if isinstance(stack, _ErrorResult):
        return stack
    ping_targets = tuple(dict.fromkeys((*(t for t in (stack.route_v4.gateway, _WAN_V4, _WAN_V6) if t is not None), *targets)))
    wifi_data = _WifiMerged(msgspec.Raw(b"null"), _WdutilWifi())
    ts_data = _TailscaleSummary(state="Unknown")
    latency_data: tuple[_TargetLatency, ...] = ()
    proc_data: tuple[_ProcessTraffic, ...] = ()
    async with anyio.create_task_group() as tasks:
        wifi_task = tasks.create_task(_collect_wifi(mode=_WifiScanMode.CACHED, include_scan_lists=False))
        ts_task = tasks.create_task(_collect_tailscale())
        lat_task = tasks.create_task(_run_fping(ping_targets, count=count, interval_ms=interval_ms))
        proc_task = tasks.create_task(_collect_nettop(interval_s=1))
        wifi_data, _ = await wifi_task
        ts_data, latency_data, proc_data = await ts_task, await lat_task, await proc_task
    speed_block: _SpeedBlock | None = None
    if speed or family_split:
        nq = await _run_network_quality(max_seconds=speed_seconds, interface=interface) if speed else None
        lat_map = {item.host: item for item in latency_data}
        v4_lat, v6_lat = lat_map.get(_WAN_V4), lat_map.get(_WAN_V6)
        auto_split = speed and v4_lat is not None and v6_lat is not None and v4_lat.p50_ms is not None and v6_lat.p50_ms is not None and v4_lat.p50_ms >= v6_lat.p50_ms * 1.5
        cf_v4 = await _run_cfspeedtest("ipv4") if family_split or auto_split else None
        cf_v6 = await _run_cfspeedtest("ipv6") if family_split or auto_split else None
        speed_block = _SpeedBlock(nq, cf_v4, cf_v6)
    local_busy = any(proc.total_bytes_per_s >= 1_048_576.0 for proc in proc_data[:3])
    findings = _dedupe_findings((
        wifi_data.findings,
        _classify_latency(latency_data, stack.route_v4.gateway, local_busy=local_busy, speed=speed_block),
        _classify_speed(speed_block, stack.sysctls),
        _classify_tailscale(ts_data),
        _classify_stack_and_processes(stack, proc_data),
    ))
    report = _DiagnoseReport(_now_iso(), stack, wifi_data, ts_data, latency_data, proc_data, speed_block, findings)
    if loaded_baseline is not None and baseline is not None:
        report = msgspec.structs.replace(report, comparison=_compare_diagnose(str(baseline), loaded_baseline, report))
    if save is not None and (err := await _save_snapshot(save, report)) is not None:
        return err
    return report


@app.command
async def wifi(*, scan: _WifiScanMode = _WifiScanMode.ACTIVE, interface: str | None = None) -> _WifiMerged:
    """Merge unredacted CoreWLAN radio/overlap scan from `wifi.swift` with `wdutil info` PHY/CCA/AWDL telemetry.

    Args:
        scan: CoreWLAN scan mode (`active` for live AP scan, `cached` for zero-scan cache analysis, `none` for radio state only).
        interface: Specific Wi-Fi interface name (defaults to primary Wi-Fi interface).

    Returns:
        Combined CoreWLAN, wdutil, recommendations, and Wi-Fi findings record.
    """
    merged, _ = await _collect_wifi(mode=scan, interface=interface)
    return merged


@app.command
async def monitor(
    *, duration: _NonNegativeInt = 15, interval_ms: _PositiveInt = 100, targets: Annotated[tuple[str, ...], cyclopts.Parameter(consume_multiple=True)] = (), wifi: bool = False, out: Path | None = None
) -> _MonitorReport | _ErrorResult:
    """Run continuous latency monitoring with streaming NDJSON append, percentiles, spike bursts, and optional Wi-Fi telemetry.

    Args:
        duration: Total monitoring window in seconds (`0` runs continuously until SIGINT or SIGTERM).
        interval_ms: Milliseconds between pings per target.
        targets: Target hosts or IPs (defaults to active IPv4 gateway, 1.1.1.1, and 2606:4700:4700::1111).
        wifi: Periodically sample non-scanning Wi-Fi radio state (`wifi.swift --no-scan` + `wdutil`) alongside pings.
        out: Optional path to append NDJSON sample events live as they arrive, ending with the summary record.

    Returns:
        Monitoring summary report or an error result if `--out` cannot be opened or no route exists.
    """
    sink: anyio.AsyncFile[bytes] | None = None
    if out is not None:
        try:
            sink = await anyio.open_file(out, "ab")
        except OSError as exc:
            return _ErrorResult(error=f"cannot open monitor NDJSON {out}: {exc}")
    route = _parse_route((await _run_cmd(("route", "-n", "get", "default"))).stdout)
    chosen = targets or tuple(t for t in (route.gateway, _WAN_V4, _WAN_V6) if t is not None)
    if not chosen:
        if sink is not None:
            await sink.aclose()
        return _ErrorResult(error="no targets and no active default IPv4 gateway found")
    count = None if duration == 0 else max(1, math.ceil((duration * 1000) / interval_ms))
    started_iso, started_mono = _now_iso(), time.monotonic()
    wifi_samples: list[_WifiSample] = []
    done_event = anyio.Event()
    stop_event = anyio.Event()
    sink_lock = anyio.Lock()

    async def handle_signals() -> None:
        with anyio.open_signal_receiver(signal.SIGINT, signal.SIGTERM) as signals:
            async for _ in signals:
                stop_event.set()
                return

    async def sample_wifi_loop() -> None:
        while not done_event.is_set() and not stop_event.is_set():
            snap, view = await _collect_wifi(mode=_WifiScanMode.NONE)
            cur = view.current if view is not None else None
            coex = view.coexistence if view is not None else None
            wd = snap.wdutil
            rssi = cur.rssi if cur is not None and cur.rssi is not None else wd.rssi_dbm
            noise = cur.noise if cur is not None and cur.noise is not None else wd.noise_dbm
            item = _WifiSample(
                timestamp=_now_iso(),
                elapsed_s=round(time.monotonic() - started_mono, 3),
                rssi_dbm=rssi,
                noise_dbm=noise,
                snr_db=cur.snr if cur is not None and cur.snr is not None else (None if rssi is None or noise is None else rssi - noise),
                cca_pct=wd.cca_pct,
                mcs_index=wd.mcs_index if wd.mcs_index is not None else (cur.mcs_index if cur is not None else None),
                nss=wd.nss if wd.nss is not None else (cur.nss if cur is not None else None),
                tx_rate_mbps=wd.tx_rate_mbps if wd.tx_rate_mbps is not None else (cur.tx_rate_mbps if cur is not None else None),
                awdl_enabled=wd.awdl_enabled,
                airdrop_mode=(coex.airdrop_mode if coex is not None else None) or wd.awdl_airdrop_mode,
            )
            wifi_samples.append(item)
            await _write_ndjson(sink, sink_lock, msgspec.json.encode(_MonitorEvent("wifi", item.timestamp, item.elapsed_s, wifi=item)))
            with anyio.move_on_after(2.0):
                await done_event.wait()

    async def run_pings() -> tuple[_TargetLatency, ...]:
        rows = await _run_fping(chosen, count=count, interval_ms=interval_ms, sink=sink, sink_lock=sink_lock, stop_event=stop_event)
        done_event.set()
        return rows

    latency_rows: tuple[_TargetLatency, ...] = ()
    try:
        async with anyio.create_task_group() as tasks:
            sig_task = tasks.create_task(handle_signals())
            ping_task = tasks.create_task(run_pings())
            wifi_task = tasks.create_task(sample_wifi_loop()) if wifi else None
            latency_rows = await ping_task
            sig_task.cancel()
            if wifi_task is not None:
                wifi_task.cancel()
        report = _MonitorReport(
            started_iso, round(time.monotonic() - started_mono, 2), interval_ms, latency_rows, tuple(wifi_samples), _dedupe_findings((_classify_latency(latency_rows, route.gateway),))
        )
        await _write_ndjson(sink, sink_lock, msgspec.json.encode(report))
        return report
    finally:
        if sink is not None:
            await sink.aclose()


@app.command
async def audit(*, dns_domain: str = "example.com", interface: str | None = None) -> _AuditReport | _ErrorResult:
    """Audit host stack tuning, Wi-Fi/AWDL, IPv4/IPv6 parity, cached vs uncached DNS, Tailscale, firewall, and listeners.

    Args:
        dns_domain: Domain name for cached vs uncached DNS latency probes via `q`.
        interface: Network interface to inspect instead of the active default-route interface.

    Returns:
        Structured configuration, performance, and defensive posture report, or an error if no route exists.
    """
    stack = await _collect_stack(interface)
    if isinstance(stack, _ErrorResult):
        return stack
    ping_targets = tuple(t for t in (stack.route_v4.gateway, _WAN_V4, _WAN_V6) if t is not None)
    wifi_data = _WifiMerged(msgspec.Raw(b"null"), _WdutilWifi())
    lat_data: tuple[_TargetLatency, ...] = ()
    dns_data: tuple[_DnsProbe, ...] = ()
    ts_data = _TailscaleSummary(state="Unknown")
    fw_data = _FirewallState()
    ls_data = _ListenerSummary(privileged=False, loopback_count=0, lan_or_wildcard_count=0, lan_or_wildcard=(), loopback=())
    async with anyio.create_task_group() as tasks:
        wifi_task = tasks.create_task(_collect_wifi(mode=_WifiScanMode.CACHED, include_scan_lists=False))
        lat_task = tasks.create_task(_run_fping(ping_targets, count=6, interval_ms=100))
        dns_task = tasks.create_task(_collect_dns_posture(dns_domain, stack.route_v4.gateway))
        ts_task = tasks.create_task(_collect_tailscale())
        fw_task = tasks.create_task(_collect_firewall())
        ls_task = tasks.create_task(_collect_listeners())
        wifi_data, _ = await wifi_task
        lat_data, dns_data, ts_data, fw_data, ls_data = await lat_task, await dns_task, await ts_task, await fw_task, await ls_task
    findings = _dedupe_findings((
        wifi_data.findings,
        _classify_latency(lat_data, stack.route_v4.gateway),
        _classify_tailscale(ts_data),
        _classify_stack_and_processes(stack, ()),
        _classify_audit_extras(fw_data, ls_data, dns_data),
    ))
    return _AuditReport(_now_iso(), stack, wifi_data, lat_data, dns_data, ts_data, fw_data, ls_data, findings)


@app.command
async def lan(*, active: bool = False, dns: bool = True, interface: str | None = None, save: Path | None = None, baseline: Path | None = None) -> _LanReport | _ErrorResult:
    """Inventory local subnet hosts with OUI vendors, PTR/mDNS/Bonjour services, device classes, IPv6 correlation, and baseline diff.

    Args:
        active: Run `sudo -n nmap -sn -PR -oX -` strictly over the local private interface subnet to refresh live hosts.
        dns: Resolve PTR (gateway) and mDNS `.local` hostnames via `q` (pass `--no-dns` for fastest offline inventory).
        interface: Network interface to inventory instead of the active default-route interface.
        save: Save the JSON inventory snapshot to this path for drift tracking.
        baseline: Compare the current inventory against a previously saved JSON snapshot.

    Returns:
        Structured LAN device and IP organization report, or an error result on baseline/route/save failure.
    """
    loaded_baseline: _LanReport | None = None
    if baseline is not None:
        loaded = await _load_snapshot(baseline, _LanReport)
        if isinstance(loaded, _ErrorResult):
            return loaded
        loaded_baseline = loaded
    stack = await _collect_stack(interface)
    if isinstance(stack, _ErrorResult):
        return stack
    iface = stack.interface.interface
    safe_cidr = _safe_local_cidr(stack.interface.ipv4_cidr)
    cmd_specs: list[Sequence[str]] = [("sudo", "-n", "arp", "-an"), ("sudo", "-n", "ndp", "-an"), ("tshark", "-G", "manuf")]
    if active and safe_cidr is not None:
        cmd_specs.append(("sudo", "-n", "nmap", "-sn", "-PR", "-oX", "-", safe_cidr))
    cmds_out: tuple[_CmdResult, ...] = ()
    bonjour_services: tuple[str, ...] = ()
    bonjour_host_svcs: Mapping[str, tuple[str, ...]] = dict[str, tuple[str, ...]]()
    bonjour_host_models: Mapping[str, str] = dict[str, str]()
    async with anyio.create_task_group() as tasks:
        cmds_task = tasks.create_task(_run_many(cmd_specs))
        bonjour_task = tasks.create_task(_collect_bonjour())
        cmds_out = await cmds_task
        bonjour_services, bonjour_host_svcs, bonjour_host_models = await bonjour_task
    arp_res, ndp_res, manuf_res, *nmap_rest = cmds_out
    arp_map, incomplete_count = _parse_arp(arp_res.stdout, iface)
    ndp_by_mac = _parse_ndp(ndp_res.stdout, iface)
    oui36, oui28, oui24 = _parse_manuf(manuf_res.stdout) if manuf_res.ok else (frozendict(), frozendict(), frozendict())
    nmap_map = _parse_nmap_xml(nmap_rest[0].stdout) if nmap_rest and nmap_rest[0].ok else {}
    all_ips = sorted({*arp_map, *nmap_map, *(ip for ip in (stack.interface.ipv4, stack.route_v4.gateway) if ip is not None)}, key=_ipv4_sort_key)
    ptr_map: dict[str, str | None] = {}
    mdns_map: dict[str, str | None] = {}
    if dns and all_ips:
        limiter = anyio.CapacityLimiter(16)
        gw_server = stack.route_v4.gateway or "system"
        async with anyio.create_task_group() as tasks:
            ptr_task = tasks.create_task(anyio.amap(lambda ip: _reverse_name(ip, gw_server, limiter, query_timeout="500ms"), all_ips))
            mdns_task = tasks.create_task(anyio.amap(lambda ip: _reverse_name(ip, _MDNS_SERVER, limiter, query_timeout="350ms"), all_ips))
            ptr_map, mdns_map = dict(zip(all_ips, await ptr_task)), dict(zip(all_ips, await mdns_task))
    hosts: list[_LanHost] = []
    for ip in all_ips:
        nm_mac, nm_vendor, nm_ptr, nm_rtt = nmap_map.get(ip, (None, None, None, None))
        is_self, is_gw = ip == stack.interface.ipv4, ip == stack.route_v4.gateway
        mac = nm_mac or arp_map.get(ip) or (stack.interface.mac if is_self else None)
        private_mac = (bool(int(mac[:2], 16) & 0x02) and not bool(int(mac[:2], 16) & 0x01)) if mac is not None else False
        oui_val = int(mac.replace(":", ""), 16) if mac is not None else 0
        vendor = nm_vendor or (None if mac is None or private_mac else (oui36.get(oui_val >> 12) or oui28.get(oui_val >> 20) or oui24.get(oui_val >> 24)))
        ptr_name, mdns_name = ptr_map.get(ip) or nm_ptr, mdns_map.get(ip)
        mdns_key = mdns_name.lower() if mdns_name is not None else ""
        host_svcs = bonjour_host_svcs.get(mdns_key, ())
        host_model = bonjour_host_models.get(mdns_key)
        role = (
            _HostRole.GATEWAY
            if is_gw
            else _HostRole.SELF
            if is_self
            else _HostRole.NAMED
            if (ptr_name is not None or mdns_name is not None)
            else _HostRole.VENDOR_KNOWN
            if vendor is not None
            else _HostRole.RANDOMIZED_UNKNOWN
            if private_mac
            else _HostRole.UNKNOWN
        )
        dev_class = _classify_device(is_gateway=is_gw, is_self=is_self, vendor=vendor, ptr_name=ptr_name, mdns_name=mdns_name, model=host_model, services=host_svcs)
        hosts.append(_LanHost(ip, mac, private_mac, vendor, ptr_name, mdns_name, host_model, host_svcs, ndp_by_mac.get(mac, ()) if mac is not None else (), nm_rtt, is_gw, is_self, role, dev_class))
    host_tuple = tuple(hosts)
    private_count = sum(host.private_mac for host in host_tuple)
    unknown_count = sum(host.role in {_HostRole.UNKNOWN, _HostRole.RANDOMIZED_UNKNOWN} for host in host_tuple)
    class_counts = frozendict(sorted(Counter(host.device_class.value for host in host_tuple).items()))
    lan_findings: list[_Finding] = []
    if private_count > 0:
        priv_ips = tuple(host.ip for host in host_tuple if host.private_mac)
        extra = f" (+{len(priv_ips) - 8} more)" if len(priv_ips) > 8 else ""
        lan_findings.append(
            _Finding(
                "lan",
                _Severity.INFO,
                "private_mac_hosts",
                f"{private_count} LAN host(s) use locally administered (Private/Randomized) MAC addresses",
                f"ips={', '.join(priv_ips[:8])}{extra}",
                "Set Private Wi-Fi Address to Fixed (not Rotating) on trusted home devices so each keeps one MAC per SSID, then assign DHCP reservations.",
            )
        )
    if stack.dhcp.domain_name is not None and stack.dhcp.domain_name == "lan":
        lan_findings.append(
            _Finding(
                "lan",
                _Severity.INFO,
                "non_rfc8375_domain",
                "DHCP advertises `.lan` instead of RFC 8375 `.home.arpa`",
                f"domain_name={stack.dhcp.domain_name}",
                "Prefer `home.arpa` when configuring custom local router DNS domains.",
            )
        )
    report = _LanReport(
        timestamp=_now_iso(),
        mode="active" if active and safe_cidr is not None else "passive",
        interface=iface,
        cidr=safe_cidr,
        gateway=stack.route_v4.gateway,
        self_ip=stack.interface.ipv4,
        dhcp=stack.dhcp,
        total_hosts=len(host_tuple),
        named_hosts=sum(host.ptr_name is not None or host.mdns_name is not None for host in host_tuple),
        private_mac_hosts=private_count,
        ipv6_hosts=sum(bool(host.ipv6_addresses) for host in host_tuple),
        unknown_hosts=unknown_count,
        incomplete_arp_count=incomplete_count,
        bonjour_services=bonjour_services,
        class_counts=class_counts,
        hosts=host_tuple,
        findings=tuple(lan_findings),
    )
    if loaded_baseline is not None and baseline is not None:
        report = msgspec.structs.replace(report, diff=_diff_lan(str(baseline), loaded_baseline, host_tuple, compare_names=dns))
    if save is not None and (err := await _save_snapshot(save, report)) is not None:
        return err
    return report


if __name__ == "__main__":
    app()
