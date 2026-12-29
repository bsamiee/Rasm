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

    func sentence(stating values: [String]) -> String {
        isAggregate ? values.joined(separator: "\n") : ([words(in: name)] + (values.isEmpty ? [] : [values.joined(separator: ", ")])).joined(separator: " ")
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name && lhs.payload.elementsEqual(rhs.payload, by: isEqual) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func parts(of value: Any) -> (values: [Any], separator: String)? {
    switch value {
    case let errors as [any Error]: (errors, "\n")
    case let list as [Any?]: (list.compactMap(\.self), ", ")
    case let set as Set<AnyHashable>: (sorted(set.map(\.base)), ", ")
    case let fields as [AnyHashable: Any]: (sorted(fields.map { ($0.key.base, $0.value) }), ", ")
    default:
        switch Mirror(reflecting: value) {
        case let tuple where tuple.displayStyle == .tuple: (tuple.children.map(\.value), " ")
        default: nil
        }
    }
}

private func sorted(_ values: [Any]) -> [Any] { values.map { value in (value: value, text: text(of: value) ?? "") }.sorted { first, second in first.text < second.text }.map(\.value) }

private func errors(in value: Any) -> [any Error] {
    switch value {
    case let error as any Error: [error]
    default: parts(of: value)?.values.flatMap(errors) ?? []
    }
}

private func text(of value: Any) -> String? {
    let text: String =
        switch (value, parts(of: value)) {
        case (Optional<Any>.none, _): ""
        case (let error as any Error, _): error.encodedMessage
        case (let duration as Duration, _): text(of: duration)
        case (_, let (values, separator)?): values.compactMap(text).joined(separator: separator)
        case (let described as any CustomStringConvertible, nil): described.description
        case (let raw as any RawRepresentable, nil): String(describing: raw.rawValue)
        case (_, nil): String(describing: value)
        }
    return text.isEmpty ? nil : text
}

private func text(of duration: Duration) -> String {
    let isBrief = duration != .zero && (.milliseconds(-1)...(.milliseconds(1))).contains(duration)
    let units: Set<Duration.UnitsFormatStyle.Unit> = isBrief ? [.milliseconds, .microseconds, .nanoseconds] : [.hours, .minutes, .seconds, .milliseconds]
    return duration.formatted(.units(allowed: units, width: .narrow).locale(Locale(identifier: "en")))
}

private func isEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
    func matches<Value: Equatable>(_ value: Value) -> Bool { rhs as? Value == value }
    return switch (lhs, rhs) {
    case (let value as any Equatable, _): matches(value)
    case (let error as any Error, let other as any Error): type(of: error) == type(of: other) && error.encodedMessage == other.encodedMessage
    case (let value?, let other?):
        switch (parts(of: value), parts(of: other)) {
        case (let left?, let right?): left.values.elementsEqual(right.values, by: isEqual)
        case (nil, _), (_, nil): type(of: value) == type(of: other) && text(of: value) == text(of: other)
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
