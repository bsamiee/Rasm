internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Foundation
public import ImageIO
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct RasterRevision: Hashable, Sendable {
    struct ID: Hashable, Sendable {
        let value: UUID
        let level: UInt16

        init(value: UUID = UUID(), level: UInt16 = 0) { (self.value, self.level) = (value, level) }
    }

    private let id: ID
    public let bounds: CGRect
    public let colorSpace: CGColorSpace?
    public let layout: BitmapLayout
    public let auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage]
    private let tags: Data?
    private let renderRegion: @Sendable (CGRect) -> CIImage

    init(
        id: ID = ID(), bounds: CGRect, colorSpace: CGColorSpace?, layout: BitmapLayout, tags: Data? = nil, auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:],
        renderRegion: @escaping @Sendable (CGRect) -> CIImage
    ) {
        (self.id, self.bounds, self.colorSpace, self.layout) = (id, bounds, colorSpace, layout)
        (self.tags, self.auxiliaryImages, self.renderRegion) = (tags, auxiliaryImages, renderRegion)
    }

    public init(
        _ image: CIImage, metadata: CGImageMetadata? = nil, auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:], layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil
    ) throws(RenderingError) {
        try self.init(
            bounds: image.extent.finitePixelExtent().integral, colorSpace: colorSpace ?? image.colorSpace, layout: layout ?? BitmapLayout(holding: image),
            tags: metadata.flatMap { metadata in CGImageMetadataCreateXMPData(metadata, nil) as Data? }, auxiliaryImages: auxiliaryImages
        ) { region in image.cropped(to: region) }
    }

    public init(_ image: CGImage) {
        let source = CIImage(cgImage: image)
        self.init(bounds: source.extent, colorSpace: image.colorSpace, layout: BitmapLayout(holding: source)) { region in source.cropped(to: region) }
    }

    public init(_ picture: ImageTexture, layout: BitmapLayout? = nil) throws(RenderingError) { try self.init(picture.image(), layout: layout) }

    public var metadata: CGImageMetadata? { tags.flatMap { tags in CGImageMetadataCreateFromXMPData(tags as CFData) } }

    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // --- [PIXELS]

    public func image(in region: CGRect? = nil) -> CIImage {
        switch pixelBounds(in: region) {
        case let clipped where clipped.hasFinitePixels:
            let image = renderRegion(clipped)
            return image.extent == clipped ? image : image.composited(over: CIImage(color: .clear).cropped(to: clipped))
        default: return .empty()
        }
    }

    func pixelBounds(in region: CGRect?) -> CGRect { region.map { $0.hasFinitePixels ? bounds.intersection($0.integral) : .null } ?? bounds }

    public func edited(layout: BitmapLayout? = nil, _ change: (CIImage) throws(RenderingError) -> CIImage) throws(RenderingError) -> Self {
        let image = try change(image())
        let extent = try image.extent.finitePixelExtent().integral
        return Self(
            bounds: extent, colorSpace: colorSpace, layout: layout ?? BitmapLayout(self.layout.depth), tags: tags, auxiliaryImages: extent == bounds ? auxiliaryImages : [:]
        ) { region in image.cropped(to: region) }
    }

    // --- [BITMAPS]

    @concurrent public func preview(
        longestSide: Int, in region: CGRect? = nil, layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil, context: CIContext? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.checkCancellation()
        let image = try image(in: region).fitted(longestSide: longestSide).image
        let (layout, space) = stored(image, as: layout, in: colorSpace)
        return try await (context ?? ImagingContextCache.displayP3(for: layout)).cgImage(
            of: image, in: image.extent, format: layout.ciFormat, colorSpace: space, calculatesHDRStats: layout.isFloating, within: memory)
    }

    func stored(_ image: CIImage, as stated: BitmapLayout?, in colorSpace: CGColorSpace?) -> (layout: BitmapLayout, space: CGColorSpace) {
        var layout = stated ?? self.layout
        let own: CGColorSpace? =
            switch (self.colorSpace, layout.isFloating) {
            case (let source?, false) where source.model == (layout.isGray ? .monochrome : .rgb): CGColorSpaceCreateCopyWithStandardRange(source)
            case (let source?, true) where source.model == .rgb && !layout.isGray: CGColorSpaceCreateExtendedLinearized(source)
            default: nil
            }
        let space = colorSpace ?? own ?? layout.colorSpace
        (layout.isGray, layout.isOpaque) = (layout.isGray && space.model == .monochrome, image.isOpaque)
        return (layout, space)
    }
}
