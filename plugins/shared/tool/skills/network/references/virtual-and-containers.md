# [VIRTUAL_AND_CONTAINERS]

Virtual machine attachment modes, paravirtual and passthrough NICs, macOS runtimes, container namespaces, firewall isolation, and nested MTU budgets.

## [01]-[VM_MODES]

Attachment mode selection trades Layer 2 reachability, broadcast scope, host isolation, and uplink compatibility:

| [INDEX] | [MODE]               | [L2_SCOPE]                           | [ISOLATION]                         | [FIT]                              |
| :-----: | :------------------- | :----------------------------------- | :---------------------------------- | :--------------------------------- |
|  [01]   | Bridged              | Physical LAN/VLAN, own DHCP/mDNS     | Full LAN peer, zero NAT state       | Wired servers, routers, mDNS hosts |
|  [02]   | Shared / NAT         | Host NAT (`vmnet`, SLIRP, `gvproxy`) | Outbound WAN, no inbound or mDNS    | Dev VMs, laptops, Wi-Fi hosts      |
|  [03]   | Host-Only / Internal | Host and peer VMs, unrouted VLAN     | Zero WAN egress, private management | Offline labs, storage planes       |
|  [04]   | Linux `macvlan`      | Direct wired LAN, own guest MACs     | Host NIC blocked from own children  | Multi-MAC guests, no bridge tax    |
|  [05]   | Linux `ipvlan`       | Shared parent MAC (`l2`/`l3`)        | `l3`/`l3s` blocks broadcast and L2  | One-MAC ports, high-density pods   |

Standard 802.11 infrastructure frames hold 3 MAC fields (`RA`, `TA`, `DA`/`SA`), and access points drop frames with source MACs outside the associated host radio:
- Wi-Fi bridging failure -> bridged VMs lose ARP, DHCP, and NDP unless MAC translation rewrites frames (breaking DHCP IDs and dual-stack NDP)
- Wi-Fi workarounds -> L2 bridging over Wi-Fi requires 4-address WDS (rare AP support) or Linux L3 proxy-ARP with `/32` routes and `dhcp-helper`
- Hypervisor uplink -> connect hypervisors hosting bridged VMs or routers over Ethernet; run Wi-Fi guests in Shared NAT or routed subnets

Linux hypervisor bridges and SDN stacks prevent per-VLAN bridge sprawl across multi-tenant hosts:
- VLAN-aware Linux bridge -> set `bridge-vlan-aware yes` and `bridge-vids 2-4094` in `/etc/network/interfaces`, then run `ifreload -a`
- Proxmox SDN -> configures Zones (`Simple`, `VLAN`, `QinQ`, `VXLAN`, `EVPN`) and VNets in `/etc/network/interfaces.d/sdn`, with `dnsmasq` IPAM
- Open vSwitch (`ovs-vsctl`) -> adds OpenFlow, RSTP, and flow export; keep OVS trunk bridges untagged and attach host IPs to internal VLAN ports
- `br_netfilter` trap -> container daemons auto-load `br_netfilter` and push L2 VM frames through host `FORWARD` and conntrack
- Pure VM bridges -> set `net.bridge.bridge-nf-call-iptables=0` and `net.bridge.bridge-nf-call-ip6tables=0` (or use `nf_conntrack_bridge`)
- VM bridge STP -> set `bridge_stp off` and `bridge_fd 0` (or portfast) on TAP bridges to prevent 30 s forwarding-delay stalls at boot

Use `references/lan.md` for 802.1Q VLAN zones, trunk hardening, and inter-VLAN firewall policy.

