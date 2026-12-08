#!/usr/bin/env swift

import CoreWLAN
import Foundation
import SystemConfiguration

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol CoreWLANRadioTelemetry {
    @objc optional var mcsIndex: UInt { get }
    @objc optional var numberOfSpatialStreams: UInt { get }
    @objc optional var maxNSSSupportedForAP: Int { get }
    @objc optional var maximumLinkSpeed: UInt { get }
    @objc optional var powerSaveModeEnabled: Bool { get }
}

private typealias Observation = (network: CWNetwork, channel: ChannelInfo)

private enum Band: String, Comparable, Encodable, Hashable, Sendable {
    case ghz24 = "2.4GHz"
    case ghz5 = "5GHz"
    case ghz6 = "6GHz"
    case unknown

    init(cwBand: CWChannelBand) {
        switch cwBand {
            case .band2GHz: self = .ghz24
            case .band5GHz: self = .ghz5
            case .band6GHz: self = .ghz6
            default: self = .unknown
        }
    }

    private var sortRank: Int {
        switch self {
            case .ghz24: 0
            case .ghz5: 1
            case .ghz6: 2
            case .unknown: 3
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortRank < rhs.sortRank
    }

    func span(number: Int, widthMHz: Int) -> ClosedRange<Int>? {
        switch (self, widthMHz) {
            case (.ghz24, 20) where (1...14).contains(number):
                return max(1, number - 2)...min(14, number + 2)
            case (.ghz24, 40) where (1...4).contains(number):
                return max(1, number - 2)...min(14, number + 6)
            case (.ghz24, 40) where (10...14).contains(number):
                return max(1, number - 6)...min(14, number + 2)
            case (.ghz24, 40):
                return nil
            case (.ghz5, 20) where number > 0:
                return number...number
            case (.ghz5, let width):
                return fiveGhzBlocks[width]?.first { range in range.contains(number) }
            case (.ghz6, 20) where number >= 1:
                return number...number
            case (.ghz6, let width) where width >= 40 && number >= 1:
                let step = width / 5
                let base = ((number - 1) / step) * step + 1
                return base...(base + step - 4)
            default:
                return nil
        }
    }
}

private enum InterfaceMode: String, Encodable, Sendable {
    case inactive = "none"
    case station
    case ibss
    case hostAP
    case unknown

    init(cwMode: CWInterfaceMode) {
        switch cwMode {
            case .none: self = .inactive
            case .station: self = .station
            case .IBSS: self = .ibss
            case .hostAP: self = .hostAP
            default: self = .unknown
        }
    }
}

private enum PhyMode: String, Encodable, Sendable {
    case inactive = "none"
    case mode11a = "802.11a"
    case mode11b = "802.11b"
    case mode11g = "802.11g"
    case mode11n = "802.11n"
    case mode11ac = "802.11ac"
    case mode11ax = "802.11ax"
    case mode11be = "802.11be"
    case unknown

    private static let orderedBySpeed: [CWPHYMode] = [.mode11be, .mode11ax, .mode11ac, .mode11n, .mode11g, .mode11a, .mode11b]

    init(cwMode: CWPHYMode) {
        switch cwMode {
            case .modeNone: self = .inactive
            case .mode11a: self = .mode11a
            case .mode11b: self = .mode11b
            case .mode11g: self = .mode11g
            case .mode11n: self = .mode11n
            case .mode11ac: self = .mode11ac
            case .mode11ax: self = .mode11ax
            case .mode11be: self = .mode11be
            default: self = .unknown
        }
    }

    init(network: CWNetwork) {
        self = Self.orderedBySpeed.first(where: network.supportsPHYMode).map(Self.init(cwMode:)) ?? .unknown
    }
}

private enum SecurityKind: String, Encodable, Sendable {
    case open = "none"
    case wep
    case wpaPersonal
    case wpaPersonalMixed
    case wpa2Personal
    case personal
    case dynamicWEP
    case wpaEnterprise
    case wpaEnterpriseMixed
    case wpa2Enterprise
    case enterprise
    case wpa3Personal
    case wpa3Enterprise
    case wpa3Transition
    case owe
    case oweTransition
    case unknown

