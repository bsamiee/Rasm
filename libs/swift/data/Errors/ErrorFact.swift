internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorFactFormattable { func formattedFact() -> String? }

// --- [OPERATIONS] ----------------------------------------------------------------------

public func formatErrorFact<T>(_ value: T) -> String? {
    let text: String? =
        switch value {
        case let formattable as any ErrorFactFormattable: formattable.formattedFact()
        case let error as any ModuleError: error.errorDescription ?? String(describing: error)
        case let status as any StatusCode: status.name
        case let reason as any ErrorReason: reason.formattedDescription
        case let error as NSError where type(of: value) is NSError.Type || value is any CustomNSError || (value as? any LocalizedError)?.errorDescription != nil:
            switch error.userInfo[NSDebugDescriptionErrorKey] as? String {
            case let detail? where !detail.isEmpty && !error.localizedDescription.isEmpty: "\(error.localizedDescription) \(detail)"
            case let detail? where !detail.isEmpty: detail
            default: error.localizedDescription
            }
        default:
            switch Mirror(reflecting: value) {
            case let mirror where mirror.displayStyle == .tuple && !mirror.children.isEmpty: mirror.children.compactMap { child in formatErrorFact(child.value) }.joinedFact(separator: " ")
            default: String(describing: value)
            }
        }
    return text.flatMap { rendered in rendered.isEmpty ? nil : rendered }
}

public func extractUnderlyingErrors<T>(_ value: T) -> [any Error] {
    switch value {
    case let error as any Error: [error]
    case let errors as [any Error]: errors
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