Linux `macvlan` and `ipvlan` attach namespaces straight to a parent NIC without bridge STP or MAC-table learning:
- `macvlan` modes -> `bridge` switches children locally, `vepa` reflects via hairpin switch, `private` isolates peers, `passthru` binds one guest
- `ipvlan` triggers -> select `ipvlan` over `macvlan` on one-MAC port-security switches, NIC MAC-filter overflow, or untrusted namespaces
- `ipvlan` modes -> `l2` switches locally sharing parent MAC, `l3` routes without broadcast/multicast, `l3s` adds Netfilter conntrack hooks
- Host-to-macvlan path -> Linux blocks traffic between parent NIC and own `macvlan` children; add a host `macvlan` interface in `mode bridge`
- Address reservation -> exclude host `macvlan` IP from guest pools (`--aux-address` in Docker) and route guest CIDR through host interface

```bash
# Host communication interface for macvlan guests in 192.0.2.192/27 on <parent>
sudo ip link add <host-mv> link <parent> type macvlan mode bridge
sudo ip addr add 192.0.2.223/32 dev <host-mv>
sudo ip link set <host-mv> up
sudo ip route add 192.0.2.192/27 dev <host-mv>
```

## [02]-[VIRTUAL_NICS]

Virtual NIC architecture determines per-packet VM-exit overhead, multi-core scaling, and latency jitter:

| [INDEX] | [NIC_MODEL]                | [DATAPATH]                           | [BANDWIDTH]         | [FIT]                                    |
| :-----: | :------------------------- | :----------------------------------- | :------------------ | :--------------------------------------- |
|  [01]   | `virtio-net` + `vhost_net` | Paravirtual kernel rings, multiqueue | 10–40 Gbps virtual  | Linux, BSD, and VirtIO Windows guests    |
|  [02]   | SR-IOV VF (`vfio-pci`)     | Hardware NIC virtual function DMA    | Near line rate      | Shared 10G/25G hosts, low-jitter guests  |
|  [03]   | PCIe NIC passthrough       | Dedicated physical NIC via IOMMU     | Bare-metal hardware | Virtualized OPNsense and OpenWrt routers |
|  [04]   | `e1000` / `e1000e` / `rtl` | Emulated MMIO register traps         | CPU-bound ceiling   | Bootstrap installs lacking VirtIO driver |

Emulated `e1000`, `e1000e`, and `rtl8139` adapters trap MMIO registers per packet, burn host CPU on VM exits, and cap throughput; attach `virtio-net` or passthrough on production guests.

`virtio-net` multiqueue scales packet processing across vCPUs when host TAP, hypervisor vectors, and guest channels align:
- Host kernel path -> enable `vhost_net` (`vhost=on`) to process rings inside host kernel without QEMU userspace packet copies
- Queue and vector math -> match `queues=N` to guest vCPUs (up to `8` per multiqueue TAP, total host MSI-X `< 200`) with `vectors=2*N+2`
- Guest activation -> Linux guests boot at `Combined: 1` until `ethtool -L <if> combined <N>` activates all `N` queues (read via `ethtool -l <if>`)
- Offloads -> keep `csum`, `gso`, `tso4`, and `tso6` enabled on host-to-guest endpoints to reach 10–40 Gbps virtual line rate
- XDP and router guests -> disable `guest_tso4`, `guest_tso6`, `guest_ecn`, and `guest_ufo` on XDP (`2 * vCPUs` queues) and FreeBSD/OPNsense NICs
- Small-frame check -> benchmark small-packet TCP egress (`< 1500B`) after enabling multiqueue, as queue hopping can lower single-flow TX rate

```bash
# Multiqueue TAP + QEMU/KVM virtio-net (4 queues -> vectors = 2*4 + 2 = 10)
sudo ip tuntap add mode tap multi_queue name <tap>
qemu-system-x86_64 ... \
  -netdev tap,id=net0,ifname=<tap>,script=no,downscript=no,vhost=on,queues=4 \
  -device virtio-net-pci,netdev=net0,mq=on,vectors=10

# Proxmox VE multiqueue virtio NIC and Linux guest activation
qm set <vmid> --net0 virtio,bridge=vmbr0,queues=4
sudo ethtool -L <if> combined 4 && ethtool -l <if>
```

Use `references/tuning.md` for router NIC offload tradeoffs under software SQM shaping.

