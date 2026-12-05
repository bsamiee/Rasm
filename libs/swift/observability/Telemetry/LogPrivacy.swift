package import Logging

// --- [TYPES] ---------------------------------------------------------------------------

package enum LogPrivacy: Int64, Logger.MetadataValueAttributes.Attribute {
    case `private`
    case `public`

    static func of(_ value: Logger.MetadataValue) -> Self {
        switch value {
            case .stringConvertible(is Bool), .stringConvertible(is any BinaryInteger), .stringConvertible(is any BinaryFloatingPoint): .public
            case .string, .stringConvertible, .dictionary, .array: value.attributes[Self.self] ?? .private
        }
    }
}
