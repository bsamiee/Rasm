public import CoreFoundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct InterfaceMetrics: Codable, Sendable, Equatable {
    public let itemSpacing: CGFloat?
    public let contentPadding: CGFloat?
    public let cornerRadius: CGFloat?

    public init(itemSpacing: CGFloat? = nil, contentPadding: CGFloat? = nil, cornerRadius: CGFloat? = nil) {
        self.itemSpacing = itemSpacing.flatMap { Self.isValid($0) ? $0 : nil }
        self.contentPadding = contentPadding.flatMap { Self.isValid($0) ? $0 : nil }
        self.cornerRadius = cornerRadius.flatMap { Self.isValid($0) ? $0 : nil }
    }

    public init(from decoder: any Decoder) throws {
        try validateThemeFields(CodingKeys.self, in: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)

        func decodeMetric(_ key: CodingKeys) throws -> CGFloat? {
            let value = try fields.decodeIfPresent(CGFloat.self, forKey: key)
            if let value, !Self.isValid(value) {
                throw DecodingError.dataCorruptedError(
                    forKey: key,
                    in: fields,
                    debugDescription: "Metric must be finite and nonnegative.",
                )
            }
            return value
        }

        itemSpacing = try decodeMetric(.itemSpacing)
        contentPadding = try decodeMetric(.contentPadding)
        cornerRadius = try decodeMetric(.cornerRadius)
    }

    public var surfaceShape: ConcentricRectangle {
        ConcentricRectangle(corners: cornerRadius.map { .fixed($0) } ?? .concentric)
    }

    public func borderWidth(in environment: EnvironmentValues) -> CGFloat {
        environment.pixelLength * (environment.colorSchemeContrast == .increased ? 2 : 1)
    }

    func merging(over inherited: Self?) -> Self {
        Self(
            itemSpacing: itemSpacing ?? inherited?.itemSpacing,
            contentPadding: contentPadding ?? inherited?.contentPadding,
            cornerRadius: cornerRadius ?? inherited?.cornerRadius,
        )
    }

    private static func isValid(_ value: CGFloat) -> Bool { value.isFinite && value >= 0 }
}
