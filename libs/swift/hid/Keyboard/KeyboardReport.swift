internal import Algorithms
public import CoreHID
internal import Encoding
internal import Foundation
public import HIDDevices
internal import IOKit.hid
private import OrderedCollections
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct KeyboardReport: Sendable {
    public enum StandardType: CaseIterable, Codable, Hashable, Sendable {
        case ansi
        case iso
        case jis

        init?(standard: Int?, layout: Int?) {
            let standard = standard == Int(kIOHIDStandardTypeUnspecified) ? nil : standard
            let layout = layout == Int(kIOHIDKeyboardPhysicalLayoutTypeUnknown) ? nil : layout
            let match = Self.allCases.first { type in
                let identifiers = type.identifiers
                return (standard != nil || layout != nil) && (standard ?? identifiers.standard, layout ?? identifiers.layout) == identifiers
            }
            switch match {
            case let type?: self = type
            case nil: return nil
            }
        }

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

        private enum Reading: Sendable {
            case snapshot(OrderedSet<Control>)
            case changes(up: [Control], down: [Control])
            case unknown

            var isComplete: Bool {
                switch self {
                case .snapshot: true
                case .changes(_, let down): !down.contains { $0.usage.isKeyboardError }
                case .unknown: false
                }
            }
        }

        private enum Phase: Comparable, Sendable {
            case modifierDown
            case key
            case modifierUp
        }

        private static let swapped: [HIDUsage: HIDUsage] = [
            .keyboardOrKeypad(.keyboardGraveAccentAndTilde): .keyboardOrKeypad(.keyboardNonUSBackslashAndPipe),
            .keyboardOrKeypad(.keyboardNonUSBackslashAndPipe): .keyboardOrKeypad(.keyboardGraveAccentAndTilde)
        ]

        public let ranges: [ClosedRange<HIDReportID>]
        public let ids: [HIDConnection.Element.ID]
        public let usages: Set<HIDUsage>
        public let isReplaceable: Bool
        public let standardType: StandardType?
        public let capsLockLEDs: [HIDConnection.Element]
        public private(set) var swappingISO = false

        private let replacing: Bool
        private let canSwapISO: Bool
        private let fields: [HIDConnection.Descriptor.Field]
        private let reports: [HIDReportID: [Int]]
        private let routes: [HIDConnection.Element.ID: Route]
        private var states: [Int: FieldState] = [:]
        private var ordinal: UInt64 = 0

        public init(_ descriptor: HIDConnection.Descriptor, elements: [HIDConnection.Element], replacing output: Set<HIDUsage>? = nil, swappingISO: Bool = false) throws(DeviceError) {
            let output = output.map { Set($0.lazy.map(\.canonical)) }
            let unique = Self.unambiguous(elements, by: \.id)
            let candidates = unique.lazy.filter { $0.type == .input && $0.reportID == nil && $0.isRelative != true }.grouped(by: \.fieldIndex)
            let inputs = descriptor.fields.indices.filter { descriptor.fields[$0].type == .input && !descriptor.fields[$0].isConstant }
            func source(at index: Int) -> (index: Int, application: HIDConnection.Descriptor.Collection?, keys: Set<HIDUsage>, routes: [Route], complete: Bool)? {
                let field = descriptor.fields[index]
                let selectors = field.selectors
                let declared = Set(selectors.clamped(to: 0..<field.usageCount).lazy.compactMap(field.usage(at:)))
                let keys = declared.filter(\.isKey)
                let ancestry = descriptor.ancestry(of: field)
                let applications = ancestry.filter(\.isApplication)
                let complete = field.isVariable || selectors.upperBound <= field.usageCount
                let keyboard = !applications.isEmpty && applications.allSatisfy(\.supportsKeyboard)
                let supported = complete && keyboard && declared.allSatisfy { $0.isPassThrough || $0.isKeyboardError || $0.usage == 0 }
                switch field.reportID {
                case _ where keys.isEmpty: return nil
                case _ where field.isVariable && (field.logicalMaximum ?? 1) > 1 && field.size > 1 && !keys.allSatisfy(\.isFunction): return nil
                case .some: return (index, applications.last, keys, [], supported)
                case nil:
                    let elements = candidates[index, default: []].filter { $0.ancestry.isEmpty || $0.ancestry == ancestry }
                    let routes = Self.routes(to: field, at: index, among: elements, declared: declared)
                    let aggregate = routes.contains { $0.control == nil }
                    let covered = aggregate ? keys : keys.intersection(routes.lazy.compactMap(\.control?.usage))
                    let expected = field.isVariable ? field.count : declared.count { $0.isKey || $0.isKeyboardError }
                    return covered.isEmpty ? nil : (index, applications.last, covered, routes, supported && (aggregate || routes.count == expected))
                }
            }
            let sources = inputs.compactMap(source(at:))
            let physical = Set(sources.lazy.flatMap(\.keys))
            usages = physical.union(Self.swapped.compactMap { physical.contains($0.key) ? $0.value : nil })
            isReplaceable = descriptor.hasCompleteInput && !sources.isEmpty && sources.count == inputs.count && sources.allSatisfy(\.complete)
            replacing = output != nil
            canSwapISO = output?.isSuperset(of: usages) != false
            try DeviceError.require(!sources.isEmpty && (!replacing || isReplaceable && output?.isSuperset(of: physical) == true), .unsupportedReport)
            let applications = sources.compactMap(\.application)
            capsLockLEDs = unique.filter { element in
                element.type == .output && element.usage.canonical == .led(.capsLock) && element.ancestry.last(where: \.isApplication).map(applications.contains) == true
            }
            standardType = StandardType(standard: descriptor.standardType, layout: descriptor.keyboardLayoutValue)
            let numbered = sources.lazy.compactMap { source in descriptor.fields[source.index].reportID.map { id in (id, source.index) } }
            reports = numbered.grouped(by: \.0).mapValues { $0.map(\.1) }
            ranges = reports.keys.sorted().map { $0...$0 }
            let routes = sources.flatMap(\.routes)
            ids = routes.map(\.id)
            self.routes = routes.keyed(by: \.id)
            fields = descriptor.fields
            try setSwappingISO(swappingISO)
        }

        public func selection(capacity: Int) -> HIDConnection.Selection { .init(capacity: capacity, reportIDs: ranges, elements: ids) }

        // --- [SOURCES]

        private static func unambiguous<Element, ID: Hashable>(_ elements: [Element], by id: KeyPath<Element, ID>) -> [Element] {
            let unique = OrderedDictionary(elements.lazy.map { ($0[keyPath: id], Optional($0)) }, uniquingKeysWith: { _, _ in nil })
            return unique.values.compactMap(\.self)
        }

        private static func routes(to field: HIDConnection.Descriptor.Field, at index: Int, among elements: [HIDConnection.Element], declared: Set<HIDUsage>) -> [Route] {
            let width = field.size * field.count
            func matches(_ element: HIDConnection.Element, minimum: Int64?, maximum: Int64?) -> Bool {
                (element.logicalMinimum == nil || element.logicalMinimum == minimum) && (element.logicalMaximum == nil || element.logicalMaximum == maximum)
            }
            let aggregates =
                field.isVariable
                ? []
                : elements.filter { element in
                    let usage = element.usage.canonical
                    let whole =
                        usage.usage == nil
                        ? (usage.page == field.usagePage || declared.contains { $0.page == usage.page }) && matches(element, minimum: field.logicalMinimum, maximum: field.logicalMaximum)
                        : width > 1 && declared.contains(usage) && (field.logicalMinimum, field.logicalMaximum) == (element.logicalMinimum, element.logicalMaximum)
                    return whole && element.position == nil && Int(element.reportSize) == width
                }
            switch (aggregates.count, aggregates.first) {
            case (1, let element?): return [Route(id: element.id, field: index, control: nil)]
            default:
                let candidates = elements.compactMap { element -> Route? in
                    let usage = element.usage.canonical
                    let position = element.position ?? 0
                    let located = field.isVariable ? element.position != nil && field.usage(at: position) == usage : element.position == nil
                    let bounded = matches(element, minimum: field.isVariable ? field.logicalMinimum ?? 0 : 0, maximum: field.isVariable ? field.logicalMaximum ?? 1 : 1)
                    let valid = located && bounded && declared.contains(usage) && (usage.isKey || usage.isKeyboardError) && Int(element.reportSize) == (field.isVariable ? field.size : 1)
                    return valid ? Route(id: element.id, field: index, control: Control(offset: field.offset + position * field.size, usage: usage)) : nil
                }
                return unambiguous(candidates, by: \.control)
            }
        }

        private static func snapshot(of field: HIDConnection.Descriptor.Field, reading read: (Int) -> Int64?) -> Reading {
            let lower = field.logicalMinimum ?? 0
            let upper = field.logicalMaximum ?? 1
            func control(at position: Int) throws(DeviceError) -> Control? {
                let value = try DeviceError.require(read(position), or: .inputLost)
                switch value {
                case _ where value < lower || value > upper:
                    try DeviceError.require(field.hasNullState || !field.isVariable && value == 0, .inputLost)
                    return nil
                case 0 where field.isVariable: return nil
                default:
                    let usage = try DeviceError.require(field.usage(at: field.isVariable ? position : Int(value - lower)), or: .inputLost)
                    try DeviceError.require(!usage.isKeyboardError, .inputLost)
                    return usage.isKey ? Control(offset: field.offset + (field.isVariable ? position * field.size : 0), usage: usage) : nil
                }
            }
            do { return .snapshot(OrderedSet(try (0..<field.count).compactMap(control(at:)))) } catch { return .unknown }
        }

        // --- [INPUT]

        public mutating func receive(_ event: HIDConnection.Event) throws(DeviceError) -> [KeyboardReport] {
            let packets: [(timestamp: HIDConnection.Event.Timestamp, readings: [(field: Int, reading: Reading)])]
            switch event.input {
            case .seized, .unseized: throw .accessChanged(event)
            case .report(let report, let timestamp, _):
                let selected = report.type == .input ? report.id.flatMap { reports[$0] } ?? [] : []
                let readings = selected.map { index in
                    let field = fields[index]
                    return (index, Self.snapshot(of: field) { field.value(at: $0, in: report) })
                }
                packets = [(timestamp, readings)]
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
                    let inputs = group.lazy.compactMap { [routes] value in routes[value.id].map { route in (route: route, bytes: value.bytes) } }
                    let grouped = inputs.grouped(by: \.route.field)
                    let readings = grouped.sorted(using: KeyPathComparator(\.key)).map { index, values in (index, Self.reading(of: fields[index], from: values)) }
                    return (group[group.startIndex].timestamp, readings)
                }
            }
            try DeviceError.require(!replacing || packets.allSatisfy { $0.readings.allSatisfy(\.reading.isComplete) }, .inputLost)
            let swaps = swappingISO ? Self.swapped : [:]
            return packets.compactMap { timestamp, readings in
                let changes = readings.flatMap { index, reading in states[index, default: FieldState()].samples(of: index, reading: reading, from: event.connectionID, ordinal: &ordinal, swaps: swaps)
                }
                let ordered = changes.sorted(using: KeyPathComparator(\.phase)).map { (fields[$0.index], $0.sample) }
                return ordered.isEmpty ? nil : KeyboardReport(event: event, timestamp: timestamp, samples: ordered)
            }
        }

        private static func reading(of field: HIDConnection.Descriptor.Field, from values: [(route: Route, bytes: Data)]) -> Reading {
            switch values.first {
            case let value? where value.route.control == nil:
                let width = field.size * field.count
                return value.bytes.encodes(width) ? snapshot(of: field) { field.value(at: $0, in: value.bytes.bytes) } : .unknown
            default:
                let width = field.isVariable ? field.size : 1
                let upper = field.isVariable ? field.logicalMaximum ?? 1 : 1
                let changes = values.compactMap { route, bytes -> (control: Control, pressed: Bool)? in
                    let value = field.isVariable ? field.value(at: 0, in: bytes.bytes) : bytes.first.map(Int64.init)
                    return switch (bytes.encodes(width), value, route.control) {
                    case (true, let value?, let control?) where value <= upper: (control, value != 0)
                    case (true, .some, let control?) where field.isVariable && field.hasNullState: (control, false)
                    default: nil
                    }
                }
                switch changes.count {
                case values.count:
                    let (up, down) = changes.partitioned(by: \.pressed)
                    let pressed = down.map(\.control)
                    return .changes(up: up.map(\.control), down: field.isVariable ? pressed.sorted(using: KeyPathComparator(\.offset)) : pressed)
                default: return .unknown
                }
            }
        }

        private struct FieldState: Sendable {
            private var held: OrderedDictionary<Control, (press: Press, output: HIDUsage)> = [:]
            private var rollover: OrderedSet<Control>?

            mutating func samples(
                of index: Int, reading: Reading, from connection: HIDConnection.ID, ordinal: inout UInt64, swaps: [HIDUsage: HIDUsage]
            ) -> [(index: Int, phase: Phase, sample: Sample)] {
                let active: OrderedSet<Control>
                switch reading {
                case .unknown: return [(index, .key, .unknown)]
                case .snapshot(let controls): active = controls
                case .changes(let up, let down):
                    active = (rollover ?? held.keys).subtracting(up).union(down)
                    rollover = active.contains { $0.usage.isKeyboardError } ? active : nil
                }
                switch rollover {
                case .some: return [(index, .key, .unknown)]
                case nil where active.isEqualSet(to: held.keys): return [(index, .key, .changes([]))]
                case nil: break
                }
                let (kept, lifted) = held.elements.partitioned { !active.contains($0.key) }
                let landed = active.subtracting(held.keys).enumerated().map { offset, control in
                    let press = Press(connectionID: connection, ordinal: ordinal &+ UInt64(offset + 1), usage: control.usage, offset: control.offset)
                    return (key: control, value: (press: press, output: swaps[control.usage] ?? control.usage))
                }
                ordinal &+= UInt64(landed.count)
                held = OrderedDictionary(uniqueKeysWithValues: chain(kept, landed))
                let released = lifted.lazy.map { (press: $0.value.press, change: Change.released($0.value.output)) }
                let pressed = landed.lazy.map { (press: $0.value.press, change: Change.pressed($0.value.output)) }
                let phases = chain(released, pressed).grouped { edge -> Phase in
                    switch edge.change {
                    case _ where Modifier.flags(for: edge.press.usage) == nil: .key
                    case .pressed: .modifierDown
                    case .released: .modifierUp
                    }
                }
                return phases.map { phase, edges in (index, phase, .changes(edges)) }
            }
        }

        // --- [OUTPUT]

        public mutating func setSwappingISO(_ enabled: Bool) throws(DeviceError) {
            try DeviceError.require(!enabled || canSwapISO, .unsupportedReport)
            swappingISO = enabled
        }

        public func capsLock(_ enabled: Bool, on id: HIDConnection.Element.ID) throws(DeviceError) -> HIDConnection.Update {
            let element = try DeviceError.require(capsLockLEDs.first { $0.id == id }, or: .unsupportedReport)
            let low = try DeviceError.require(element.logicalMinimum, or: .unsupportedReport)
            let high = try DeviceError.require(element.logicalMaximum, or: .unsupportedReport)
            let (width, value) = (Int(element.reportSize), enabled ? high : low)
            let bound = Int128(1) << (width - (low < 0 ? 1 : 0))
            try DeviceError.require((1...Int64.bitWidth).contains(width) && low < high && Int128(low) >= -bound && Int128(high) < bound, .unsupportedReport)
            let bits = UInt64(bitPattern: value) & (UInt64.max >> (UInt64.bitWidth - width))
            let count = (width + UInt8.bitWidth - 1) / UInt8.bitWidth
            return .write([id: Data((0..<count).lazy.map { UInt8(truncatingIfNeeded: bits >> (UInt8.bitWidth * $0)) })])
        }
    }

    public let event: HIDConnection.Event
    public let timestamp: HIDConnection.Event.Timestamp
    public let samples: [(field: HIDConnection.Descriptor.Field, sample: Sample)]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDUsage {
    fileprivate var isKeyboardError: Bool { page == KeyboardOrKeypadUsage.page && (KeyboardOrKeypadUsage.errorRollOver.rawValue...KeyboardOrKeypadUsage.errorUndefined.rawValue).contains(usage ?? 0) }

    fileprivate var isFunction: Bool { Modifier.flags(for: self) == Modifier.function.flag }

    fileprivate var isPassThrough: Bool {
        switch (page, usage ?? 0) {
        case (KeyboardOrKeypadUsage.page, _): isKey
        case (ConsumerUsage.page, let value):
            isKey && !(ConsumerUsage.consumerControl.rawValue...ConsumerUsage.programmableButtons.rawValue).contains(value) && value != ConsumerUsage.genericGUIApplicationControls.rawValue
                && !(ConsumerUsage.extendedKeyboardAttributesCollection.rawValue...ConsumerUsage.implementedKeyboardInputAssistControls.rawValue).contains(value)
        case (GenericDesktopUsage.page, let value):
            (GenericDesktopUsage.systemPowerDown.rawValue...GenericDesktopUsage.systemWarmRestart.rawValue).contains(value)
                || (GenericDesktopUsage.systemFunctionShift.rawValue...GenericDesktopUsage.systemFunctionShiftLock.rawValue).contains(value)
                || (GenericDesktopUsage.systemDismissNotification.rawValue...GenericDesktopUsage.systemDoNotDisturb.rawValue).contains(value)
                || (GenericDesktopUsage.systemDock.rawValue...GenericDesktopUsage.systemMicrophoneMute.rawValue).contains(value)
                || (GenericDesktopUsage.systemDisplayInvert.rawValue...GenericDesktopUsage.systemDisplayToggleLCDAutoscale.rawValue).contains(value)
                || value == GenericDesktopUsage.wirelessRadioButton.rawValue || value == GenericDesktopUsage.systemDisplayRotationLockButton.rawValue
                || value == GenericDesktopUsage.callMuteToggle.rawValue
        default: isFunction
        }
    }

    var isKey: Bool {
        switch (page, usage ?? 0) {
        case (_, 0): false
        case (KeyboardOrKeypadUsage.page, _): !isKeyboardError
        case (GenericDesktopUsage.page, let usage): usage > GenericDesktopUsage.systemControl.rawValue
        default: page == ConsumerUsage.page || page == Modifier.function.usage.page || page >= kHIDPage_VendorDefinedStart
        }
    }
}