    private static let atomicByStrength: [CWSecurity] = [.wpa3Enterprise, .wpa3Personal, .OWE, .wpa2Enterprise, .wpa2Personal, .wpaEnterprise, .wpaPersonal, .dynamicWEP, .WEP, .none]

    init(cwSecurity: CWSecurity) {
        switch cwSecurity {
            case .none: self = .open
            case .WEP: self = .wep
            case .wpaPersonal: self = .wpaPersonal
            case .wpaPersonalMixed: self = .wpaPersonalMixed
            case .wpa2Personal: self = .wpa2Personal
            case .personal: self = .personal
            case .dynamicWEP: self = .dynamicWEP
            case .wpaEnterprise: self = .wpaEnterprise
            case .wpaEnterpriseMixed: self = .wpaEnterpriseMixed
            case .wpa2Enterprise: self = .wpa2Enterprise
            case .enterprise: self = .enterprise
            case .wpa3Personal: self = .wpa3Personal
            case .wpa3Enterprise: self = .wpa3Enterprise
            case .wpa3Transition: self = .wpa3Transition
            case .OWE: self = .owe
            case .oweTransition: self = .oweTransition
            default: self = .unknown
        }
    }

    init(network: CWNetwork) {
        self = Self.atomicByStrength.first(where: network.supportsSecurity).map(Self.init(cwSecurity:)) ?? .unknown
    }
}

private enum SsidSource: String, Encodable, Sendable {
    case direct
    case scanMatch
    case cacheMatch
    case unavailable
}

private enum ScanMode: String, Encodable, Sendable {
    case active
    case cached
    case skipped = "none"
}

private enum OverlapSeverity: String, Comparable, Encodable, Sendable {
    case clear = "none"
    case low
    case moderate
    case high
    case severe

    private var sortRank: Int {
        switch self {
            case .clear: 0
            case .low: 1
            case .moderate: 2
            case .high: 3
            case .severe: 4
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortRank < rhs.sortRank
    }

    static func evaluate(rssis: [Int]) -> (count: Int, strongest: Int?, aggregate: Int?, severity: Self) {
        guard let strongest = rssis.max() else { return (0, nil, nil, .clear) }
        let aggregate = Int((10.0 * log10(rssis.reduce(0.0) { total, rssi in total + pow(10.0, Double(rssi) / 10.0) })).rounded())
        let severity: Self =
            switch (strongest, aggregate) {
                case ((-62)..., _), (_, (-58)...): .severe
                case ((-72)..., _), (_, (-72)...): .high
                case ((-82)..., _), (_, (-82)...): .moderate
                default: .low
            }
        return (rssis.count, strongest, aggregate, severity)
    }
}

private enum Command: Sendable {
    case help
    case report(scanMode: ScanMode, interfaceName: String?)
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let fiveGhzBlocks: [Int: [ClosedRange<Int>]] = [
    160: [36...64, 100...128, 149...177],
    80: [36...48, 52...64, 100...112, 116...128, 132...144, 149...161, 165...177],
    40: [36...40, 44...48, 52...56, 60...64, 100...104, 108...112, 116...120, 124...128, 132...136, 140...144, 149...153, 157...161, 165...169, 173...177],
]

private let dfsRange: ClosedRange<Int> = 52...144

private let usageText = """
    Usage: wifi.swift [--no-scan | --cached] [--interface <name>] [--help]

    Options:
      --no-scan             Radio and coexistence state alone, no spectrum (SSID resolved from scan cache)
      --cached              Spectrum from the CoreWLAN scan cache, no off-channel scan
      -i, --interface NAME  Wi-Fi interface to read (default: primary Wi-Fi interface)
      -h, --help            Show this usage text
    """

// --- [MODELS] --------------------------------------------------------------------------

private struct ChannelInfo: Encodable, Hashable, Sendable {
    let band: Band
    let number: Int
    let widthMHz: Int
    let spanLow: Int?
    let spanHigh: Int?
    let dfs: Bool

