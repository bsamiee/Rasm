internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ErrorFactFormattable { func formattedFact() -> String? }

// --- [OPERATIONS] ----------------------------------------------------------------------

public func formatErrorFact(_ value: Any?) -> String? {
    let text: String? = value.flatMap { value in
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
        default: tupleElements(value).map { $0.compactMap { formatErrorFact($0.value) }.joined(separator: " ") } ?? String(describing: value)
        }
    }
    return text.flatMap { rendered in rendered.isEmpty ? nil : rendered }
}

private func formatRawRepresentable<Value: RawRepresentable>(_ value: Value) -> String? { value.rawValue is Value ? nil : formatErrorFact(value.rawValue) }

private func tupleElements(_ value: Any) -> Mirror.Children? {
    switch Mirror(reflecting: value) {
    case let mirror where mirror.displayStyle == .tuple: mirror.children
    default: nil
    }
}

public func extractUnderlyingErrors(_ value: Any?) -> [any Error] {
    switch value {
    case let error as any Error: [error]
    case let errors as [any Error]: errors
    case let value?: tupleElements(value)?.flatMap { extractUnderlyingErrors($0.value) } ?? []
    case nil: []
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
