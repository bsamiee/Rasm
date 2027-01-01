private import Encoding
internal import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Control: Sendable {
        static let featureID: UInt16 = 0x1B04
        static let resetFunction: UInt8 = 5

        public struct Analytics: Sendable {
            public let id: UInt16
            public let code: UInt8
        }

        public let reading: Reading
        public let index: UInt8

        public var id: UInt16 { reading.word(0) }
        public var task: UInt16 { reading.word(2) }
        public var flags: UInt8 { reading[4] }
        public var additionalFlags: UInt8? { reading.feature.revision >= 2 ? reading[8] : nil }
        public var position: UInt8 { reading[5] }
        public var group: UInt8? { reading.feature.revision >= 1 ? reading[6] : nil }
        public var mask: UInt8? { reading.feature.revision >= 1 ? reading[7] : nil }
        public var isVirtual: Bool { flags & 0x80 != 0 }

        fileprivate var supportsRemap: Bool { reading.feature.revision >= 1 && flags & 0x10 != 0 }

        public func supports(_ setting: Reporting.Setting) -> Bool {
            let capabilities = UInt16(additionalFlags ?? 0) << UInt8.bitWidth | UInt16(flags)
            return capabilities & setting.layout.capability != 0
        }

        static func pressed(in report: HIDReport) -> [UInt16] { (0..<4).map { report.word(at: Frame.headerLength + $0 * MemoryLayout<UInt16>.size) }.filter { $0 != 0 } }

        static func analytics(in report: HIDReport) -> [Analytics] {
            let width = MemoryLayout<UInt16>.size + MemoryLayout<UInt8>.size
            return stride(from: Frame.headerLength, through: report.wireBytes.count - width, by: width).map { Analytics(id: report.word(at: $0), code: report[$0 + width - 1]) }
        }

        fileprivate func matches(_ other: Self) -> Bool {
            let payload = reading.report.wireBytes.dropFirst(Frame.headerLength).prefix(8)
            return reading.feature == other.reading.feature && index == other.index && additionalFlags == other.additionalFlags
                && payload.elementsEqual(other.reading.report.wireBytes.dropFirst(Frame.headerLength).prefix(8))
        }

        fileprivate func destination(_ remap: Reporting.Remap) throws(DeviceError) -> UInt16 {
            switch remap {
            case .original: return 0
            case .control(let target):
                try DeviceError.require(target.reading.feature == reading.feature, .staleTarget)
                let group = target.group.map(Int.init) ?? 0
                let allowed = (1...UInt8.bitWidth).contains(group) && (mask ?? 0) & (UInt8(1) << (group - 1)) != 0
                try DeviceError.require(target.id == id || allowed, .unsupportedReport)
                return target.id == id ? 0 : target.id
            }
        }
    }

    public struct Reporting: Switchable {
        public enum Setting: CaseIterable, Hashable, Sendable {
            case diverted
            case persistent
            case rawXY
            case forcedXY
            case analytics
            case rawWheel

            fileprivate var layout: (offset: Int, shift: Int, capability: UInt16, choice: KeyPath<Change, Bool?>) {
                switch self {
                case .diverted: (2, 0, 0x20, \.diverted)
                case .persistent: (2, 2, 0x40, \.persistent)
                case .rawXY: (2, 4, 0x100, \.rawXY)
                case .forcedXY: (2, 6, 0x200, \.forcedXY)
                case .analytics: (5, 0, 0x400, \.analytics)
                case .rawWheel: (5, 2, 0x800, \.rawWheel)
                }
            }
        }

        public enum Remap: Sendable {
            case original
            case control(Control)
        }

        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let diverted: Bool?
            public let persistent: Bool?
            public let rawXY: Bool?
            public let forcedXY: Bool?
            public let analytics: Bool?
            public let rawWheel: Bool?
            public let remap: Remap?

            func fields(of control: Control) -> [FieldChange] {
                Setting.allCases.compactMap { setting in self[keyPath: setting.layout.choice].map { .init(field: .control(control.id, setting), isOn: $0) } }
            }
        }

        public let reading: Reading
        public let control: Control

        public var diverted: Bool { value(.diverted) ?? false }
        public var persistent: Bool { value(.persistent) ?? false }
        public var rawXY: Bool? { value(.rawXY) }
        public var forcedXY: Bool? { value(.forcedXY) }
        public var analytics: Bool? { value(.analytics) }
        public var rawWheel: Bool? { value(.rawWheel) }

        public var remappedTo: UInt16? { destination.flatMap { $0 == 0 ? nil : $0 } }

        fileprivate var destination: UInt16? { control.supportsRemap ? Self.destination(in: reading.report) : nil }

        static func destination(in report: HIDReport) -> UInt16? { report.wireBytes.count == Frame.long.length ? report.word(at: Frame.headerLength + 3) : nil }

        var reads: [Command] { [Command(feature: reading.feature, function: 2, arguments: control.id.bytesBE)] }
        var setter: Command { Command(feature: reading.feature, function: 3, arguments: control.id.bytesBE) }

        func value(_ field: Field) -> Bool? { if case .control(control.id, let setting) = field { value(setting) } else { nil } }

        private func value(_ setting: Setting) -> Bool? {
            let (offset, shift, _, _) = setting.layout
            return control.supports(setting) ? reading[ifPresent: offset].map { $0 >> shift & 1 != 0 } : nil
        }

        func preserves(_ change: FieldChange, in request: HIDReport) -> Bool {
            func omitted(_ setting: Setting) -> Bool { request[ifPresent: Frame.headerLength + setting.layout.offset].map { $0 & (2 << setting.layout.shift) == 0 } == true }
            return switch change.field {
            case .control(control.id, let setting) where Self.destination(in: request) == 0: omitted(setting) && omitted(.persistent)
            default: false
            }
        }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.reporting(control) }

        func write(_ changes: [FieldChange], claim: UUID?) -> HIDConnection.Step { write(changes, remap: nil, claim: claim) }

        fileprivate func write(_ changes: [FieldChange], remap: UInt16?, claim: UUID? = nil) -> HIDConnection.Step {
            let pairs = changes.compactMap { change -> (offset: Int, shift: Int, bits: UInt8)? in
                if case .control(_, let setting) = change.field { (setting.layout.offset, setting.layout.shift, change.isOn ? 3 : 2) } else { nil }
            }
            func byte(_ offset: Int) -> UInt8 { pairs.lazy.filter { $0.offset == offset }.reduce(0) { byte, pair in byte | pair.bits << pair.shift } }
            let remapped = remap.map { $0 == 0 ? control.id : $0 }
            let arguments = control.id.bytesBE + [byte(2)] + (remapped ?? 0).bytesBE + [byte(5)]
            let fields = changes.map(\.field) + (remap == nil ? [] : [.remap(control.id)])
            return setter.feature.write(setter.function, arguments.padded(to: Frame.long.capacity), fields: fields, storage: claim.map { _ in .temporary }, claim: claim) { reply throws(DeviceError) in
                let echoed = pairs.allSatisfy { pair in reply[ifPresent: Frame.headerLength + pair.offset].map { $0 >> pair.shift & 3 } == pair.bits }
                let mapped = remapped.map { Self.destination(in: reply) == $0 }
                try DeviceError.require(echoed && mapped != false, .unexpectedReply(reply))
            }
        }

        fileprivate func matches(_ other: Self) -> Bool {
            control.matches(other.control) && (!control.supportsRemap || destination != nil && destination == other.destination)
                && Setting.allCases.allSatisfy { !control.supports($0) || value($0) != nil && value($0) == other.value($0) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func controls(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> [Result<HIDPP.Control, DeviceError>] {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.controls() }
    }

    public func reporting(for control: HIDPP.Control, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Reporting {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.reporting(control) }
    }

    public func setReporting(
        _ change: HIDPP.Reporting.Change, expecting state: HIDPP.Reporting, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Reporting, HIDPP.Reporting.Change> {
        try await connection.edit(change, of: target, expecting: state, until: deadline) { live, turn throws(DeviceError) in
            let changes = try live.changes(change.fields(of: state.control), expecting: state)
            let requested = try change.remap.map { remap throws(DeviceError) in try live.control.destination(remap) }
            try DeviceError.require(requested == nil || live.destination != nil, .unsupportedReport)
            let remap = try live.difference(requested, expecting: state) { $0.destination }
            let displaced = remap.flatMap { _ in live.remappedTo }
            let busy = try displaced.map { id throws(DeviceError) in try turn.with { $0.claims.hasClaims(on: target, control: id) } }
            try DeviceError.require(busy != true, .busy)
            return changes.isEmpty && remap == nil ? [] : [live.write(changes, remap: remap)]
        }
    }

    public func resetReporting(
        expecting states: [Result<HIDPP.Reporting, DeviceError>], until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<[Result<HIDPP.Reporting, DeviceError>], [HIDPP.Control]> {
        let count = try DeviceError.require(UInt8(exactly: states.count), or: .unsupportedReport)
        let known = try states.map { row throws(DeviceError) in try row.get() }
        try DeviceError.require(known.allSatisfy { $0.target == target }, .staleTarget)
        return try await connection.edit(
            known.map(\.control), of: target, until: deadline,
            reading: { turn async throws(DeviceError) in await turn.rows(count: count) { index async throws(DeviceError) in try await turn.reporting(known[Int(index)].control) } },
            planning: { live, turn async throws(DeviceError) in
                let feature = try await turn.require(HIDPP.Control.featureID)
                let hasReset = feature.revision >= 6 ? try await turn.query(feature, 4)[0] & 1 != 0 : false
                try DeviceError.require(hasReset, .unsupportedReport)
                let controls = try await turn.controls().map { row throws(DeviceError) in try row.get() }
                let current = try live.map { row throws(DeviceError) in try row.get() }
                let isComplete = controls.count == known.count && Set(controls.map(\.id)) == Set(known.map(\.control.id))
                try DeviceError.require(isComplete && zip(current, known).allSatisfy { live, prior in live.matches(prior) }, .conflict)
                let fields = controls.flatMap { control in
                    let settings = HIDPP.Reporting.Setting.allCases.filter(control.supports).map { HIDPP.Field.control(control.id, $0) }
                    return control.supportsRemap ? settings + [.remap(control.id)] : settings
                }
                return [feature.write(HIDPP.Control.resetFunction, fields: fields)]
            })
    }
}

extension HIDConnection.Turn {
    fileprivate func controls() async throws(DeviceError) -> [Result<HIDPP.Control, DeviceError>] {
        let feature = try await require(HIDPP.Control.featureID)
        return try await rows(count: query(feature, 0)[0]) { index async throws(DeviceError) in
            let control = HIDPP.Control(reading: try await self.query(feature, 1, [index].padded(to: HIDPP.Frame.long.capacity), minimum: .long), index: index)
            try self.directory(self.target) { table throws(DeviceError) in
                try DeviceError.require(table.controls[control.id]?.matches(control) != false, .conflict)
                table.controls[control.id] = control
            }
            return control
        }
    }

    fileprivate func reporting(_ control: HIDPP.Control) async throws(DeviceError) -> HIDPP.Reporting {
        let isKnown = try directory(target) { $0.controls[control.id]?.matches(control) == true }
        try DeviceError.require(isKnown && control.reading.target == target, .staleTarget)
        return HIDPP.Reporting(reading: try await query(control.reading.feature, 2, control.id.bytesBE), control: control)
    }
}
