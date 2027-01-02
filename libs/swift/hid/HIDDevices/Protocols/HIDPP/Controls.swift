private import CasePathsCore
private import Encoding
internal import Foundation
private import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Control: Identifiable, Sendable {
        static let resetFunction: UInt8 = 5

        @MemberwiseInit(.public) public struct Flags: OptionSet, Hashable, Sendable {
            public static let mouseButton = Self(rawValue: 1 << 0)
            public static let functionKey = Self(rawValue: 1 << 1)
            public static let hotKey = Self(rawValue: 1 << 2)
            public static let functionToggle = Self(rawValue: 1 << 3)
            public static let remappable = Self(rawValue: 1 << 4)
            public static let divertable = Self(rawValue: 1 << 5)
            public static let persistentlyDivertable = Self(rawValue: 1 << 6)
            public static let virtual = Self(rawValue: 1 << 7)
            public static let rawXY = Self(rawValue: 1 << 8)
            public static let forcedRawXY = Self(rawValue: 1 << 9)
            public static let analytics = Self(rawValue: 1 << 10)
            public static let rawWheel = Self(rawValue: 1 << 11)

            public let rawValue: UInt16
        }

        public struct Analytics: Sendable {
            public let id: Control.ID
            public let code: UInt8
        }

        public let reading: Reading
        public let index: UInt8

        public var id: Tagged<Control, UInt16> { Tagged(reading.word(0)) }
        public var task: UInt16 { reading.word(2) }
        public var flags: Flags { Flags(rawValue: UInt16(reading.feature.revision >= 2 ? reading[8] : 0) << UInt8.bitWidth | UInt16(reading[4])) }
        public var position: UInt8 { reading[5] }
        public var group: UInt8? { reading.feature.revision >= 1 ? reading[6] : nil }
        public var mask: UInt8? { reading.feature.revision >= 1 ? reading[7] : nil }
        public var isVirtual: Bool { flags.contains(.virtual) }

        fileprivate var supportsRemap: Bool { reading.feature.revision >= 1 && flags.contains(.remappable) }

        public func supports(_ setting: Reporting.Setting) -> Bool { flags.contains(setting.layout.capability) }

        static func pressed(in report: HIDReport) -> [ID] { (0..<4).map { ID(report.word(at: Frame.headerLength + $0 * MemoryLayout<UInt16>.size)) }.filter { $0 != 0 } }

        static func analytics(in report: HIDReport) -> [Analytics] {
            let width = MemoryLayout<UInt16>.size + MemoryLayout<UInt8>.size
            return stride(from: Frame.headerLength, through: report.wireBytes.count - width, by: width).map { Analytics(id: ID(report.word(at: $0)), code: report[$0 + width - 1]) }
        }

        fileprivate func matches(_ other: Self) -> Bool {
            let payload = reading.report.wireBytes.dropFirst(Frame.headerLength).prefix(8)
            return reading.feature == other.reading.feature && index == other.index && flags == other.flags
                && payload.elementsEqual(other.reading.report.wireBytes.dropFirst(Frame.headerLength).prefix(8))
        }

        fileprivate func destination(_ remap: Reporting.Remap) throws(DeviceError) -> ID {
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

    public struct Reporting: FlagReading {
        public enum Setting: CaseIterable, Hashable, Sendable {
            case diverted
            case persistent
            case rawXY
            case forcedXY
            case analytics
            case rawWheel

            fileprivate var layout: (offset: Int, shift: Int, capability: Control.Flags) {
                switch self {
                case .diverted: (2, 0, .divertable)
                case .persistent: (2, 2, .persistentlyDivertable)
                case .rawXY: (2, 4, .rawXY)
                case .forcedXY: (2, 6, .forcedRawXY)
                case .analytics: (5, 0, .analytics)
                case .rawWheel: (5, 2, .rawWheel)
                }
            }
        }

        public enum Remap: Sendable {
            case original
            case control(Control)
        }

        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            @Init(default: [:]) public let settings: [Setting: Bool]
            public let remap: Remap?

            func fields(of control: Control) -> [FieldChange] { Setting.allCases.compactMap { setting in settings[setting].map { .init(field: .control(control.id, setting), isOn: $0) } } }
        }

        public let reading: Reading
        public let control: Control

        public var remappedTo: Control.ID? { destination.flatMap { $0 == 0 ? nil : $0 } }

        fileprivate var destination: Control.ID? { control.supportsRemap ? Self.destination(in: reading.report) : nil }

        static func destination(in report: HIDReport) -> Control.ID? { report.wireBytes.count == Frame.long.length ? Control.ID(report.word(at: Frame.headerLength + 3)) : nil }

        var reads: [Command] { [Command(feature: reading.feature, function: 2, arguments: control.id.rawValue.bytes(.bigEndian))] }
        var setter: Command { Command(feature: reading.feature, function: 3, arguments: control.id.rawValue.bytes(.bigEndian)) }

        func value(_ field: Field) -> Bool? { field.control.flatMap { id, setting in id == control.id ? self[setting] : nil } }

        public subscript(_ setting: Setting) -> Bool? {
            let (offset, shift, _) = setting.layout
            return control.supports(setting) ? reading[ifPresent: offset].map { $0 >> shift & 1 != 0 } : nil
        }

        func preserves(_ change: FieldChange, in request: HIDReport) -> Bool {
            func omitted(_ setting: Setting) -> Bool { request[ifPresent: Frame.headerLength + setting.layout.offset].map { $0 & (2 << setting.layout.shift) == 0 } == true }
            return switch change.field {
            case .control(control.id, let setting) where Self.destination(in: request) == 0: omitted(setting) && omitted(.persistent)
            default: false
            }
        }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.reporting(control) }

        func write(_ changes: [FieldChange], claim: UUID?) -> HIDConnection.Step { write(changes, remap: nil, claim: claim) }

        fileprivate func write(_ changes: [FieldChange], remap: Control.ID?, claim: UUID? = nil) -> HIDConnection.Step {
            let pairs = changes.compactMap { change -> (offset: Int, shift: Int, bits: UInt8)? in
                change.field.control.map { _, setting in (setting.layout.offset, setting.layout.shift, change.isOn ? 3 : 2) }
            }
            func byte(_ offset: Int) -> UInt8 { pairs.lazy.filter { $0.offset == offset }.reduce(0) { byte, pair in byte | pair.bits << pair.shift } }
            let remapped = remap.map { $0 == 0 ? control.id : $0 }
            let arguments = control.id.rawValue.bytes(.bigEndian) + [byte(2)] + (remapped?.rawValue ?? 0).bytes(.bigEndian) + [byte(5)]
            let fields = changes.map(\.field) + (remap == nil ? [] : [.remap(control.id)])
            return setter.feature.write(setter.function, arguments.padded(to: Frame.long.capacity), fields: fields, storage: claim.map { _ in .temporary }, claim: claim) { reply throws(DeviceError) in
                let echoed = pairs.allSatisfy { pair in reply[ifPresent: Frame.headerLength + pair.offset].map { $0 >> pair.shift & 3 } == pair.bits }
                let mapped = remapped.map { Self.destination(in: reply) == $0 }
                try DeviceError.require(echoed && mapped != false, .unexpectedReply(reply))
            }
        }

        fileprivate func matches(_ other: Self) -> Bool {
            control.matches(other.control) && (!control.supportsRemap || destination != nil && destination == other.destination)
                && Setting.allCases.allSatisfy { !control.supports($0) || self[$0] != nil && self[$0] == other[$0] }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Tagged where Tag == HIDPP.Control, RawValue == UInt16 {
    public static var leftButton: Self { 0x50 }
    public static var rightButton: Self { 0x51 }
    public static var middleButton: Self { 0x52 }
    public static var backButton: Self { 0x53 }
    public static var forwardButton: Self { 0x56 }
    public static var gestureButton: Self { 0xC3 }
    public static var wheelModeButton: Self { 0xC4 }

    public var isNative: Bool { [.leftButton, .rightButton, .middleButton, .backButton, .forwardButton, .wheelModeButton].contains(self) }
}

extension HIDPP {
    public static let controls = Query<[Result<Control, DeviceError>]> { transaction async throws(DeviceError) in try await transaction.controls() }

    public static func reporting(for control: Control) -> Query<Reporting> { Query { transaction async throws(DeviceError) in try await transaction.reporting(control) } }

    public static let controlReporting = Setting<Reporting, Reporting.Change> { state, change in
        { live, transaction throws(DeviceError) in
            let changes = try live.changes(change.fields(of: state.control), expecting: state)
            let requested = try change.remap.map { remap throws(DeviceError) in try live.control.destination(remap) }
            try DeviceError.require(requested == nil || live.destination != nil, .unsupportedReport)
            let remap = try live.difference(requested, expecting: state) { $0.destination }
            let displaced = remap.flatMap { _ in live.remappedTo }
            let busy = try displaced.map { id throws(DeviceError) in try transaction.session(Session.self) { $0.claims.hasClaims(on: live.target, control: id) } }
            try DeviceError.require(busy != true, .busy)
            return changes.isEmpty && remap == nil ? [] : [live.write(changes, remap: remap)]
        }
    }
}

extension HIDPP.Device {
    public func resetReporting(
        expecting states: [Result<HIDPP.Reporting, DeviceError>], until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<[Result<HIDPP.Reporting, DeviceError>], [HIDPP.Control]> {
        let count = try DeviceError.require(UInt8(exactly: states.count), or: .unsupportedReport)
        let known = try states.map { row throws(DeviceError) in try row.get() }
        try DeviceError.require(known.allSatisfy { $0.target == target }, .staleTarget)
        return try await connection.edit(
            known.map(\.control), of: target, until: deadline,
            reading: { transaction async throws(DeviceError) in await transaction.rows(count: count) { index async throws(DeviceError) in try await transaction.reporting(known[Int(index)].control) }
            },
            planning: { live, transaction async throws(DeviceError) in
                let feature = try await transaction.require(.reprogrammableControls)
                let hasReset = feature.revision >= 6 ? try await transaction.query(feature, 4)[0] & 1 != 0 : false
                try DeviceError.require(hasReset, .unsupportedReport)
                let controls = try await transaction.controls().map { row throws(DeviceError) in try row.get() }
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

extension HIDConnection.Transaction {
    fileprivate func controls() async throws(DeviceError) -> [Result<HIDPP.Control, DeviceError>] {
        let feature = try await require(.reprogrammableControls)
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
        return HIDPP.Reporting(reading: try await query(control.reading.feature, 2, control.id.rawValue.bytes(.bigEndian)), control: control)
    }
}
