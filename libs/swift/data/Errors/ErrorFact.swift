internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorFactFormattable {
    func formattedFact() -> String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func formatErrorFact<T>(_ value: T) -> String? {
    let text: String? =
        switch value {
            case let formattable as any ErrorFactFormattable:
                formattable.formattedFact()
            case let error as any ModuleError:
                error.errorDescription ?? String(describing: error)
            case let status as any StatusCode:
                status.name
            case let reason as any ErrorReason:
                reason.formattedDescription
            case let error as NSError where type(of: value) is NSError.Type || value is any CustomNSError || (value as? any LocalizedError)?.errorDescription != nil:
                switch error.userInfo[NSDebugDescriptionErrorKey] as? String {
                    case let detail? where !detail.isEmpty && !error.localizedDescription.isEmpty: "\(error.localizedDescription) \(detail)"
                    case let detail? where !detail.isEmpty: detail
                    default: error.localizedDescription
                }
            case let tuple as (Any, Any):
                joinTupleFacts(tuple.0, tuple.1)
            case let tuple as (Any, Any, Any):
                joinTupleFacts(tuple.0, tuple.1, tuple.2)
            case let tuple as (Any, Any, Any, Any):
                joinTupleFacts(tuple.0, tuple.1, tuple.2, tuple.3)
            default:
                String(describing: value)
        }
    return text.flatMap { rendered in rendered.isEmpty ? nil : rendered }
}

private func joinTupleFacts(_ elements: Any...) -> String? {
    let parts = elements.compactMap { element in formatErrorFact(element) }
    return parts.isEmpty ? nil : parts.joined(separator: " ")
}

public func extractUnderlyingErrors<T>(_ value: T) -> [any Error] {
    switch value {
        case let error as any Error: [error]
        case let errors as [any Error]: errors
        default: []
    }
}

extension Duration: ErrorFactFormattable {
    public func formattedFact() -> String? {
        formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .narrow).locale(Locale(identifier: "en")))
    }
}

extension Optional: ErrorFactFormattable {
    public func formattedFact() -> String? {
        switch self {
            case .some(let wrapped): formatErrorFact(wrapped)
            case .none: nil
        }
    }
}

extension Array: ErrorFactFormattable {
    public func formattedFact() -> String? {
        let parts: [String] = compactMap { element in formatErrorFact(element) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

extension Set: ErrorFactFormattable {
    public func formattedFact() -> String? {
        let parts: [String] = compactMap { element in formatErrorFact(element) }.sorted()
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

extension Dictionary: ErrorFactFormattable {
    public func formattedFact() -> String? {
        let parts: [String] = compactMap { entry in
            let rendered = [formatErrorFact(entry.key), formatErrorFact(entry.value)].compactMap(\.self)
            return rendered.isEmpty ? nil : rendered.joined(separator: " ")
        }
        .sorted()
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