    var span: ClosedRange<Int>? {
        spanLow.flatMap { low in spanHigh.map { high in low...high } }
    }

    func overlaps(_ other: Self) -> Bool {
        guard band == other.band else { return false }
        if let lhs = span, let rhs = other.span {
            return lhs.overlaps(rhs)
        }
        return number == other.number
    }

    static func widthMHz(of width: CWChannelWidth) -> Int {
        switch width {
            case .width20MHz: 20
            case .width40MHz: 40
            case .width80MHz: 80
            case .width160MHz: 160
            default: 0
        }
    }
}

extension ChannelInfo {
    init(band: Band, number: Int, widthMHz: Int) {
        let range = band.span(number: number, widthMHz: widthMHz)
        let isDfs = band == .ghz5 && (range?.overlaps(dfsRange) ?? dfsRange.contains(number))
        self.init(band: band, number: number, widthMHz: widthMHz, spanLow: range?.lowerBound, spanHigh: range?.upperBound, dfs: isDfs)
    }

    init(cwChannel: CWChannel) {
        self.init(band: Band(cwBand: cwChannel.channelBand), number: cwChannel.channelNumber, widthMHz: Self.widthMHz(of: cwChannel.channelWidth))
    }
}

private struct Association: Sendable {
    let channel: ChannelInfo
    let rssi: Int?
    let ssid: String?
    let security: CWSecurity
    let phyMode: CWPHYMode
}

private struct CurrentInterface: Encodable, Sendable {
    let name: String
    let powerOn: Bool
    let serviceActive: Bool
    let mode: InterfaceMode
    let ssid: String?
    let ssidSource: SsidSource
    let ssidRedacted: Bool
    let bssid: String?
    let hardwareAddress: String?
    let countryCode: String?
    let rssi: Int?
    let noise: Int?
    let snr: Int?
    let txRateMbps: Double?
    let maxLinkSpeedMbps: Int?
    let phyMode: PhyMode
    let security: SecurityKind
    let mcsIndex: Int?
    let nss: Int?
    let apMaxNss: Int?
    let powerSave: Bool?
    let supports6GHz: Bool
    let channel: ChannelInfo?
}

private struct CoexistenceState: Encodable, Sendable {
    let airDropMode: String?
    let awdlRealTimeMode: Bool?
    let airPlayActive: Bool?
    let bluetoothAudioInUse: Bool?
    let bluetoothPaging: Bool?
    let ccaDesenseUsbPresence: Bool?
}

private struct ScannedNetwork: Encodable, Sendable {
    let ssid: String?
    let channel: ChannelInfo
    let rssi: Int
    let noise: Int?
    let phyMode: PhyMode
    let security: SecurityKind
    let matchesCurrent: Bool
    let ownNetwork: Bool
    let overlapsCurrent: Bool
    let coPrimaryCurrent: Bool
}

private struct ChannelCandidate: Encodable, Sendable {
    let channel: ChannelInfo
    let overlappingCount: Int
    let strongestOverlapRssi: Int?
    let aggregateOverlapRssi: Int?
    let severity: OverlapSeverity
}

private struct ChannelRecommendations: Encodable, Sendable {
    let ghz24Width20: ChannelCandidate?
    let ghz5NonDfsWidth80: ChannelCandidate?
    let ghz5DfsWidth80: ChannelCandidate?
    let ghz5NonDfsWidth160: ChannelCandidate?
    let ghz5DfsWidth160: ChannelCandidate?
    let ghz6Width160: ChannelCandidate?
}

private struct SpectrumSummary: Encodable, Sendable {
    let scanCount: Int
    let overlappingCount: Int
    let coPrimaryCount: Int
    let strongestOverlapRssi: Int?
    let aggregateOverlapRssi: Int?
    let overlapSeverity: OverlapSeverity
    let recommendations: ChannelRecommendations
    let candidates: [ChannelCandidate]
    let networks: [ScannedNetwork]
}

private struct WifiReport: Encodable, Sendable {
    let scanMode: ScanMode
    let current: CurrentInterface
    let coexistence: CoexistenceState
    let spectrum: SpectrumSummary?
}

// --- [ERRORS] --------------------------------------------------------------------------

private struct WifiFailure: LocalizedError, Sendable {
    enum Reason: Sendable {
        case unknownOption(String)
        case missingValue(String)
        case conflictingOptions(String, String)
        case noInterface(available: [String])
        case interfaceNotFound(available: [String])
        case scanFailed(NSError)
        case encodingFailed(NSError)
    }

