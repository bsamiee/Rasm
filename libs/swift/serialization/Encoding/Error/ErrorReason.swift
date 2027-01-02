internal import Algorithms
internal import Foundation

// --- [VALUES] --------------------------------------------------------------------------

private let briefDuration: Duration.UnitsFormatStyle = .units(allowed: [.milliseconds, .microseconds, .nanoseconds], width: .narrow).locale(Locale(languageCode: .english))
private let elapsedTime: Duration.UnitsFormatStyle = .units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .narrow).locale(Locale(languageCode: .english))

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: CustomStringConvertible, names: named(description)) public macro CaseDescription() = #externalMacro(module: "EncodingMacros", type: "CaseDescriptionMacro")

public struct ErrorReason: CustomStringConvertible, Equatable, Sendable {
    public let name: String
    private let payload: [(any Sendable)?]
    private let isAggregate: Bool

    public init(_ name: String, _ payload: [(any Sendable)?] = []) { (self.name, self.payload, isAggregate) = (name, payload, false) }
    public init(_ name: String, aggregating errors: [any Error]) { (self.name, payload, isAggregate) = (name, errors, true) }

    public var values: [String] { payload.compactMap { $0.flatMap(text) } }
    public var underlyingErrors: [any Error] { payload.flatMap(errors) }
    public var description: String { sentence(stating: values) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.isAggregate == rhs.isAggregate && lhs.name == rhs.name && lhs.payload.elementsEqual(rhs.payload, by: isEqual) }

    func sentence(stating values: [String]) -> String { isAggregate ? values.joined(separator: "\n") : words(in: name) + (values.isEmpty ? "" : " " + values.joined(separator: ", ")) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Error {
    public var userMessage: String {
        let failure = self as NSError
        return [failure.localizedDescription, failure.localizedRecoverySuggestion].compactMap(\.self).joined(separator: " ")
    }

    package var encodedMessage: String {
        switch self {
        case let failure as any DomainError: return failure.errorDescription ?? failure.reason.description
        case let failure as DecodingError: return failure.fieldDescription
        case let failure as EncodingError: return CodingError.encoding(failure).describingField(failure.context?.debugDescription ?? localizedDescription)
        default:
            let description = (self as? any LocalizedError)?.errorDescription ?? (hasFoundationDomain ? localizedDescription : nil)
            return description.map { stated in [stated, (self as NSError).userInfo[NSDebugDescriptionErrorKey] as? String].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " ") }
                ?? String(describing: self)
        }
    }

    var hasFoundationDomain: Bool { type(of: self) is NSError.Type || self is any CustomNSError }
}

private func tuple(_ value: Any) -> Mirror.Children? {
    switch Mirror(reflecting: value) {
    case let mirror where mirror.displayStyle == .tuple: mirror.children
    default: nil
    }
}

private func parts(of value: Any) -> (values: [Any?], separator: String, ordered: Bool)? {
    switch value {
    case let errors as [any Error]: (errors, "\n", true)
    case let list as [Any?]: (list, ", ", true)
    case let set as Set<AnyHashable>: (set.map(\.base), ", ", false)
    case let fields as [AnyHashable: Any]: (fields.map { key, value in (key.base, value) }, ", ", false)
    default: tuple(value).map { ($0.map(\.value), " ", true) }
    }
}

private func errors(in value: Any?) -> [any Error] {
    switch value {
    case let error as any Error: [error]
    case nil, is Duration, is String, is any Numeric, is Bool: []
    case let item?:
        parts(of: item).map { parts in
            parts.ordered
                ? parts.values.flatMap(errors)
                : parts.values.compactMap { entry -> (name: String, errors: [any Error])? in
                    let causes = errors(in: entry)
                    return causes.isEmpty ? nil : (entry.flatMap(text) ?? "", causes)
                }.sorted { first, second in first.name < second.name }.flatMap(\.errors)
        } ?? []
    }
}

private func text(of value: Any) -> String? {
    let rendered: String =
        switch value {
        case Optional<Any>.none: ""
        case let error as any Error: error.encodedMessage
        case let duration as Duration: duration.formatted(duration != .zero && (.milliseconds(-1)...(.milliseconds(1))).contains(duration) ? briefDuration : elapsedTime)
        case let string as String: string
        case let number as any Numeric: String(describing: number)
        case let flag as Bool: flag.description
        default:
            parts(of: value).map { parts in
                let texts = parts.values.compactMap { $0.flatMap(text) }
                return (parts.ordered ? texts : texts.sorted()).joined(separator: parts.separator)
            } ?? description(of: value)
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

private func isEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
    func matches<Value: Equatable>(_ value: Value) -> Bool { rhs as? Value == value }
    return switch (lhs, rhs) {
    case (nil, nil): true
    case (.some, nil), (nil, .some): false
    case (let value?, let other?) where type(of: value) != type(of: other): false
    case (let value as any Equatable, _): matches(value)
    case (let error as any DomainError, let other as any DomainError): type(of: error) is AnyClass ? error as AnyObject === other as AnyObject : error.reason == other.reason
    case (let error as DecodingError, let other as DecodingError): error.matches(other)
    case (let error as EncodingError, let other as EncodingError):
        switch (error, other) {
        case (.invalidValue(let a, let left), .invalidValue(let b, let right)):
            left.codingPath.elementsEqual(right.codingPath, by: sameKey) && left.debugDescription == right.debugDescription && isEqual(left.underlyingError, right.underlyingError) && isEqual(a, b)
        @unknown default: false
        }
    case (let error as any Error, let other as any Error): error.encodedMessage == other.encodedMessage
    case (let fields as [AnyHashable: Any], let others as [AnyHashable: Any]): fields.count == others.count && fields.allSatisfy { key, value in others[key].map { isEqual(value, $0) } == true }
    case (let list as [Any?], let others as [Any?]): list.elementsEqual(others, by: isEqual)
    case (let value?, let other?):
        tuple(value).flatMap { left in tuple(other).map { right in left.elementsEqual(right) { first, second in isEqual(first.value, second.value) } } }
            ?? (description(of: value) == description(of: other))
    }
}

extension DecodingError {
    fileprivate func matches(_ other: Self) -> Bool {
        func sameContext(_ left: Context, _ right: Context) -> Bool {
            left.codingPath.elementsEqual(right.codingPath, by: sameKey) && left.debugDescription == right.debugDescription && isEqual(left.underlyingError, right.underlyingError)
        }
        return switch (self, other) {
        case (.typeMismatch(let a, let left), .typeMismatch(let b, let right)), (.valueNotFound(let a, let left), .valueNotFound(let b, let right)): a == b && sameContext(left, right)
        case (.keyNotFound(let a, let left), .keyNotFound(let b, let right)): sameKey(a, b) && sameContext(left, right)
        case (.dataCorrupted(let left), .dataCorrupted(let right)): sameContext(left, right)
        default: false
        }
    }
}

private func words(in name: String) -> String {
    let rest = name.indices.adjacentPairs().lazy.map { before, index in
        let (previous, current) = (name[before], name[index])
        let next = name.index(after: index)
        let opensWord = previous.isNumber != current.isNumber || current.isUppercase && (!previous.isUppercase || next != name.endIndex && name[next].isLowercase)
        return (opensWord ? " " : "") + current.lowercased()
    }
    return (name.first?.lowercased() ?? "") + rest.joined()
}