SR-IOV Virtual Functions and full PCIe passthrough bypass host software bridges and `vhost_net` scheduling:
- Host prerequisites -> enable VT-d or AMD-Vi with Interrupt Remapping, boot with `intel_iommu=on iommu=pt` or `amd_iommu=on iommu=pt`, use `q35`
- IOMMU isolation -> confirm each passed-through PCIe device sits in a dedicated IOMMU group before binding to `vfio-pci`
- VF lifecycle -> read `sriov_totalvfs`, write count to `sriov_numvfs`, pin MAC and VLAN per VF before VM start, and persist via `udev` or `networkd`
- Router VF flags -> keep `spoofchk on` for tenant guests; set `spoofchk off` and `trust on` when a router VM trunks VLANs or bonds VFs
- Passthrough exclusivity -> attach bound PCI addresses via `qm set <vmid> --hostpci0 <bdf>,pcie=1` or libvirt `hostdev`; never share a PF with host

```bash
# Provision 4 SR-IOV VFs on <pf> and pin MAC, VLAN, and spoof policy on VF 0
cat /sys/class/net/<pf>/device/sriov_totalvfs
echo 4 | sudo tee /sys/class/net/<pf>/device/sriov_numvfs
sudo ip link set <pf> vf 0 mac <mac> vlan <vid> spoofchk on
ip -j link show dev <pf> | jq '.[0].vfinfo_list'
```

## [03]-[MACOS_RUNTIMES]

Apple `Virtualization.framework` and `vmnet` govern native macOS VM datapaths, offloads, and `bridge100` NAT state:
- `VZNATNetworkDeviceAttachment` -> backs `VMNET_SHARED_MODE` on `bridge100` (`192.168.64.1/24` default) with DHCP, IPv4 NAT, DNS, and ULA NAT66
- `VZBridgedNetworkDeviceAttachment` -> backs `VMNET_BRIDGED_MODE` onto a `VZBridgedNetworkInterface` and requires `com.apple.vm.networking`
- `VZFileHandleNetworkDeviceAttachment` -> passes raw L2 frames over a datagram socket (`SO_RCVBUF >= 2x SO_SNDBUF`, `4x` optimal, MTU 1500–65535)
- `VZVmnetNetworkDeviceAttachment` -> attaches same-process VMs to one `vmnet_network_ref` via `vmnet_network_configuration_create` (macOS 26+)
- `vmnet` offloads -> `vmnet_enable_tso_key`, `vmnet_enable_checksum_offload_key`, and `vmnet_enable_virtio_header_key` (12B `virtio_net_hdr`)
- `vmnet` isolation -> `vmnet_enable_isolation_key` blocks guest-to-guest traffic; `vmnet_nat66_prefix_key` sets Shared-mode ULA `/64`
- `com.apple.vmnet.plist` -> root-owned (`0640`) plist holds `Shared_Net_Address`, `Shared_Net_Mask`, `NAT66_Prefix`, and `MAC_ARRAY` state
- Subnet reset trap -> macOS DHCP reads `/var/db/dhcpd_leases` on VM start and rewrites `Shared_Net_Address`; clear stale leases when renumbering

```bash
# Read-only macOS vmnet and Parallels Desktop network inspection
ifconfig bridge100
sudo -n plutil -p /Library/Preferences/SystemConfiguration/com.apple.vmnet.plist
prlctl list -a -j
prlctl list --info -j <vm>
prlsrvctl net list -j
prlsrvctl net info <vnetwork_id>
```

Parallels Desktop splits VM and virtual network commands across `prlctl` and `prlsrvctl` (`prlctl` has no `net` subcommand):
- Adapter tuning -> set `--adapter-type virtio` via `prlctl set <vm> --device-set net0 --type shared|bridged|host-only --adapter-type virtio`
- Bridged binding -> bind `--iface <wired-if>` (or `default`) on wired Ethernet; run Wi-Fi VMs in Shared NAT to avoid 802.11 bridging breaks
- Shared NAT forwards -> manage rules with `prlsrvctl net set <vnetwork_id> --nat-tcp-add <rule>,<src>,<dst>,<dst_port>` and `--nat-tcp-del <rule>`

