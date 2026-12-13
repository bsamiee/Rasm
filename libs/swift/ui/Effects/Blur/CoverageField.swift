public import CoreGraphics
@unsafe @preconcurrency public import Metal
internal import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CoverageField: Equatable, Sendable {
    public enum ImageFit: UInt8, Equatable, Sendable {
        case stretch
        case contain
        case cover
    }

    public struct Raster: Sendable {
        public enum Channel: UInt32, Sendable {
            case red
            case green
            case blue
            case alpha
        }

        public enum Values: Sendable {
            case coverage
            case signedDistance(featherInTexels: Float = 1)
        }

        public let texture: any MTLTexture
        public let pixelExtent: CGRect
        public let fit: ImageFit
        public let channel: Channel
        public let values: Values

        public init(_ texture: any MTLTexture, pixelExtent: CGRect, fit: ImageFit = .stretch, channel: Channel? = nil, values: Values = .coverage) {
            self.texture = texture
            self.pixelExtent = pixelExtent
            self.fit = fit
            self.values = values
            let defaultChannel: Channel =
                switch values {
                case .signedDistance: .red
                case .coverage: texture.pixelFormat.defaultCoverageChannel
                }
            self.channel = channel ?? defaultChannel
        }

        internal func geometry() throws(RenderingError) -> SIMD4<Float> {
            let size = pixelExtent.size
            let origin = pixelExtent.origin
            let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
            try RenderingError.require(size.width > 0 && size.height > 0 && pixelExtent.integral == pixelExtent && bounds.contains(pixelExtent), .region)
            return SIMD4(Float(origin.x), Float(origin.y), Float(size.width), Float(size.height))
        }
    }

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

    internal var layout: (geometry: SIMD4<Float>, control: SIMD4<Float>, image: Image?) {
        let (kind, geometry, detail, image): (Float, SIMD4<Float>, SIMD2<Float>, Image?) =
            switch source {
            case .constant(let opacity): (0, SIMD4(opacity, 0, 0, 0), .zero, nil)
            case .linear(let start, let end): (1, SIMD4(Float(start.x), Float(start.y), Float(end.x), Float(end.y)), .zero, nil)
            case .roundedRectangle(let center, let extent, let radius, let feather):
                (2, SIMD4(Float(center.x), Float(center.y), Float(max(extent.width, 0)), Float(max(extent.height, 0))), SIMD2(Float(max(radius, 0)), Float(max(feather, 0))), nil)
            case .image(let image, let fit): (3, .zero, SIMD2(Float(fit.rawValue), 0), image)
            }
        return (geometry, SIMD4(kind, inverted ? 1 : 0, detail.x, detail.y), image)
    }

    internal var binding: (arguments: [Shader.Argument], image: Shader.Argument?) {
        let (shape, control, image) = layout
        return ([.float4(shape.x, shape.y, shape.z, shape.w), .float4(control.x, control.y, control.z, control.w)], image.map(Shader.Argument.image))
    }
}

extension MTLPixelFormat {
    internal var defaultCoverageChannel: CoverageField.Raster.Channel {
        switch self {
        case .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r16Unorm, .r16Snorm, .r16Float, .r32Float, .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg16Unorm, .rg16Snorm, .rg16Float, .rg32Float: .red
        default: .alpha
        }
    }
}
