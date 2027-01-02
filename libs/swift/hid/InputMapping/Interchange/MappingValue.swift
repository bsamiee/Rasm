internal import CasePaths
internal import Encoding
public import Foundation
internal import Host
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

public struct MappingRefusal: LocalizedError, Hashable, Sendable {
    @CaseDescription public enum Reason: Hashable, Sendable {
        case missing
        case malformed
        case unsupported
        case conflicting
        case unknownName(String)
        case expression(InputMappingError)
        case sizeLimit(Int)
        case script(String)
        case document(String)
    }

    public let path: [String]
    public let reason: Reason

    public var pointer: String { path.map { "/" + $0.replacing("~", with: "~0").replacing("/", with: "~1") }.joined() }
    public var errorDescription: String? { "\(pointer.isEmpty ? "/" : pointer): \(reason)" }

    init(_ path: [String], _ reason: Reason) { (self.path, self.reason) = (path, reason) }
}

struct MappingValue: Sendable {
    let value: JSONValue
    let path: [String]

    init(_ value: JSONValue, at path: [String] = []) { (self.value, self.path) = (value, path) }

    subscript(_ field: MappingField) -> Self? { self[field.rawValue] }

    subscript(_ key: String) -> Self? { value[key].map { Self($0, at: path + [key]) } }

    func contains(_ query: String) -> Bool {
        func matches(_ value: JSONValue) -> Bool {
            switch value {
            case .array(let items): items.contains(where: matches)
            case .object(let fields): fields.contains { $0.key.localizedStandardContains(query) || matches($0.value) }
            case .string(let text): text.localizedStandardContains(query)
            case .bool(let flag): String(flag).localizedStandardContains(query)
            case .integer(let number): String(number).localizedStandardContains(query)
            case .unsignedInteger(let number): String(number).localizedStandardContains(query)
            case .number(let number): String(number).localizedStandardContains(query)
            case .decimal(let number): number.description.localizedStandardContains(query)
            case .null: false
            }
        }
        return matches(value)
    }

    func refusal(_ reason: MappingRefusal.Reason) -> MappingRefusal { MappingRefusal(path, reason) }

    func field(_ key: MappingField) throws(MappingRefusal) -> Self { try field(key.rawValue) }

    func field(_ key: String) throws(MappingRefusal) -> Self { try MappingRefusal.require(self[key], or: MappingRefusal(path + [key], .missing)) }

    func record(allowing keys: Set<MappingField>? = nil) throws(MappingRefusal) -> [String: JSONValue] {
        let fields = try MappingRefusal.require(value.object, or: refusal(.malformed))
        let extra = keys.flatMap { allowed in fields.keys.filter { MappingField(rawValue: $0).map(allowed.contains) != true }.min() }
        try MappingRefusal.require(extra == nil, MappingRefusal(path + [extra ?? ""], .unsupported))
        return fields
    }

    func entries(singleton: Bool = false) throws(MappingRefusal) -> [Self] {
        switch value {
        case .array(let items): return items.enumerated().map { index, item in Self(item, at: path + [String(index)]) }
        default:
            try MappingRefusal.require(singleton, refusal(.malformed))
            return [self]
        }
    }

    var string: String { get throws(MappingRefusal) { try MappingRefusal.require(value.string, or: refusal(.malformed)) } }

    var multiline: String { get throws(MappingRefusal) { try entries(singleton: true).map { item throws(MappingRefusal) in try item.string }.joined(separator: "\n") } }

    var boolean: Bool { get throws(MappingRefusal) { try MappingRefusal.require(value.bool, or: refusal(.malformed)) } }

    var number: Double { get throws(MappingRefusal) { try MappingRefusal.require(value.double, or: refusal(.malformed)) } }

    func integer<T: FixedWidthInteger>(_ type: T.Type = T.self) throws(MappingRefusal) -> T { try MappingRefusal.require(value.whole(as: type), or: refusal(.malformed)) }

    func named<T>(_ lookup: (String) -> T?) throws(MappingRefusal) -> T {
        let name = try string
        return try MappingRefusal.require(lookup(name), or: refusal(.unknownName(name)))
    }

    func choice<T: RawRepresentable>(_ type: T.Type) throws(MappingRefusal) -> T where T.RawValue == String { try named(type.init(rawValue:)) }

    func selected<T: RawRepresentable>(_ type: T.Type, allowing extra: Set<MappingField> = []) throws(MappingRefusal) -> (T, Self) where T.RawValue == String {
        let reserved = Set(extra.map(\.rawValue))
        let keys = try record().keys.filter { !reserved.contains($0) }.sorted()
        let name = try MappingRefusal.require(keys.first, or: refusal(.missing))
        let item = try field(name)
        try MappingRefusal.require(keys.count == 1, item.refusal(.conflicting))
        return try (MappingRefusal.require(type.init(rawValue: name), or: item.refusal(.unsupported)), item)
    }

    var variable: VariableValue {
        get throws(MappingRefusal) {
            switch value {
            case .string(let text): .string(text)
            case .bool(let flag): .boolean(flag)
            default: try .integer(integer())
            }
        }
    }

