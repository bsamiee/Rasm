package import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case subject, reason, values, message
}

package protocol ModuleError: CustomNSError, Encodable, LocalizedError {
    associatedtype Reason: Sendable

    var subject: String { get }
    var reason: Reason { get }
}

extension ModuleError {
    // --- [TEXT]

    private func fact(_ value: Any) -> String? {
        let mirror = Mirror(reflecting: value)
        let separator: String? =
            switch mirror.displayStyle {
                case .optional, .tuple: " "
                case .collection, .set, .dictionary: ", "
                default: nil
            }
        let parts: [String] = separator == nil ? [] : mirror.children.compactMap { (child: Mirror.Child) -> String? in fact(child.value) }
        let ordered: [String] = mirror.displayStyle == .dictionary ? parts.sorted() : parts
        let localized: Bool = type(of: value) is NSError.Type || value is any CustomNSError || (value as? any LocalizedError)?.errorDescription != nil
        let text: String =
            switch (value, separator) {
                case (let duration as Duration, _): duration.formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .narrow))
                case (let nested as any ModuleError, _): nested.errorDescription ?? String(describing: nested)
                case (let status as any StatusCode, _): status.name
                case (let error as NSError, _) where localized:
                    [error.localizedDescription, error.userInfo[NSDebugDescriptionErrorKey] as? String].compactMap(\.self).joined(separator: " ")
                case (_, let separator?): ordered.joined(separator: separator)
                case (_, nil) where mirror.displayStyle == .enum && !(value is any CustomStringConvertible): stated(value).text
                case (_, nil): String(describing: value)
            }
        return text.isEmpty ? nil : text
    }

    private func stated(_ value: Any) -> (label: String, values: [String], text: String) {
        let held: Mirror.Child? = Mirror(reflecting: value).children.first
        let payload: Mirror? = held.map { (held: Mirror.Child) -> Mirror in Mirror(reflecting: held.value) }
        let facts: [Any] =
            switch (held, payload) {
                case (_, let payload?) where payload.displayStyle == .tuple: payload.children.map(\.value)
                case (let held?, _): [held.value]
                case (nil, _): []
            }
        let label: String = held?.label ?? String(describing: value)
        let words: String = label.replacing(/\p{Lu}/) { (capital: Regex<Substring>.Match) -> String in " " + capital.output.lowercased() }
        let values: [String] = facts.compactMap { (value: Any) -> String? in fact(value) }
        return (label, values, values.isEmpty ? words : "\(words) \(values.joined(separator: ", "))")
    }

    package var errorDescription: String? { "\(subject) \(stated(reason).text)" }

    // --- [ENCODING]

    package func encode(to encoder: any Encoder) throws {
        let (label, values, text): (String, [String], String) = stated(reason)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(String(describing: Self.self), forKey: .tag)
        try fields.encode(subject, forKey: .subject)
        try fields.encode(label, forKey: .reason)
        try fields.encode(values, forKey: .values)
        try fields.encode(errorDescription ?? "\(subject) \(text)", forKey: .message)
    }
}