The managed Mac uses the nix-darwin Linux builder for both Nix and Docker. The default Docker socket boots the guest on demand. Testcontainers reaches published ports at `TESTCONTAINERS_HOST_OVERRIDE`. The local Traefik stack binds to guest loopback, with launchd forwarding Mac loopback ports 80 and 443 over SSH.

Use `docker --context <host> ps` or `docker -H ssh://<host> ps` from a peer. A bind mount resolves on the engine host. The Mac shares its Developer directory with its builder at the same absolute path. See [fleet access](tailscale.md#04-fleet_access) for remote shells.

Other macOS container runtimes have different routing and port forwarding models.

| [INDEX] | [RUNTIME]             | [DATAPATH]                       | [ROUTING]                           | [IPV6_AND_DNS]                      |
| :-----: | :-------------------- | :------------------------------- | :---------------------------------- | :---------------------------------- |
|  [01]   | OrbStack              | Custom VZ (`virtio-net`/`vsock`) | Direct container IP, `*.orb.local`  | Native IPv6, ICMP, VPN/split DNS    |
|  [02]   | Lima (`vz` + `vzNAT`) | `VZNATNetworkDeviceAttachment`   | Direct VM IP (59–130 Gbps)          | Host NAT/ULA, `user-v2` VM-to-VM    |
|  [03]   | Colima (`vz`)         | Lima (`--network-address`)       | VM IP (`--network-preferred-route`) | `--dns`, `--dns-host`, `ssh`/`grpc` |
|  [04]   | Docker Desktop        | `VZFileHandle` + `gvproxy`       | Localhost proxy (`192.168.5.15`)    | Rootless VPN-safe, IPv6/CPU limits  |

Container runtime tuning rules on macOS:
- Direct routing -> Lima `vzNAT` reaches `59–130 Gbps` host-to-guest against `4–7 Gbps` over SSH, gRPC, or `vsock` localhost port forwarders
- Runtime selection -> use OrbStack direct IPs/`*.orb.local`, `limactl start --network vzNAT`, or `colima start --network-address` for bulk loads
- Userspace `gvproxy` -> run `user-v2` (`gvproxy`) when strict VPN routes conflict with `bridge100` or rootless hosts omit `socket_vmnet`
- IPv6 and DNS traps -> userspace proxies drop IPv6 or cache DNS across VPN toggles; test guest `curl -6`, host `curl-impersonate -6`, and `q`

## [04]-[CONTAINERS_AND_FIREWALLS]

On the managed servers Docker sends DNS to Quad100 first and searches the MagicDNS suffix. Published ports answer on the tailnet. A separate nftables forward chain drops new DNAT connections from the public uplink before Docker accepts them. Bind a private development endpoint explicitly to loopback when only local clients need it. The local web proxy uses loopback so the uplink proxy and Tailscale Serve can keep their own listeners.

Host-side Linux namespace and bridge commands inspect live container networks without entering container shells or needing tools inside distroless images:

```bash
# Inspect live sockets, addresses, and routes inside container <id> from host
pid=${ docker inspect -f '{{.State.Pid}}' <container>;}
sudo -n nsenter -t "${pid}" -n ss -tulnp
sudo -n nsenter -t "${pid}" -n ip -j addr show
sudo -n nsenter -t "${pid}" -n ip -j route show

# Named netns, host veth pairs, bridge VLAN tables, and forwarding database
ip -j netns list
sudo -n ip netns exec <ns> ss -tulnp
ip -j link show type veth
bridge -j vlan show
bridge -j fdb show
```

- Namespace paths -> `ip netns` sees binds under `/var/run/netns/` alone; container runtimes hold `/proc/<pid>/ns/net`, read via `nsenter -t <pid> -n`
- `veth` correlation -> `ip -j link show type veth` prints host `veth*` `link_index` matching container `eth0` `ifindex` for drop and bridge tracing

Docker and Podman port publishing modifies host Netfilter paths ahead of host `INPUT` firewalls:
- UFW and `INPUT` bypass -> `docker run -p 8080:80` binds `0.0.0.0`, inserts `nat` `PREROUTING` DNAT and `FORWARD` accepts, and bypasses UFW
- Safe port binds -> bind local services to loopback or overlay IPs (`-p 127.0.0.1:8080:80` or `-p <tailnet-ip>:8080:80`)
- Daemon default bind -> set `"com.docker.network.bridge.host_binding_ipv4": "127.0.0.1"` in `/etc/docker/daemon.json` `default-network-opts`
- `DOCKER-USER` chain -> filter new ingress (`iptables -I DOCKER-USER -i <if> -m conntrack --ctstate NEW ! -s <cidr> -j DROP`) before Docker chains
- Disabled iptables trap -> setting `"iptables": false` breaks container masquerading and exposes bridge subnets directly to LAN peers
- Docker gateway modes -> Docker 28+ default `nat` drops direct-routed packets in `raw` `PREROUTING` ahead of `DOCKER-USER`
- Routed and isolated modes -> set `gateway_mode_ipv6=routed` for native routed IPv6 containers, and `isolated` with `--internal` to omit bridge IPs
- Docker 29+ `nftables` -> `"firewall-backend": "nftables"` owns `ip`/`ip6 docker-bridges` (no Swarm), omits `DOCKER-USER`, leaves `ip_forward` off
- Native `nftables` hooks -> move `DOCKER-USER` filtering into host `table inet` forward chains without wiping `docker-bridges` on table reload
- Unmanaged drivers -> Docker creates zero firewall rules for `host`, `macvlan`, and `ipvlan`; enforce policy in host `INPUT` or upstream routers

Use `references/lan.md` for host socket and firewall audits, and use `references/edge-and-vps.md` for VPS `nftables` ingress and forward hardening.

Rootless Podman replaces `slirp4netns` with `pasta` (from `passt`) as its default user-mode network transport:
- `pasta` mechanics -> copies host addresses and routes into the container namespace, splices loopback TCP directly, and preserves real source IPs
- Source IP comparison -> `rootlesskit` port forwarding rewrites inbound source IPs to `10.0.2.100`, where `pasta` preserves remote client addresses
- Concurrency ceiling -> `pasta` beats `slirp4netns` at `<= 8` flows while staying single-threaded; high-rate apps use socket activation or `netavark`
- `pasta` flags -> pass `--network=pasta:-T,none,-U,none` to disable automatic host-port forwarding; custom rootless networks route through `netavark`

Kubernetes container DNS `conntrack` races and eBPF CNI datapaths eliminate Netfilter bottlenecks at scale:
- 5 s UDP DNS race -> parallel `A`/`AAAA` queries on one socket collide in `nf_nat`, increment `conntrack -S` `insert_failed`, and stall glibc 5 s
- DNS race fixes -> lower `ndots` (`1`–`2`), set `single-request-reopen` (glibc alone, musl ignores it), run NodeLocal DNSCache, or use Cilium eBPF
- Cilium eBPF datapath -> `kubeProxyReplacement=true` and eBPF Host Routing bypass host Netfilter and support BBR Bandwidth Manager and BIG TCP
- Native routing and DSR -> pair Cilium Native Routing with Maglev DSR and `CiliumBGPClusterConfig` to preserve external client source IPs
- `netkit` over `veth` -> Linux 6.8+ `netkit` removes extra softirq hops (keep `veth` on Kata), verified via `cilium status` (`Host Routing: BPF`)
- Cilium drop tracing -> read live eBPF verdicts with `cilium-dbg monitor --type drop` and `hubble observe --verdict DROPPED`

## [05]-[NESTED_MTU]

Layered tunnels, overlays, and container bridges shrink inner payload budgets at every encapsulation boundary:

| [INDEX] | [STACK_LAYER]            | [OVERHEAD]            | [INNER_MTU]       | [NOTES]                                       |
| :-----: | :----------------------- | :-------------------- | :---------------- | :-------------------------------------------- |
|  [01]   | Physical Ethernet        | 0B L3 (18B L2)        | 1500              | Standard L3 floor (`9000` on storage VLANs)   |
|  [02]   | 802.1Q VLAN / QinQ       | 4B / 8B L2            | 1500 (1496/1492)  | Keeps 1500 on 1522B NICs, drops on 1518B path |
|  [03]   | PPPoE WAN                | 8B (6B PPPoE, 2B PPP) | 1492              | DSL and fiber ISP encapsulations              |
|  [04]   | WireGuard (IPv4 / IPv6)  | 60B / 80B             | 1440 / 1420       | 20/40B IP, 8B UDP, 32B WG header and AEAD tag |
|  [05]   | Tailscale (`tailscale0`) | Fixed tunnel floor    | 1280              | IPv6 minimum floor across worst-case WANs     |
|  [06]   | VXLAN (IPv4 / IPv6)      | 50B / 70B             | 1450 / 1430       | 20/40B IP, 8B UDP, 8B VXLAN, 14B inner L2     |
|  [07]   | Geneve (IPv4 / IPv6)     | 50B+ / 70B+           | 1442 / 1422 (OVN) | VXLAN base with variable TLV options (`+8B`)  |
|  [08]   | VXLAN over WireGuard     | 110B (v4) / 150B (v6) | 1390 / 1350       | Cilium or Calico VXLAN with WG on 1500 link   |
|  [09]   | VXLAN over Tailscale     | 50B inside 1280       | 1230 (IPv4 only)  | Below 1280 IPv6 floor, breaks inner IPv6      |

Mismatched container or VM bridge MTUs over `1280` Tailscale, WireGuard, or VXLAN links stall TLS handshakes right after `ClientHello`:
- Silent TLS stall -> `1500` bridges advertise `1460`/`1440` MSS; small SYN and `ClientHello` pass while full-MSS `ServerHello` or PQ certs vanish
- Double-tunnel fragmentation -> Tailscale (`1340B` v4 / `1360B` v6 UDP) inside a smaller pod CNI route fragments every packet (`IpFragOKs`)
- IPv6 minimum floor -> `1230` sits below RFC 8200 `1280` IPv6 minimum MTU and breaks inner IPv6; route natively over `tailscale0` without VXLAN
- Budget invariant -> keep `inner_mtu + tunnel_overhead <= underlay_route_mtu` across every nested overlay and host tunnel boundary
- MicroVM CNI trap -> Cilium lowers pod route MTU while leaving `eth0` device MTU at `1500`; Kata VM guests copying device MTU mismatch route MTU

Align bridge, CNI, and forward-chain MSS settings across every container network:
- Docker `daemon.json` trap -> top-level `"mtu"` updates `docker0` alone; add `"default-network-opts"` for Compose and custom bridges, then recreate
- Podman and CNI -> pass `--opt mtu=<n>` to `podman network create`; set explicit `MTU` in Cilium, Calico, or Flannel ConfigMaps over tunnels
- Live verification -> inspect `nsenter -t <pid> -n ip -j link show eth0` and `ip route get <dst>`, then read wire SYN MSS via `tshark`

```json
{
  "mtu": 1280,
  "default-network-opts": {
    "bridge": {
      "com.docker.network.driver.mtu": "1280",
      "com.docker.network.bridge.host_binding_ipv4": "127.0.0.1"
    }
  }
}
```

Use `references/tuning.md` for PMTUD bisect probes and router MSS clamping, `references/tailscale.md` for `tailscale0` MSS and UDP GRO, and `references/capture.md` for SYN MSS dissection.