    let subject: String
    let reason: Reason

    var exitCode: Int32 {
        switch reason {
            case .unknownOption, .missingValue, .conflictingOptions: 2
            case .noInterface, .interfaceNotFound, .scanFailed, .encodingFailed: 1
        }
    }

    var errorDescription: String? {
        let held: Mirror.Child? = Mirror(reflecting: reason).children.first
        let label: String = held?.label ?? String(describing: reason)
        let words: String = label.map { character in character.isUppercase ? " " + character.lowercased() : String(character) }.joined()
        let payload: Mirror? = held.map { child in Mirror(reflecting: child.value) }
        let values: [Any] =
            switch (held, payload?.displayStyle) {
                case (_, .tuple): payload?.children.map(\.value) ?? []
                case (let child?, _): [child.value]
                case (nil, _): []
            }
        let facts: [String] = values.map { value in
            switch value {
                case let error as NSError: error.localizedDescription
                case let names as [String]: names.joined(separator: ", ")
                default: String(describing: value)
            }
        }
        return ([subject, words] + facts).filter { text in !text.isEmpty }.joined(separator: " ")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func readCoexistence(interfaceName: String) -> CoexistenceState {
    let store = SCDynamicStoreCreate(nil, "wifi.swift" as CFString, nil, nil)
    let airPort: (String) -> [String: Any]? = { name in
        store.flatMap { active in
            SCDynamicStoreCopyValue(active, SCDynamicStoreKeyCreateNetworkInterfaceEntity(nil, kSCDynamicStoreDomainState, name as CFString, kSCEntNetAirPort)) as? [String: Any]
        }
    }
    let station = airPort(interfaceName)
    let awdl = airPort("awdl0")
    return CoexistenceState(
        airDropMode: UserDefaults(suiteName: "com.apple.sharingd")?.string(forKey: "DiscoverableMode"),
        awdlRealTimeMode: (awdl?["AWDLRealTimeMode"] as? Bool) ?? (station?["AWDLRealTimeMode"] as? Bool),
        airPlayActive: (station?["AirPlay"] as? Bool) ?? (awdl?["AirPlay"] as? Bool),
        bluetoothAudioInUse: station?["BluetoothAudioInUse"] as? Bool,
        bluetoothPaging: (station?["BluetoothPagingInProgress "] as? Bool) ?? (station?["BluetoothPagingInProgress"] as? Bool),
        ccaDesenseUsbPresence: station?["SmartCCADesenseUSBPresence"] as? Bool,
    )
}

private func observe(_ networks: some Sequence<CWNetwork>) -> [Observation] {
    networks
        .sorted { lhs, rhs in lhs.rssiValue > rhs.rssiValue }
        .compactMap { network in network.wlanChannel.map { channel in (network, ChannelInfo(cwChannel: channel)) } }
}

private func deduplicate(_ observations: [Observation]) -> [Observation] {
    let named = observations.filter { entry in entry.network.ssid?.isEmpty == false }
    return Dictionary(grouping: named) { entry in entry.channel }
        .values
        .flatMap { group in
            Dictionary(group.map { entry in (entry.network.ssid ?? "", entry) }) { lhs, rhs in
                (lhs.network.noiseMeasurement != 0 ? 1 : 0, lhs.network.rssiValue) >= (rhs.network.noiseMeasurement != 0 ? 1 : 0, rhs.network.rssiValue) ? lhs : rhs
            }
            .values
        }
        .sorted { lhs, rhs in lhs.network.rssiValue > rhs.network.rssiValue }
}

private func matchCurrent(in observations: [Observation], association: Association) -> Int? {
    let sameChannel = observations.indices.filter { index in observations[index].channel == association.channel }
    if let ssid = association.ssid {
        return sameChannel.first { index in observations[index].network.ssid == ssid }
    }
    let rank: (Int) -> (Int, Int, Int) = { index in
        let network = observations[index].network
        return (network.ssid?.isEmpty == false ? 0 : 1, network.noiseMeasurement != 0 ? 0 : 1, association.rssi.map { rssi in abs(network.rssiValue - rssi) } ?? 0)
    }
    return
        sameChannel
        .filter { index in association.rssi.map { rssi in abs(observations[index].network.rssiValue - rssi) <= 15 } ?? true }
        .filter { index in association.security == .unknown || observations[index].network.supportsSecurity(association.security) }
        .filter { index in association.phyMode == .modeNone || observations[index].network.supportsPHYMode(association.phyMode) }
        .min { lhs, rhs in rank(lhs) < rank(rhs) }
}

private func candidateBlocks(interferers: [ScannedNetwork], supported: Set<ChannelInfo>) -> [ChannelCandidate] {
    let blocks: [ChannelInfo] =
        [1, 6, 11].map { number in ChannelInfo(band: .ghz24, number: number, widthMHz: 20) }
        + [80, 160].flatMap { width in (fiveGhzBlocks[width] ?? []).map { block in ChannelInfo(band: .ghz5, number: block.lowerBound, widthMHz: width) } }
        + stride(from: 5, through: 197, by: 32).map { number in ChannelInfo(band: .ghz6, number: number, widthMHz: 160) }
    return
        blocks
        .filter(supported.contains)
        .map { block in
            let metrics = OverlapSeverity.evaluate(
                rssis: interferers.filter { network in network.channel.overlaps(block) }.map(\.rssi)
            )
            return ChannelCandidate(
                channel: block,
                overlappingCount: metrics.count,
                strongestOverlapRssi: metrics.strongest,
                aggregateOverlapRssi: metrics.aggregate,
                severity: metrics.severity,
            )
        }
        .sorted { lhs, rhs in
            let left = (lhs.channel.band, lhs.severity, lhs.aggregateOverlapRssi ?? Int.min, lhs.overlappingCount, lhs.channel.dfs ? 1 : 0, -lhs.channel.widthMHz)
            let right = (rhs.channel.band, rhs.severity, rhs.aggregateOverlapRssi ?? Int.min, rhs.overlappingCount, rhs.channel.dfs ? 1 : 0, -rhs.channel.widthMHz)
            return left != right ? left < right : lhs.channel.number < rhs.channel.number
        }
}

private func buildSpectrum(observations: [Observation], matched: Int?, ownSsid: String?, current: ChannelInfo?, supported: Set<ChannelInfo>) -> SpectrumSummary {
    let networks: [ScannedNetwork] = observations.enumerated().map { index, entry in
        let matches = index == matched
        let own = matches || (ownSsid != nil && entry.network.ssid == ownSsid)
        let overlaps = !own && current.map { channel in channel.overlaps(entry.channel) } == true
        return ScannedNetwork(
            ssid: entry.network.ssid,
            channel: entry.channel,
            rssi: entry.network.rssiValue,
            noise: entry.network.noiseMeasurement != 0 ? entry.network.noiseMeasurement : nil,
            phyMode: PhyMode(network: entry.network),
            security: SecurityKind(network: entry.network),
            matchesCurrent: matches,
            ownNetwork: own,
            overlapsCurrent: overlaps,
            coPrimaryCurrent: overlaps && current?.number == entry.channel.number,
        )
    }
    let overlap = OverlapSeverity.evaluate(rssis: networks.filter(\.overlapsCurrent).map(\.rssi))
    let candidates = candidateBlocks(interferers: networks.filter { network in !network.ownNetwork }, supported: supported)
    let best: (Band, Int, Bool?) -> ChannelCandidate? = { band, width, dfs in
        candidates.first { item in item.channel.band == band && item.channel.widthMHz == width && (dfs == nil || item.channel.dfs == dfs) }
    }
    return SpectrumSummary(
        scanCount: networks.count,
        overlappingCount: overlap.count,
        coPrimaryCount: networks.count(where: \.coPrimaryCurrent),
        strongestOverlapRssi: overlap.strongest,
        aggregateOverlapRssi: overlap.aggregate,
        overlapSeverity: overlap.severity,
        recommendations: ChannelRecommendations(
            ghz24Width20: best(.ghz24, 20, nil),
            ghz5NonDfsWidth80: best(.ghz5, 80, false),
            ghz5DfsWidth80: best(.ghz5, 80, true),
            ghz5NonDfsWidth160: best(.ghz5, 160, false),
            ghz5DfsWidth160: best(.ghz5, 160, true),
            ghz6Width160: best(.ghz6, 160, nil),
        ),
        candidates: candidates,
        networks: networks,
    )
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private func parseCommand(_ arguments: ArraySlice<String>) throws(WifiFailure) -> Command {
    var scanMode: ScanMode = .active
    var scanFlag: String?
    var interfaceName: String?
    var index = arguments.startIndex
    while index < arguments.endIndex {
        let arg = arguments[index]
        switch arg {
            case "-h", "--help":
                return .help
            case "--no-scan", "--cached":
                if let existing = scanFlag, existing != arg {
                    throw WifiFailure(subject: "wifi.swift", reason: .conflictingOptions(existing, arg))
                }
                scanFlag = arg
                scanMode = arg == "--no-scan" ? .skipped : .cached
            case "-i", "--interface":
                let next = arguments.index(after: index)
                guard next < arguments.endIndex, !arguments[next].hasPrefix("-") else {
                    throw WifiFailure(subject: "wifi.swift", reason: .missingValue(arg))
                }
                interfaceName = arguments[next]
                index = next
            default:
                throw WifiFailure(subject: "wifi.swift", reason: .unknownOption(arg))
        }
        index = arguments.index(after: index)
    }
    return .report(scanMode: scanMode, interfaceName: interfaceName)
}

private func collectReport(scanMode: ScanMode, interfaceName: String?) throws(WifiFailure) -> WifiReport {
    let client = CWWiFiClient.shared()
    let available = client.interfaceNames() ?? []
    guard let iface = interfaceName.map(client.interface(withName:)) ?? client.interface() else {
        throw interfaceName.map { name in WifiFailure(subject: name, reason: .interfaceNotFound(available: available)) }
            ?? WifiFailure(subject: "wifi.swift", reason: .noInterface(available: available))
    }

    let name = iface.interfaceName ?? interfaceName ?? "unknown"
    let powerOn = iface.powerOn()
    let cwMode = iface.interfaceMode()
    let cwPhyMode = iface.activePHYMode()
    let cwSecurity = iface.security()
    let currentChannel = iface.wlanChannel().map(ChannelInfo.init(cwChannel:))
    let associated = powerOn && cwMode != .none && currentChannel != nil
    let rawRssi = iface.rssiValue()
    let rawNoise = iface.noiseMeasurement()
    let rawTxRate = iface.transmitRate()
    let rssi: Int? = associated && rawRssi != 0 ? rawRssi : nil
    let noise: Int? = associated && rawNoise != 0 ? rawNoise : nil
    let directSsid = iface.ssid()
    let association: Association? = currentChannel.flatMap { channel in
        associated ? Association(channel: channel, rssi: rssi, ssid: directSsid, security: cwSecurity, phyMode: cwPhyMode) : nil
    }
    let supported = Set((iface.supportedWLANChannels() ?? []).map(ChannelInfo.init(cwChannel:)))
    let effectiveScanMode: ScanMode = powerOn ? scanMode : .skipped

    let observations: [Observation]
    if effectiveScanMode == .active {
        do {
            observations = observe(try iface.scanForNetworks(withName: nil))
        } catch {
            throw WifiFailure(subject: name, reason: .scanFailed(error as NSError))
        }
    } else {
        observations = deduplicate(observe(iface.cachedScanResults() ?? []))
    }
    let matched = association.flatMap { current in matchCurrent(in: observations, association: current) }
    let matchedSsid = matched.flatMap { index in observations[index].network.ssid }
    let ssidSource: SsidSource =
        switch (directSsid, matchedSsid, effectiveScanMode) {
            case (.some, _, _): .direct
            case (nil, .some, .active): .scanMatch
            case (nil, .some, .cached), (nil, .some, .skipped): .cacheMatch
            case (nil, nil, _): .unavailable
        }

    let telemetry: AnyObject = iface
    let current = CurrentInterface(
        name: name,
        powerOn: powerOn,
        serviceActive: iface.serviceActive(),
        mode: InterfaceMode(cwMode: cwMode),
        ssid: directSsid ?? matchedSsid,
        ssidSource: ssidSource,
        ssidRedacted: associated && directSsid == nil,
        bssid: iface.bssid(),
        hardwareAddress: iface.hardwareAddress(),
        countryCode: iface.countryCode(),
        rssi: rssi,
        noise: noise,
        snr: rssi.flatMap { signal in noise.map { floor in signal - floor } },
        txRateMbps: associated && rawTxRate > 0 ? rawTxRate : nil,
        maxLinkSpeedMbps: associated ? telemetry.maximumLinkSpeed.flatMap { speed in speed > 0 ? Int(speed) : nil } : nil,
        phyMode: PhyMode(cwMode: cwPhyMode),
        security: SecurityKind(cwSecurity: cwSecurity),
        mcsIndex: associated ? telemetry.mcsIndex.map { index in Int(index) } : nil,
        nss: associated ? telemetry.numberOfSpatialStreams.flatMap { streams in streams > 0 ? Int(streams) : nil } : nil,
        apMaxNss: associated ? telemetry.maxNSSSupportedForAP.flatMap { streams in streams > 0 ? streams : nil } : nil,
        powerSave: powerOn ? telemetry.powerSaveModeEnabled : nil,
        supports6GHz: supported.contains { channel in channel.band == .ghz6 },
        channel: currentChannel,
    )
    let spectrum: SpectrumSummary? =
        effectiveScanMode == .skipped
        ? nil
        : buildSpectrum(observations: observations, matched: matched, ownSsid: current.ssid, current: association?.channel, supported: supported)
    return WifiReport(scanMode: effectiveScanMode, current: current, coexistence: readCoexistence(interfaceName: name), spectrum: spectrum)
}

private func run() -> Int32 {
    do throws(WifiFailure) {
        switch try parseCommand(CommandLine.arguments.dropFirst()) {
            case .help:
                FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
            case .report(let scanMode, let interfaceName):
                let report = try collectReport(scanMode: scanMode, interfaceName: interfaceName)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                do {
                    FileHandle.standardOutput.write(try encoder.encode(report) + Data("\n".utf8))
                } catch {
                    throw WifiFailure(subject: "wifi.swift", reason: .encodingFailed(error as NSError))
                }
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data("error: \(error.errorDescription ?? error.subject)\n".utf8))
        return error.exitCode
    }
}

exit(run())