    var expression: RuleExpression {
        get throws(MappingRefusal) {
            let source = try multiline
            let expression = try Result { () throws(InputMappingError) in try RuleExpression(source) }.mapError { refusal(.expression($0)) }.get()
            try MappingRefusal.require(expression.evaluate(in: RuleContext()) != nil, refusal(.malformed))
            return expression
        }
    }

    var pattern: TextPattern {
        get throws(MappingRefusal) {
            let source = try string
            do { return try TextPattern(source) } catch { throw refusal(.expression(error)) }
        }
    }

    var keyboardType: KeyboardReport.StandardType { get throws(MappingRefusal) { try named { Self.layouts[$0] } } }

    static let layouts: [String: KeyboardReport.StandardType] = ["ansi": .ansi, "iso": .iso, "jis": .jis]

    static let traits: [MappingField: DevicePattern.Trait] = [
        .isKeyboard: .keyboard, .isPointingDevice: .pointer, .isGamePad: .gamePad, .isConsumer: .consumerControl, .isTouchBar: .touchBar, .isBuiltInKeyboard: .builtInKeyboard
    ]

    func device(profile: Bool = false) throws(MappingRefusal) -> DevicePattern {
        let fields: Set<MappingField> = [.vendorID, .productID, .locationID, .deviceAddress, .serialNumber, .transport, .description]
        _ = try record(allowing: fields.union(Self.traits.keys).union(profile ? [.isVirtualDevice] : []))
        try MappingRefusal.require(self[.isVirtualDevice]?.boolean != true, MappingRefusal(path + [MappingField.isVirtualDevice.rawValue], .unsupported))
        let flags = try Self.traits.map { key, trait throws(MappingRefusal) in try (self[key]?.boolean).map { (trait, $0) } }
        let address = try self[.deviceAddress].map { item throws(MappingRefusal) in try MappingRefusal.require(BluetoothDevice.Address(item.string), or: item.refusal(.malformed)) }
        return try DevicePattern(
            vendorID: self[.vendorID]?.integer(), productID: self[.productID]?.integer(), locationID: self[.locationID]?.integer(), address: address, serialNumber: self[.serialNumber]?.string,
            transport: self[.transport]?.string, traits: Dictionary(uniqueKeysWithValues: flags.compactMap(\.self)))
    }

    func patterns(_ key: MappingField) throws(MappingRefusal) -> [TextPattern] { try self[key]?.entries(singleton: true).map { item throws(MappingRefusal) in try item.pattern } ?? [] }

    var inputSource: InputSourcePattern {
        get throws(MappingRefusal) {
            _ = try record(allowing: [.language, .inputSourceID, .inputModeID, .description])
            return try InputSourcePattern(language: self[.language]?.pattern, id: self[.inputSourceID]?.pattern, modeID: self[.inputModeID]?.pattern)
        }
    }

    enum Predicate: String, CaseIterable {
        case application = "frontmost_application"
        case source = "input_source"
        case device
        case present = "device_exists"
        case keyboard = "keyboard_type"
        case changed = "event_changed"
        case expression, variable

        var keys: Set<MappingField> {
            switch self {
            case .application: [.bundleIdentifiers, .filePaths]
            case .source: [.inputSources]
            case .device, .present: [.identifiers]
            case .keyboard: [.keyboardTypes]
            case .changed: [.value]
            case .expression: [.expression]
            case .variable: [.name, .value]
            }
        }
    }

    private static let predicates = Dictionary(uniqueKeysWithValues: Predicate.allCases.flatMap { kind in [(kind.rawValue + "_if", (kind, false)), (kind.rawValue + "_unless", (kind, true))] })

    var conditions: RuleCondition { get throws(MappingRefusal) { try .all(self[.conditions]?.entries().map { item throws(MappingRefusal) in try item.condition } ?? []) } }

    private var condition: RuleCondition {
        get throws(MappingRefusal) {
            let (kind, inverted) = try field(.type).named { Self.predicates[$0] }
            _ = try record(allowing: kind.keys.union([.type, .description]))
            let result: RuleCondition =
                switch kind {
                case .application: try .applicationMatching(.init(identifiers: patterns(.bundleIdentifiers), executables: patterns(.filePaths)))
                case .source: try .any(field(.inputSources).entries(singleton: true).map { item throws(MappingRefusal) in try .inputSourceMatching(item.inputSource) })
                case .device, .present:
                    try .any(
                        field(.identifiers).entries(singleton: true).map { item throws(MappingRefusal) in
                            let selector = try item.device()
                            return kind == .device ? .deviceMatching(selector) : .presentMatching(selector)
                        })
                case .keyboard: try .any(field(.keyboardTypes).entries(singleton: true).map { item throws(MappingRefusal) in try .keyboardType(item.keyboardType) })
                case .changed: try field(.value).boolean ? .changed : .not(.changed)
                case .variable: try .variable(field(.name).string, field(.value).variable)
                case .expression: try .expression(field(.expression).expression)
                }
            return inverted ? result.negated : result
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BluetoothDevice.Address { var spelling: String { bytes.map { [$0].hexEncodedString() }.joined(separator: ":") } }
