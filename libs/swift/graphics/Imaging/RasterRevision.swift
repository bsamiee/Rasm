internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency public import CoreImage
internal import Encoding
internal import Foundation
public import ImageIO
public import Rendering
internal import ShadingLayout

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
    private let source: CIImage

    init(source: CIImage, id: ID = ID(), bounds: CGRect, colorSpace: CGColorSpace?, layout: BitmapLayout, tags: Data? = nil, auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:]) {
        (self.source, self.id, self.bounds, self.colorSpace, self.layout) = (source, id, bounds, colorSpace, layout)
        (self.tags, self.auxiliaryImages) = (tags, auxiliaryImages)
    }

    public init(
        _ image: CIImage, metadata: CGImageMetadata? = nil, auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:], layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil
    ) throws(RenderingError) {
        try self.init(
            source: image, bounds: image.extent.finitePixelExtent().integral, colorSpace: colorSpace ?? image.colorSpace, layout: layout ?? BitmapLayout(holding: image),
            tags: metadata.flatMap { metadata in CGImageMetadataCreateXMPData(metadata, nil) as Data? }, auxiliaryImages: auxiliaryImages)
    }

    public init(_ image: CGImage) { self.init(image, holds: .color) }

    init(_ image: CGImage, holds content: field_picture_content, orientation: CGImagePropertyOrientation = .up, tags: Data? = nil, auxiliaryImages: [AuxiliaryImageKind: AuxiliaryImage] = [:]) {
        let options: [CIImageOption: Any] = content == .color ? [:] : [.colorSpace: NSNull()]
        let source = CIImage(cgImage: image, options: options).oriented(orientation)
        self.init(source: source, bounds: source.extent, colorSpace: content == .color ? image.colorSpace : nil, layout: BitmapLayout(holding: image), tags: tags, auxiliaryImages: auxiliaryImages)
    }

    public init(_ picture: ImageTexture, layout: BitmapLayout? = nil) throws(RenderingError) { try self.init(picture.image(), layout: layout ?? picture.layout, colorSpace: picture.colorSpace) }

    public var metadata: CGImageMetadata? { tags.flatMap { tags in CGImageMetadataCreateFromXMPData(tags as CFData) } }

    public static func == (left: Self, right: Self) -> Bool { left.id == right.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // --- [PIXELS]

    public func image(in topLeftRegion: CGRect? = nil) -> CIImage { rendered(in: bounds.selecting(topLeftRegion)) }

    func rendered(in extent: CGRect) -> CIImage {
        switch extent {
        case source.extent: return source
        case _ where extent.hasFinitePixels:
            let image = source.cropped(to: extent)
            return image.extent == extent ? image : image.composited(over: CIImage(color: .clear).cropped(to: extent))
        default: return .empty()
        }
    }

    public func edited(layout: BitmapLayout? = nil, isRegistered: Bool = true, _ change: (CIImage) throws(RenderingError) -> CIImage) throws(RenderingError) -> Self {
        try replacing(with: change(image()), layout: layout, isRegistered: isRegistered)
    }

    func replacing(with image: CIImage, layout: BitmapLayout? = nil, isRegistered: Bool = true) throws(RenderingError) -> Self {
        let extent = try image.extent.finitePixelExtent().integral
        let companions = isRegistered && extent == bounds ? auxiliaryImages : [:]
        return Self(source: image, bounds: extent, colorSpace: colorSpace, layout: layout ?? BitmapLayout(self.layout.depth), tags: tags, auxiliaryImages: companions)
    }

    func spread(over target: CGRect, keeping shown: CGRect) -> Self {
        let scale = CGAffineTransform(scaleX: target.width / bounds.width, y: target.height / bounds.height)
        let reduced = shown.applying(scale.inverted()).integral
        let (left, bottom): (CGFloat, CGFloat) = (shown.minX > target.minX ? 1 : 0, shown.minY > target.minY ? 1 : 0)
        let (right, top): (CGFloat, CGFloat) = (shown.maxX < target.maxX ? 1 : 0, shown.maxY < target.maxY ? 1 : 0)
        let interior = CGRect(x: reduced.minX + left, y: reduced.minY + bottom, width: reduced.width - left - right, height: reduced.height - bottom - top)
        let image = image().cropped(to: interior).clampedToExtent().transformed(by: scale).cropped(to: target)
        return Self(source: image, bounds: target, colorSpace: colorSpace, layout: layout, tags: tags, auxiliaryImages: auxiliaryImages)
    }

    // --- [BITMAPS]

    @concurrent public func preview(
        longestSide: Int, in topLeftRegion: CGRect? = nil, layout: BitmapLayout? = nil, colorSpace: CGColorSpace? = nil, context: CIContext? = nil, within memory: PixelBudget = .memory
    ) async throws(RenderingError) -> CGImage { try await preview(longestSide: longestSide, in: topLeftRegion, layout: layout, colorSpace: colorSpace, context: context, within: memory, holding: nil) }

    func preview(
        longestSide: Int, in topLeftRegion: CGRect?, layout: BitmapLayout?, colorSpace: CGColorSpace?, context: CIContext?, within memory: PixelBudget, holding reservation: Reservation?
    ) async throws(RenderingError) -> CGImage {
        try RenderingError.checkCancellation()
        let (layout, space) = try stored(as: layout, in: colorSpace)
        let renderer = context ?? ImageResources.bitmapContext(for: layout)
        let fitted = try image(in: topLeftRegion).fitted(longestSide: longestSide).image
        let image = try await layout.holdsHighlights(in: space) ? fitted : measured(fitted, compressing: true, by: renderer)
        return try await renderer.cgImage(of: image, in: image.extent, format: layout.ciFormat, colorSpace: space, calculatesHDRStats: layout.isFloating, within: memory, holding: reservation)
    }

    func measured(_ image: CIImage, compressing: Bool, by context: CIContext) async throws(RenderingError) -> CIImage {
        let isKnown = !layout.isFloating || (1...Float.greatestFiniteMagnitude).contains(image.contentHeadroom)
        let statistics = try await isKnown ? image : ImageResources.bitmaps.run(on: .global(qos: .userInitiated)) { context.calculateHDRStats(for: image) }
        let measured = try RenderingError.require(statistics, or: .renderFailed(nil))
        return try compressing && measured.contentHeadroom > 1 ? PixelContract.sdr.mapHighlights(measured, using: .compress(sourceHeadroom: measured.contentHeadroom)) : measured
    }

    func stored(
        as stated: BitmapLayout?, in colorSpace: CGColorSpace?, over background: CGColor? = nil, requiresFloat: Bool = false
    ) throws(RenderingError) -> (layout: BitmapLayout, space: CGColorSpace) {
        var layout = stated ?? (requiresFloat ? self.layout.floating : self.layout)
        try RenderingError.require(!requiresFloat || layout.isFloating, .parameters)
        let selected: CGColorSpace? =
            switch (colorSpace, self.colorSpace?.base) {
            case (let explicit?, _): explicit.base
            case (nil, let source?) where source.supportsOutput && source.model == (layout.isGray ? .monochrome : .rgb):
                layout.isFloating ? CGColorSpaceCreateExtendedLinearized(source) : CGColorSpaceCreateCopyWithStandardRange(source)
            default: nil
            }
        let space = selected ?? layout.colorSpace
        let isGray = space.model == .monochrome
        let model = "A \(layout.isGray ? "gray" : "color") layout stores no pixels of this color space"
        try RenderingError.require(space.supportsOutput && (isGray || space.model == .rgb), .unsupported, at: "colorSpace", stating: model)
        try RenderingError.require(stated == nil || layout.isGray == isGray, .unfit, at: "colorSpace", stating: model)
        try RenderingError.require(
            !layout.isOpaque || self.layout.isOpaque || background != nil, .unfit, at: "layout", stating: "An opaque layout drops the transparency of this picture without a background under it")
        layout.isGray = isGray
        return (layout, space)
    }
}
