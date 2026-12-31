public import Logging

// --- [TYPES] ---------------------------------------------------------------------------

public enum LogPrivacy: Int64, Logger.MetadataValueAttributes.Attribute {
    case `private`
    case `public`

    static func of(_ value: Logger.MetadataValue) -> Self {
        switch (value.attributes[Self.self], value) {
        case (let policy?, _): policy
        case (nil, .stringConvertible(is Bool)), (nil, .stringConvertible(is any BinaryInteger)), (nil, .stringConvertible(is any BinaryFloatingPoint)): .public
        case (nil, .array(let values)): values.allSatisfy { of($0) == .public } ? .public : .private
        case (nil, .dictionary(let fields)): fields.values.allSatisfy { of($0) == .public } ? .public : .private
        case (nil, .string), (nil, .stringConvertible): .private
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Logger.MetadataValue.StringInterpolation {
    public mutating func appendInterpolation(_ value: some Any, privacy: LogPrivacy) { appendInterpolation(value) { attributes in attributes[LogPrivacy.self] = privacy } }
}