extension HIDConnection.Descriptor.Collection {
    fileprivate var isApplication: Bool { type == kIOHIDElementCollectionTypeApplication.rawValue }

    fileprivate var supportsKeyboard: Bool {
        switch usage?.canonical {
        case .genericDesktop(.keyboard), .genericDesktop(.keypad), .genericDesktop(.systemControl), .consumer(.consumerControl): true
        default: false
        }
    }
}

extension HIDConnection.Descriptor.Field {
    fileprivate var selectors: Range<Int> {
        let lower = Int(logicalMinimum ?? 0)
        let upper = Int(logicalMaximum ?? 1)
        let bound = 1 << (size - (lower < 0 ? 1 : 0))
        return switch (isRelative, isVariable) {
        case _ where !(1...UInt32.bitWidth).contains(size) || count == 0: 0..<0
        case (false, true) where lower == 0 && upper > 0: 0..<count
        case (false, false) where upper >= lower && upper >= -bound && lower < bound: max(-bound - lower, 0)..<(min(upper, bound - 1) - lower + 1)
        default: 0..<0
        }
    }
}

extension Data {
    fileprivate func encodes(_ width: Int) -> Bool {
        let padding = (UInt8.bitWidth - width % UInt8.bitWidth) % UInt8.bitWidth
        return count == (width + padding) / UInt8.bitWidth && last.map { $0 <= UInt8.max >> padding } == true
    }
}
