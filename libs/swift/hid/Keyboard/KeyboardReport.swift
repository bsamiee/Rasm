internal import Algorithms
public import CoreHID
internal import Encoding
internal import Foundation
public import HIDDevices
internal import IOKit.hid
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct KeyboardReport: Sendable {
    public enum StandardType: CaseIterable, Sendable {
        case ansi
        case iso
        case jis

        var identifiers: (standard: Int, layout: Int) {
            switch self {
            case .ansi: (Int(kIOHIDStandardTypeANSI), Int(kIOHIDKeyboardPhysicalLayoutType101))
            case .iso: (Int(kIOHIDStandardTypeISO), Int(kIOHIDKeyboardPhysicalLayoutType102))
            case .jis: (Int(kIOHIDStandardTypeJIS), Int(kIOHIDKeyboardPhysicalLayoutType106))
            }
        }
    }

    public struct Press: Hashable, Sendable {
        public let connectionID: HIDConnection.ID
        public let ordinal: UInt64
        public let usage: HIDUsage
        public let offset: Int
    }

    public enum Change: Equatable, Sendable {
        case pressed(HIDUsage)
        case released(HIDUsage)
    }

    public enum Sample: Sendable {
        case changes([(press: Press, change: Change)])
        case unknown
    }

    public struct Decoder: Sendable {
        private struct Control: Hashable, Sendable {
            let offset: Int
            let usage: HIDUsage
        }

        private struct Route: Sendable {
            let id: HIDConnection.Element.ID
            let field: Int
            let control: Control?
        }

        private static let swapped: [HIDUsage: HIDUsage] = [
            .keyboardOrKeypad(.keyboardGraveAccentAndTilde): .keyboardOrKeypad(.keyboardNonUSBackslashAndPipe),
            .keyboardOrKeypad(.keyboardNonUSBackslashAndPipe): .keyboardOrKeypad(.keyboardGraveAccentAndTilde)
        ]

        public let ranges: [ClosedRange<HIDReportID>]
        public let ids: [HIDConnection.Element.ID]
        public let standardType: StandardType?
        public let capsLockLEDs: [HIDConnection.Element]
        public private(set) var swappingISO = false
        private let output: Set<HIDUsage>?
        private let fields: [HIDConnection.Descriptor.Field]
        private let reports: [HIDReportID: [Int]]
        private let routes: [HIDConnection.Element.ID: Route]
        private var held: [Int: [(control: Control, press: Press, output: HIDUsage)]] = [:]
        private var ordinal: UInt64 = 0

        public init(
            _ descriptor: HIDConnection.Descriptor, elements: [HIDConnection.Element], replacing output: Set<HIDUsage>? = nil, swappingISO: Bool = false
        ) throws(DeviceError) {
            let output = output.map { usages in Set(usages.map(\.canonical)) }
            let inputs = descriptor.fields.indices.filter { index in descriptor.fields[index].type == .input && !descriptor.fields[index].isConstant }
            let sources = inputs.compactMap { index -> (index: Int, routes: [Route], isReplaceable: Bool)? in
                let (field, keys) = (descriptor.fields[index], descriptor.fields[index].keys)
                let routes = field.reportID == nil && !keys.isEmpty ? Self.routes(to: field, at: index, among: elements) : []
                let covered = field.reportID == nil && !routes.contains { route in route.control == nil } ? Set(routes.compactMap(\.control?.usage)) : keys
                return covered.isEmpty ? nil : (index, routes, covered == keys && output?.isSuperset(of: covered) == true)
            }
            let isReplaceable = descriptor.hasCompleteInput && sources.count == inputs.count && sources.allSatisfy(\.isReplaceable)
            try DeviceError.require(!sources.isEmpty && (output == nil || isReplaceable), .unsupportedReport)
            let collections = Set(sources.compactMap { source in descriptor.ancestry(of: descriptor.fields[source.index]).first { collection in collection.type == 1 }?.id })
            capsLockLEDs = elements.filter { element in
                element.type == .output && element.usage.canonical == .led(.capsLock) && element.ancestry.contains { collection in collections.contains(collection.id) }
            }
            let (standard, layout) = (descriptor.standardType, descriptor.keyboardLayoutValue)
            standardType = StandardType.allCases.first { type in
                (standard != nil || layout != nil) && (standard ?? type.identifiers.standard, layout ?? type.identifiers.layout) == type.identifiers
            }
            let numbered = sources.compactMap { source in descriptor.fields[source.index].reportID.map { id in (id, source.index) } }
            reports = Dictionary(grouping: numbered, by: \.0).mapValues { group in group.map(\.1) }
            ranges = reports.keys.sorted().map { id in id...id }
            ids = sources.flatMap { source in source.routes.map(\.id) }
            routes = sources.flatMap(\.routes).keyed(by: \.id)
            (self.output, fields) = (output, descriptor.fields)
            try setSwappingISO(swappingISO)
        }

        public mutating func setSwappingISO(_ enabled: Bool) throws(DeviceError) {
            try DeviceError.require(!enabled || output?.isSuperset(of: Self.swapped.keys) != false, .unsupportedReport)
            swappingISO = enabled
        }

        public func capsLock(_ enabled: Bool, on id: HIDConnection.Element.ID) throws(DeviceError) -> HIDConnection.Update {
            let element = try DeviceError.require(capsLockLEDs.first { element in element.id == id }, or: .unsupportedReport)
            let value = try DeviceError.require(enabled ? element.logicalMaximum : element.logicalMinimum, or: .unsupportedReport)
            return .write([id: Data((0..<(element.reportSize + 7) / 8).map { index in UInt8(truncatingIfNeeded: value >> (8 * index)) })])
        }

        // --- [SOURCES]

        private static func routes(to field: HIDConnection.Descriptor.Field, at index: Int, among elements: [HIDConnection.Element]) -> [Route] {
            let candidates = elements.filter { element in element.type == .input && element.reportID == nil && element.fieldIndex == index && element.isRelative != true }
            let aggregate = candidates.first { element in !field.isVariable && element.position == nil && element.usage.usage == nil && Int(element.reportSize) == field.size * field.count }
            let controls = candidates.filter { element in field.isVariable == (element.position != nil) && Int(element.reportSize) == (field.isVariable ? field.size : 1) && element.usage.isKey }
            return aggregate.map { element in [Route(id: element.id, field: index, control: nil)] }
                ?? controls.map { element in
                    Route(id: element.id, field: index, control: Control(offset: field.offset + (element.position ?? 0) * field.size, usage: element.usage.canonical))
                }
        }

        private static func controls(of field: HIDConnection.Descriptor.Field, in bytes: Data, at offset: Int) -> [Control]? {
            let slots = (0..<field.count).map { position -> (isKnown: Bool, control: Control?) in
                let value = bytes.bits(at: offset + position * field.size, width: field.size, signed: (field.logicalMinimum ?? 0) < 0).map { bits in bits - (field.logicalMinimum ?? 0) }
                let usage = value.flatMap { value in field.isVariable ? value == 0 ? nil : field.usage(at: position) : field.usage(at: Int(value)) }?.canonical
                let control = usage.flatMap { usage in usage.isKey ? Control(offset: field.offset + (field.isVariable ? position * field.size : 0), usage: usage) : nil }
                return (value != nil && usage?.isKeyboardError != true, control)
            }
            return slots.allSatisfy(\.isKnown) ? Array(slots.compactMap(\.control).uniqued()) : nil
        }

        // --- [INPUT]

        public mutating func receive(_ event: HIDConnection.Event) throws(DeviceError) -> [KeyboardReport] {
            let packets: [(timestamp: HIDConnection.Event.Timestamp, updates: [(field: Int, control: Control?, controls: [Control]?)])]
            switch event.input {
            case .seized, .unseized: throw .accessChanged(event)
            case .report(let report, let timestamp, _):
                let selected = report.type == .input ? report.id.flatMap { id in reports[id] } ?? [] : []
                let updates = selected.map { index in (field: index, control: Control?.none, controls: Self.controls(of: fields[index], in: report.payload, at: fields[index].offset)) }
                packets = [(timestamp: timestamp, updates: updates)]
            case .elements(let values):
                let groups = sequence(state: values[...]) { remaining -> ArraySlice<HIDConnection.Value>? in
                    remaining.first.map { first in
                        var seen: Set<HIDConnection.Element.ID> = []
                        let group = remaining.prefix { value in value.timestamp == first.timestamp && seen.insert(value.id).inserted }
                        remaining.removeFirst(group.count)
                        return group
                    }
                }
                packets = groups.map { group in
                    let updates = group.compactMap { value in
                        routes[value.id].map { route in (field: route.field, control: route.control, controls: controls(on: route, in: value.bytes)) }
                    }
                    return (timestamp: group[group.startIndex].timestamp, updates: updates)
                }
            }
            let received = packets.filter { packet in !packet.updates.isEmpty }
            try DeviceError.require(output == nil || received.allSatisfy { packet in packet.updates.allSatisfy { update in update.controls != nil } }, .inputLost)
            return received.map { timestamp, updates in
                let changed = Set(updates.map(\.field)).sorted().flatMap { index in samples(of: index, applying: updates.filter { update in update.field == index }, from: event.connectionID) }
                let ordered = changed.sorted { first, second in (first.priority, first.index) < (second.priority, second.index) }
                return KeyboardReport(event: event, timestamp: timestamp, samples: ordered.map { sample in (fields[sample.index], sample.sample) })
            }
        }

        private func controls(on route: Route, in bytes: Data) -> [Control]? {
            switch route.control {
            case let control?: bytes.first.map { byte in byte == 0 ? [] : [control] }
            case nil: Self.controls(of: fields[route.field], in: bytes, at: 0)
            }
        }

        private mutating func samples(
            of index: Int, applying updates: [(field: Int, control: Control?, controls: [Control]?)], from connection: HIDConnection.ID
        ) -> [(index: Int, priority: Int, sample: Sample)] {
            let readings = updates.compactMap(\.controls)
            switch readings.count {
            case updates.count:
                let controls = readings.flatMap(\.self)
                let (kept, lifted) = held[index, default: []].partitioned { hold in
                    updates.contains { update in update.control == nil || update.control == hold.control } && !controls.contains(hold.control)
                }
                let landed = controls.filter { control in !kept.contains { hold in hold.control == control } }.map { control in
                    ordinal += 1
                    let press = Press(connectionID: connection, ordinal: ordinal, usage: control.usage, offset: control.offset)
                    return (control: control, press: press, output: (swappingISO ? Self.swapped[control.usage] : nil) ?? control.usage)
                }
                held[index] = kept + landed
                let edges = lifted.map { hold in (press: hold.press, change: Change.released(hold.output)) } + landed.map { hold in (press: hold.press, change: Change.pressed(hold.output)) }
                let phases = Dictionary(grouping: edges) { press, change in Modifier.flags(for: press.usage) == nil ? 0 : change == .pressed(press.usage) ? -1 : 1 }
                return edges.isEmpty ? [(index, 0, .changes([]))] : phases.map { priority, edges in (index, priority, .changes(edges)) }
            default: return [(index, 0, .unknown)]
            }
        }
    }

    public let event: HIDConnection.Event
    public let timestamp: HIDConnection.Event.Timestamp
    public let samples: [(field: HIDConnection.Descriptor.Field, sample: Sample)]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.Descriptor.Field {
    fileprivate var keys: Set<HIDUsage> {
        let selectors = Int((logicalMaximum ?? 1) - (logicalMinimum ?? 0)) + 1
        let usages = (0..<(isVariable ? count : max(0, selectors))).map { position in usage(at: position)?.canonical }
        let isKeyed = !isRelative && (1...32).contains(size) && count > 0 && (!isVariable || (logicalMinimum ?? 0) == 0 && selectors == 2)
        let isReadable = isKeyed && usages.allSatisfy { usage in usage.map { usage in usage.isKey || usage.usage == 0 || usage.isKeyboardError } == true }
        return isReadable ? Set(usages.compactMap(\.self).filter(\.isKey)) : []
    }
}

extension HIDUsage {
    var isKeyboardError: Bool { page == KeyboardOrKeypadUsage.page && (KeyboardOrKeypadUsage.errorRollOver.rawValue...KeyboardOrKeypadUsage.errorUndefined.rawValue).contains(usage ?? 0) }

    var isKey: Bool {
        switch (page, usage ?? 0) {
        case (_, 0): false
        case (KeyboardOrKeypadUsage.page, _): !isKeyboardError
        case (GenericDesktopUsage.page, let usage): usage > GenericDesktopUsage.systemControl.rawValue
        default: page == ConsumerUsage.page || page == 0xFF || page >= 0xFF00
        }
    }
}

extension Data {
    fileprivate func bits(at offset: Int, width: Int, signed: Bool) -> Int64? {
        let (length, padding) = ((offset % 8 + width + 7) / 8, 64 - width)
        let bytes = dropFirst(offset / 8).prefix(length)
        let read = bytes.reversed().reduce(Int64.zero) { value, byte in value << 8 | Int64(byte) }
        let aligned = (read >> (offset % 8)) << padding
        return bytes.count == length ? signed ? aligned >> padding : Int64(UInt64(bitPattern: aligned) >> padding) : nil
    }
}
