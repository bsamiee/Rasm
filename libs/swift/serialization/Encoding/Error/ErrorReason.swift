internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: CustomStringConvertible, names: named(description)) public macro CaseDescription() = #externalMacro(module: "EncodingMacros", type: "CaseDescriptionMacro")

public struct ErrorReason: CustomStringConvertible, Equatable, Sendable {
    public let name: String
    private let payload: [(any Sendable)?]
    private let isAggregate: Bool

    public init(_ name: String, _ payload: [(any Sendable)?] = []) { (self.name, self.payload, isAggregate) = (name, payload, false) }

    public init(_ name: String, aggregating errors: [any Error]) { (self.name, payload, isAggregate) = (name, errors, true) }

    public var values: [String] { payload.compactMap { $0.flatMap(text) } }

    public var underlyingErrors: [any Error] { payload.flatMap { $0.map(errors) ?? [] } }

    public var description: String { sentence(stating: values) }

    var aggregated: [(any Sendable)?]? { isAggregate ? payload : nil }

    func sentence(stating values: [String]) -> String {
        isAggregate ? values.joined(separator: "\n") : words(in: name) + (values.isEmpty ? "" : " " + values.joined(separator: ", "))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.isAggregate == rhs.isAggregate && lhs.name == rhs.name && lhs.payload.elementsEqual(rhs.payload, by: isEqual) }
}

private struct Parts {
    private let values: [Any?]
    private let separator: String
    private let isOrdered: Bool

    init?(_ value: Any) {
        switch value {
        case let errors as [any Error]: (values, separator, isOrdered) = (errors, "\n", true)
        case let list as [Any?]: (values, separator, isOrdered) = (list, ", ", true)
        case let set as Set<AnyHashable>: (values, separator, isOrdered) = (set.map(\.base), ", ", false)
        case let fields as [AnyHashable: Any]: (values, separator, isOrdered) = (fields.map { ($0.key.base, $0.value) }, ", ", false)
        default:
            switch Mirror(reflecting: value) {
            case let tuple where tuple.displayStyle == .tuple: (values, separator, isOrdered) = (tuple.children.map(\.value), " ", true)
            default: return nil
            }
        }
    }

    var rendered: String {
        let texts = values.compactMap { $0.flatMap(text) }
        return (isOrdered ? texts : texts.sorted()).joined(separator: separator)
    }

    var causes: [any Error] {
        let groups = values.compactMap(\.self).map { (value: $0, errors: errors(in: $0)) }.filter { !$0.errors.isEmpty }
        return (isOrdered ? groups : groups.sorted { left, right in (text(of: left.value) ?? "") < (text(of: right.value) ?? "") }).flatMap(\.errors)
    }

    func matches(_ other: Self) -> Bool { isOrdered && other.isOrdered && values.elementsEqual(other.values, by: isEqual) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func errors(in value: Any) -> [any Error] {
    switch value {
    case let error as any Error: [error]
    case is Duration, is String, is any Numeric, is Bool: []
    default: Parts(value)?.causes ?? []
    }
}

private func text(of value: Any) -> String? {
    let rendered: String =
        switch value {
        case Optional<Any>.none: ""
        case let error as any Error: error.encodedMessage
        case let duration as Duration: text(of: duration)
        case let string as String: string
        case let number as any Numeric: String(describing: number)
        case let flag as Bool: flag.description
        default: Parts(value)?.rendered ?? description(of: value)
        }
    return rendered.isEmpty ? nil : rendered
}

private func description(of value: Any) -> String {
    switch value {
    case let described as any CustomStringConvertible: described.description
    case let raw as any RawRepresentable: String(describing: raw.rawValue)
    default: String(describing: value)
    }
}

private func text(of duration: Duration) -> String {
    let isBrief = duration != .zero && (.milliseconds(-1)...(.milliseconds(1))).contains(duration)
    let units: Set<Duration.UnitsFormatStyle.Unit> = isBrief ? [.milliseconds, .microseconds, .nanoseconds] : [.hours, .minutes, .seconds, .milliseconds]
    return duration.formatted(.units(allowed: units, width: .narrow).locale(Locale(identifier: "en")))
}

private func isEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
    func matches<Value: Equatable>(_ value: Value) -> Bool { rhs as? Value == value }
    return switch (lhs, rhs) {
    case (let value?, let other?) where type(of: value) != type(of: other): false
    case (let value as any Equatable, _): matches(value)
    case (let error as any Error, let other as any Error): error.encodedMessage == other.encodedMessage
    case (let fields as [AnyHashable: Any], let others as [AnyHashable: Any]):
        fields.count == others.count && fields.allSatisfy { key, value in others[key].map { isEqual(value, $0) } == true }
    case (let value?, let other?):
        switch (Parts(value), Parts(other)) {
        case (let left?, let right?): left.matches(right)
        case (nil, nil): description(of: value) == description(of: other)
        case (.some, nil), (nil, .some): false
        }
    case (nil, nil): true
    case (.some, nil), (nil, .some): false
    }
}

private func words(in name: String) -> String {
    let characters = Array(name)
    return characters.indices.map { index in
        let (current, next) = (characters[index], characters.dropFirst(index + 1).first)
        let opensWord = characters.prefix(index).last.map { previous in previous.isNumber != current.isNumber || (current.isUppercase && (!previous.isUppercase || next?.isLowercase == true)) }
        return (opensWord == true ? " " : "") + current.lowercased()
    }.joined()
}

extension Error {
    var hasFoundationDomain: Bool { type(of: self) is NSError.Type || self is any CustomNSError }

    package var encodedMessage: String {
        switch self {
        case let failure as any DomainError: return failure.errorDescription ?? failure.reason.description
        default:
            let description = (self as? any LocalizedError)?.errorDescription ?? (hasFoundationDomain ? localizedDescription : nil)
            return description.map { stated in [stated, (self as NSError).userInfo[NSDebugDescriptionErrorKey] as? String].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " ") }
                ?? String(describing: self)
        }
    }
}
