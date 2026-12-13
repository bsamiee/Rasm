internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorFactFormattable { func formattedFact() -> String? }

// --- [OPERATIONS] ----------------------------------------------------------------------

public func formatErrorFact<T>(_ value: T) -> String? {
    let text: String? =
        switch value {
        case let formattable as any ErrorFactFormattable: formattable.formattedFact()
        case let error as any ModuleError: error.errorDescription ?? error.reason.formattedDescription
        case let status as any StatusCode: status.name
        case let reason as any ErrorReason: reason.formattedDescription
        case let error as NSError where type(of: value) is NSError.Type || value is any CustomNSError || (value as? any LocalizedError)?.errorDescription != nil:
            switch error.userInfo[NSDebugDescriptionErrorKey] as? String {
            case let detail? where !detail.isEmpty && !error.localizedDescription.isEmpty: "\(error.localizedDescription) \(detail)"
            case let detail? where !detail.isEmpty: detail
            default: error.localizedDescription
            }
        case let convertible as any CustomStringConvertible: convertible.description
        case let raw as any RawRepresentable: formatRawRepresentable(raw)
        case let (first, second) as (Any, Any): [formatErrorFact(first), formatErrorFact(second)].compactMap(\.self).joinedFact(separator: " ")
        case let (first, second, third) as (Any, Any, Any): [formatErrorFact(first), formatErrorFact(second), formatErrorFact(third)].compactMap(\.self).joinedFact(separator: " ")
        case let (first, second, third, fourth) as (Any, Any, Any, Any):
            [formatErrorFact(first), formatErrorFact(second), formatErrorFact(third), formatErrorFact(fourth)].compactMap(\.self).joinedFact(separator: " ")
        case let (first, second, third, fourth, fifth) as (Any, Any, Any, Any, Any):
            [formatErrorFact(first), formatErrorFact(second), formatErrorFact(third), formatErrorFact(fourth), formatErrorFact(fifth)].compactMap(\.self).joinedFact(separator: " ")
        case let (first, second, third, fourth, fifth, sixth) as (Any, Any, Any, Any, Any, Any):
            [formatErrorFact(first), formatErrorFact(second), formatErrorFact(third), formatErrorFact(fourth), formatErrorFact(fifth), formatErrorFact(sixth)].compactMap(\.self).joinedFact(
                separator: " ")
        default: String(describing: value)
        }
    return text.flatMap { rendered in rendered.isEmpty ? nil : rendered }
}

private func formatRawRepresentable<Value: RawRepresentable>(_ value: Value) -> String? { value.rawValue is Value ? nil : formatErrorFact(value.rawValue) }

public func extractUnderlyingErrors<T>(_ value: T) -> [any Error] {
    switch value {
    case let error as any Error: [error]
    case let errors as [any Error]: errors
    case let (first, second) as (Any, Any): extractUnderlyingErrors(first) + extractUnderlyingErrors(second)
    case let (first, second, third) as (Any, Any, Any): [first, second, third].flatMap(extractUnderlyingErrors)
    case let (first, second, third, fourth) as (Any, Any, Any, Any): [first, second, third, fourth].flatMap(extractUnderlyingErrors)
    default: []
    }
}

extension Sequence<String> {
    func joinedFact(separator: String) -> String? {
        let text = joined(separator: separator)
        return text.isEmpty ? nil : text
    }
}

extension Duration: ErrorFactFormattable {
    public func formattedFact() -> String? { formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .narrow).locale(Locale(identifier: "en"))) }
}

extension Optional: ErrorFactFormattable {
    public func formattedFact() -> String? {
        switch self {
        case .some(let wrapped): formatErrorFact(wrapped)
        case .none: nil
        }
    }
}

extension Array: ErrorFactFormattable { public func formattedFact() -> String? { compactMap { element in formatErrorFact(element) }.joinedFact(separator: ", ") } }

extension Set: ErrorFactFormattable { public func formattedFact() -> String? { compactMap { element in formatErrorFact(element) }.sorted().joinedFact(separator: ", ") } }

extension Dictionary: ErrorFactFormattable {
    public func formattedFact() -> String? {
        compactMap { entry in [formatErrorFact(entry.key), formatErrorFact(entry.value)].compactMap(\.self).joinedFact(separator: " ") }.sorted().joinedFact(separator: ", ")
    }
}
