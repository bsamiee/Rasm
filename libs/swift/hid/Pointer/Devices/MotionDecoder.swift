private import Algorithms
public import CoreHID
private import Encoding
public import HIDDevices
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct MotionDecoder: Sendable {
    public struct Sample: Hashable, Sendable {
        public let deltas: [HIDUsage: Int64]
        public let timestamp: Duration
        public let report: HIDReport?

        public var pointer: SIMD2<Int64> { [deltas[.genericDesktop(.x), default: 0], deltas[.genericDesktop(.y), default: 0]] }
        public var wheel: SIMD2<Int64> { [deltas[.consumer(.acPan), default: 0], deltas[.genericDesktop(.wheel), default: 0]] }
    }

    private enum Source: Hashable, Sendable {
        case element(HIDConnection.Element.ID)
        case field(HIDReportID?, Int, Int)
    }

    private struct Channel: Sendable {
        let axes: [(usage: HIDUsage, field: HIDConnection.Descriptor.Field, positions: Range<Int>)]
        let isPure: Bool

        init(_ report: [HIDConnection.Descriptor.Field], axes selected: Set<HIDUsage>, includesAbsolute: Bool, where isIncluded: (HIDConnection.Descriptor.Field) -> Bool) {
            let fields = report.filter { field in isIncluded(field) && field.isVariable && (includesAbsolute || field.isRelative) }
            axes = product(fields, selected).flatMap { field, usage in
                let ranges = field.positions(of: usage)
                return ranges.map { positions in (usage, field, positions) }
            }
            isPure =
                !axes.isEmpty
                && report.allSatisfy { field in
                    isIncluded(field) && field.isVariable && field.usageCount > 0
                        && (0..<min(field.usageCount, field.count)).allSatisfy { index in
                            field.usage(at: index).map { usage in usage.page == HIDUsage.ButtonUsage.page || field.isRelative && selected.contains(usage) } == true
                        }
                }
        }
    }

    public static let pointing: Set<HIDUsage> = [.genericDesktop(.x), .genericDesktop(.y), .genericDesktop(.wheel), .consumer(.acPan)]
    public static let controller: Set<HIDUsage> = [
        .genericDesktop(.x), .genericDesktop(.y), .genericDesktop(.z), .genericDesktop(.rx), .genericDesktop(.ry), .genericDesktop(.rz), .genericDesktop(.slider), .genericDesktop(.dial),
        .genericDesktop(.wheel), .genericDesktop(.hatSwitch)
    ]

    private let channels: [HIDReportID?: Channel]
    private let notificationAxes: Set<HIDUsage>
    private let sources: [HIDConnection.Element.ID: HIDConnection.Element]
    private let reportIDs: Set<HIDReportID?>?
    private var levels: [Source: Int128] = [:]

    public init(
        _ descriptor: HIDConnection.Descriptor, elements: [HIDConnection.Element] = [], axes: Set<HIDUsage> = Self.pointing, includesAbsolute: Bool = false, reportIDs: Set<HIDReportID?>? = nil,
        collection: HIDConnection.Descriptor.Collection.ID? = nil
    ) throws(DeviceError) {
        self.reportIDs = reportIDs
        func matches(_ id: HIDReportID?) -> Bool { reportIDs?.contains(id) ?? true }
        func includes(_ path: [HIDConnection.Descriptor.Collection]) -> Bool { collection.map { id in path.contains { $0.id == id } } ?? true }
        let reports: [(HIDReportID?, Channel)] = descriptor.inputIDs.filter(matches).compactMap { id in
            let fields = descriptor.fieldIndices(.input, id: id).map { index in descriptor.fields[index] }
            let channel = Channel(fields, axes: axes, includesAbsolute: includesAbsolute) { field in collection == nil || includes(descriptor.ancestry(of: field)) }
            return channel.axes.isEmpty ? nil : (id, channel)
        }
        let channels = [HIDReportID?: Channel](uniqueKeysWithValues: reports)
        self.channels = channels
        let numbered = reports.lazy.filter { id, _ in id != nil }.flatMap { _, channel in channel.axes }
        let selected = elements.filter { element in
            func covers(_ axis: (usage: HIDUsage, field: HIDConnection.Descriptor.Field, positions: Range<Int>)) -> Bool { axis.usage == element.usage && axis.field.isRelative == element.isRelative }
            let byReport: Bool? = element.reportID.map { id in channels[id]?.axes.contains(where: covers) == true }
            let covered = byReport ?? numbered.contains(where: covers)
            let selected = element.isRelative == true || includesAbsolute && element.isRelative == false
            return element.type == .input && matches(element.reportID) && includes(element.ancestry) && axes.contains(element.usage) && selected && !covered
        }
        sources = Dictionary(selected.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        notificationAxes = collection == nil && HIDPP.supports(descriptor) ? axes.intersection(Self.pointing) : []
        try DeviceError.require(!channels.isEmpty || !sources.isEmpty || !notificationAxes.isEmpty, .unsupportedReport)
    }

    public var usages: Set<HIDUsage> { notificationAxes.union(chain(channels.values.lazy.flatMap(\.axes).map(\.usage), sources.values.lazy.map(\.usage))) }
    public var elements: [HIDConnection.Element.ID: HIDUsage] { sources.mapValues(\.usage) }

    public func selection(capacity: Int) -> HIDConnection.Selection {
        let selected = notificationAxes.isEmpty ? Set(channels.keys) : reportIDs
        let reports = selected?.compacted().sorted().map { $0...$0 } ?? [HIDReportID.allReports]
        return .init(capacity: capacity, reportIDs: reports, elements: Array(sources.keys), includesUnnumbered: sources.isEmpty && channels.keys.contains(nil))
    }

    public mutating func decode(_ input: HIDConnection.Event.Input) throws(DeviceError) -> [Sample] {
        switch input {
        case .report(let report, let stamp, nil):
            let channel = channels[report.id]
            var updated = levels
            let deltas = try channel?.axes.map { usage, field, positions throws(DeviceError) in
                let count = positions.reduce(Optional(Int128.zero)) { sum, index in sum.flatMap { total in field.value(at: index, in: report).map { total + Int128($0) } } }
                let level = try DeviceError.require(count, or: .unsupportedReport)
                let previous = field.isRelative ? 0 : updated.updateValue(level, forKey: .field(report.id, field.offset, positions.lowerBound)) ?? level
                return (usage, level - previous)
            }
            let sample = try Self.sample(deltas ?? [], at: stamp, from: channel?.isPure == true ? report : nil)
            levels = updated
            return sample.map { [$0] } ?? []
        case .elements(let values):
            var updated = levels
            let samples = try values.chunked(on: \.timestamp).map { stamp, group throws(DeviceError) in
                let deltas = try group.map { value throws(DeviceError) -> (HIDUsage, Int128)? in
                    try sources[value.id].map { element throws(DeviceError) in
                        let level = try DeviceError.require((value.logicalValue ?? value.integerValue).flatMap(Int64.init(exactly:)), or: .unsupportedReport)
                        let previous = element.isRelative == false ? updated.updateValue(Int128(level), forKey: .element(element.id)) ?? Int128(level) : 0
                        return (element.usage, Int128(level) - previous)
                    }
                }
                return try Self.sample(deltas.lazy.compactMap(\.self), at: stamp)
            }
            levels = updated
            return samples.compactMap(\.self)
        case .seized, .unseized:
            levels.removeAll(keepingCapacity: true)
            return []
        case .report(let report, _, .some) where reportIDs?.contains(report.id) == false: return []
        case .report(let report, let stamp, let notification?):
            let deltas: [(HIDUsage, Int128)] =
                switch notification.kind {
                case .xy(let x, let y): [(.genericDesktop(.x), Int128(x)), (.genericDesktop(.y), Int128(y))]
                case .wheel(let movement), .rawWheel(let movement): [(.genericDesktop(.wheel), Int128(movement.vertical)), (.consumer(.acPan), Int128(movement.horizontal ?? 0))]
                case .thumbwheel(let movement): [(.consumer(.acPan), Int128(movement.rotation))]
                case .link, .wireless, .battery, .hapticStatus, .hostRequest, .wheelSwitch, .pressed, .analytics: []
                }
            return try Self.sample(deltas.filter { notificationAxes.contains($0.0) }, at: stamp, from: report).map { [$0] } ?? []
        }
    }

    private static func sample(_ deltas: some Sequence<(HIDUsage, Int128)>, at stamp: HIDConnection.Event.Timestamp, from report: HIDReport? = nil) throws(DeviceError) -> Sample? {
        let counts = Dictionary(deltas, uniquingKeysWith: +).filter { _, delta in delta != 0 }
        let moved = try counts.mapValues { value throws(DeviceError) in try DeviceError.require(Int64(exactly: value), or: .unsupportedReport) }
        return moved.isEmpty ? nil : try Sample(deltas: moved, timestamp: DeviceError.require(stamp.uptime(), or: .inputLost), report: report)
    }
}
