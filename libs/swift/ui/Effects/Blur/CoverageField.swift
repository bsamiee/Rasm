public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CoverageField: Equatable, Sendable {
    public enum ImageFit: UInt8, Equatable, Sendable { case stretch, contain, cover }

    public enum Source: Equatable, Sendable {
        case constant(Float)
        case linear(start: UnitPoint, end: UnitPoint)
        case roundedRectangle(center: UnitPoint, halfExtent: CGSize, radius: CGFloat, feather: CGFloat)
        case image(Image, fit: ImageFit = .stretch)
    }

    public var source: Source
    public var inverted: Bool

    public init(_ source: Source = .constant(1), inverted: Bool = false) {
        self.source = source
        self.inverted = inverted
    }

    internal var binding: (arguments: [Shader.Argument], image: Shader.Argument?) {
        let (kind, geometry, detail, image): (Float, SIMD4<Float>, SIMD2<Float>, Shader.Argument?) =
            switch source {
            case .constant(let opacity): (0, SIMD4(opacity, 0, 0, 0), .zero, nil)
            case .linear(let start, let end): (1, SIMD4(Float(start.x), Float(start.y), Float(end.x), Float(end.y)), .zero, nil)
            case .roundedRectangle(let center, let extent, let radius, let feather):
                (2, SIMD4(Float(center.x), Float(center.y), Float(max(extent.width, 0)), Float(max(extent.height, 0))), SIMD2(Float(max(radius, 0)), Float(max(feather, 0))), nil)
            case .image(let image, let fit): (3, .zero, SIMD2(Float(fit.rawValue), 0), .image(image))
            }
        return ([.float4(geometry.x, geometry.y, geometry.z, geometry.w), .float4(kind, inverted ? 1 : 0, detail.x, detail.y)], image)
    }
}
