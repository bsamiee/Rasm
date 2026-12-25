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

private func parts(of value: Any) -> (values: [Any], separator: String, isOrdered: Bool)? {
    switch value {
    case let errors as [any Error]: (errors, "\n", true)
    case let list as [Any?]: (list.compactMap(\.self), ", ", true)
    case let set as Set<AnyHashable>: (set.map(\.base), ", ", false)
    case let fields as [AnyHashable: Any]: (fields.map { ($0.key.base, $0.value) }, ", ", false)
    default:
        switch Mirror(reflecting: value) {
        case let tuple where tuple.displayStyle == .tuple: (tuple.children.map(\.value), " ", true)
        default: nil
        }
    }
}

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
        case (let error as any Error, _): message(of: error)
        case (let duration as Duration, _): duration.formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .narrow).locale(Locale(identifier: "en")))
        case (_, let (values, separator, isOrdered)?): (isOrdered ? values.compactMap(text) : values.compactMap(text).sorted()).joined(separator: separator)
        case (let described as any CustomStringConvertible, nil): described.description
        case (let raw as any RawRepresentable, nil): String(describing: raw.rawValue)
        case (_, nil): String(describing: value)
        }
    return text.isEmpty ? nil : text
}

private func isEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
    func matches<Value: Equatable>(_ value: Value) -> Bool { rhs as? Value == value }
    return switch (lhs, rhs) {
    case (let value as any Equatable, _): matches(value)
    case (let error as any Error, let other as any Error): type(of: error) == type(of: other) && message(of: error) == message(of: other)
    case (let value?, let other?): parts(of: value).flatMap { parts in Encoding::parts(of: other).map { parts.values.elementsEqual($0.values, by: isEqual) } } ?? false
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

private func stated(by error: any Error) -> String? {
    let isFoundation = type(of: error) is NSError.Type || error is any CustomNSError
    return (error as? any LocalizedError)?.errorDescription ?? (isFoundation ? error.localizedDescription : nil)
}

func message(of error: any Error) -> String {
    switch error {
    case let failure as any DomainError: failure.errorDescription ?? failure.reason.description
    default:
        stated(by: error).map { stated in [stated, (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " ") }
            ?? String(describing: error)
    }
}
