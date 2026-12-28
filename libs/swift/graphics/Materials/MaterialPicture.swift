@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Foundation
internal import ImageIO
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct MaterialPicture: Hashable, Sendable {
    let picture: FieldPicture
    let isMipmapped: Bool
    private let changed: Date?

    init(_ picture: FieldPicture, isMipmapped: Bool) { (self.picture, self.isMipmapped, changed) = (picture, isMipmapped, picture.fileURL?.changed) }
}

struct UsedPicture: Sendable { weak var texture: (any MTLTexture)? }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @concurrent public func picture(at url: URL, isColor: Bool, isMipmapped: Bool = true) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try await binding(of: .file(url, holds: isColor ? .color : .data), isMipmapped: isMipmapped)
    }

    func binding(of picture: FieldPicture, isMipmapped: Bool = true) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        switch picture.source {
        case .texture(let texture): return MaterialProgram.ImageBinding(texture)
        case .file, .image, .content, .made:
            let key = MaterialPicture(picture, isMipmapped: isMipmapped)
            return MaterialProgram.ImageBinding(
                try await pictures.prepare(key) { [self] () async throws(RenderingError) in
                    switch used.withLock({ held in held[key]?.texture }) {
                    case let texture?: return texture
                    case nil:
                        let texture = try await imaging.texture(of: picture, isMipmapped: isMipmapped)
                        used.withLock { held in held = held.filter { _, other in other.texture != nil }.merging([key: UsedPicture(texture: texture)]) { _, latest in latest } }
                        return texture
                    }
                })
        }
    }
}

extension ImagingQueue {
    fileprivate func texture(of picture: FieldPicture, isMipmapped: Bool) async throws(RenderingError) -> any MTLTexture {
        let isColor = picture.holds == .color
        let (name, image, layout) = try await picture.opened(isColor: isColor)
        let bounds = try image.extent.finitePixelExtent()
        let isEncoded = isColor && layout.depth == .byte && image.colorSpace?.name == CGColorSpace.sRGB
        let isSingle = !isColor && layout.isGray && layout.isOpaque
        let format: MTLPixelFormat = isEncoded ? .rgba8Unorm : isColor ? .rgba16Float : layout.metalFormat
        let space: PixelColorSpace? = isEncoded ? .sRGB : isColor ? .extendedLinearSRGB : nil
        let filters = device.supports32BitFloatFiltering || ![.r32Float, .rgba32Float].contains(format)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: bounds.width, height: bounds.height, mipmapped: isMipmapped && filters)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite, .renderTarget], .private)
        try admit(descriptor, holding: name)
        let texture = try device.texture(descriptor)
        try await ciContext.render(isColor && layout.depth == .float ? image.heldToHalf : image, to: texture, bounds: bounds.integral, on: commandQueue) { destination in
            destination.colorSpace = space?.cgColorSpace
            destination.alphaMode = isSingle ? .none : .unpremultiplied
            destination.isFlipped = true
        }
        let shown = try texture.viewed(as: isEncoded ? .rgba8Unorm_srgb : format, isSingle: isSingle)
        let passes = try MipPyramid(isEncoded ? shown : texture).reductions()
        _ = try await passes.isEmpty ? nil : Renderer.shared(for: device).run(passes)
        return shown
    }

    private func admit(_ descriptor: MTLTextureDescriptor, holding name: String) throws(RenderingError) {
        let extent = device.maximumTexture2DExtent
        try RenderingError.require(
            max(descriptor.width, descriptor.height) <= extent, .outside(1...Double(extent)),
            stating: "\(name) is \(descriptor.width) by \(descriptor.height) pixels, and this GPU takes \(extent) a side")
        let (bytes, room) = (device.heapTextureSizeAndAlign(descriptor: descriptor).size, PixelBudget.memory.bytes)
        try RenderingError.require(
            bytes <= room, .outside(0...Double(room)),
            stating: "\(name) takes \(bytes.formatted(.byteCount(style: .memory))) on the GPU, and a picture gets up to \(room.formatted(.byteCount(style: .memory))) here")
    }
}

extension FieldPicture {
    fileprivate func opened(isColor: Bool) async throws(RenderingError) -> (name: String, image: CIImage, layout: BitmapLayout) {
        let options: [CIImageOption: Any] = isColor ? [.applyOrientationProperty: true] : [.applyOrientationProperty: true, .colorSpace: NSNull()]
        switch source {
        case .file(let url) where page != 0 || ["ai", "pdf"].contains(url.pathExtension.lowercased()):
            let revision = try await ImageSource.file(url).revision(at: page)
            return (url.lastPathComponent, revision.image(), revision.layout)
        case .file(let url):
            switch CIImage(contentsOf: url, options: options) {
            case let image?: return (url.lastPathComponent, image, BitmapLayout(stating: image.properties))
            case nil: throw .unreadable(url)
            }
        case .image(let drawn): return ("The image", CIImage(cgImage: drawn, options: options), BitmapLayout(holding: CIImage(cgImage: drawn)))
        case .content, .made, .texture: throw .unmet(.requiredInput)
        }
    }
}

extension BitmapLayout {
    fileprivate init(stating facts: [String: Any]) {
        let depth = Depth(bits: facts[kCGImagePropertyDepth as String] as? Int ?? UInt32.bitWidth, isFloating: facts[kCGImagePropertyIsFloat as String] as? Bool ?? false)
        self.init(
            depth, isGray: facts[kCGImagePropertyColorModel as String] as? String == kCGImagePropertyColorModelGray as String, isOpaque: facts[kCGImagePropertyHasAlpha as String] as? Bool != true)
    }
}

extension CIImage {
    fileprivate var heldToHalf: CIImage {
        let (most, filter) = (CGFloat(Float16.greatestFiniteMagnitude), CIFilter.colorClamp())
        filter.inputImage = self
        filter.minComponents = CIVector(x: -most, y: -most, z: -most, w: 0)
        filter.maxComponents = CIVector(x: most, y: most, z: most, w: 1)
        return filter.outputImage ?? self
    }
}

extension MTLTexture {
    fileprivate func viewed(as format: MTLPixelFormat, isSingle: Bool) throws(RenderingError) -> any MTLTexture {
        let swizzle = isSingle ? MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .one) : MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .alpha)
        switch makeTextureView(pixelFormat: format, textureType: .type2D, levels: 0..<mipmapLevelCount, slices: 0..<1, swizzle: swizzle) {
        case let view?: return view
        case nil: throw .unavailable(.texture(width: width, height: height))
        }
    }
}
