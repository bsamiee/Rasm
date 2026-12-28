internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
public import Foundation
internal import ImageIO
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class PictureCache: Sendable {
    struct Source: Hashable, Sendable {
        let picture: FieldPicture
        var isMipmapped = true
    }

    private struct Texels {
        enum Depth {
            case byte
            case short
            case half
            case float

            init(bits: Int, isFloat: Bool) {
                self =
                    switch (bits, isFloat) {
                    case (...8, _): .byte
                    case (...16, false): .short
                    case (...16, true): .half
                    case (_, _): .float
                    }
            }
        }

        let depth: Depth
        let isSingle: Bool

        init(_ properties: [String: Any]) {
            depth = Depth(bits: properties[kCGImagePropertyDepth as String] as? Int ?? Float.bitWidth, isFloat: properties[kCGImagePropertyIsFloat as String] as? Bool ?? false)
            isSingle =
                properties[kCGImagePropertyColorModel as String] as? String == kCGImagePropertyColorModelGray as String && properties[kCGImagePropertyHasAlpha as String] as? Bool != true
        }

        init(_ image: CGImage) {
            depth = Depth(bits: image.bitsPerComponent, isFloat: image.bitmapInfo.component == .float)
            isSingle = image.colorSpace?.model == .monochrome && [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        }

        var format: MTLPixelFormat {
            switch (depth, isSingle) {
            case (.byte, true): .r8Unorm
            case (.byte, false): .rgba8Unorm
            case (.short, true): .r16Unorm
            case (.short, false): .rgba16Unorm
            case (.half, true): .r16Float
            case (.half, false): .rgba16Float
            case (.float, true): .r32Float
            case (.float, false): .rgba32Float
            }
        }
    }

    private struct Key: Hashable, Sendable {
        let source: Source
        let modified: Date?
    }

    private struct Held: Sendable {
        weak var texture: (any MTLTexture)?

        var binding: MaterialProgram.ImageBinding? { texture.map { held in MaterialProgram.ImageBinding(held) } }
    }

    private let queue: any MTLCommandQueue
    private let context: CIContext
    private let pictures = Mutex<[Key: Held]>([:])
    private let decoding = SharedTasks<Key, MaterialProgram.ImageBinding, RenderingError>()

    init(on device: any MTLDevice) throws(RenderingError) {
        queue =
            switch device.makeCommandQueue() {
            case let queue?: queue
            case nil: throw RenderingError.unavailable(.commandQueue)
            }
        context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAf.rawValue])
    }

    func picture(_ source: Source) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        switch source.picture.fileURL {
        case nil: try await decoded(source)
        case let url?: try await kept(source, at: url)
        }
    }

    private func kept(_ source: Source, at url: URL) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        let key = Key(source: source, modified: Self.modified(url))
        return switch pictures.withLock({ held in held[key]?.binding }) {
        case let binding?: binding
        case nil:
            try await decoding.value(for: key) { [self] () async throws(RenderingError) in
                let binding = try await decoded(source)
                let entry = Held(texture: binding.texture)
                pictures.withLock { held in held = held.filter { _, other in other.binding != nil }.merging([key: entry]) { _, latest in latest } }
                return binding
            }
        }
    }

    private func decoded(_ source: Source) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try RenderingError.checkCancellation()
        let isColor = source.picture.holds == .color
        let options: [CIImageOption: Any] = isColor ? [.applyOrientationProperty: true] : [.applyOrientationProperty: true, .colorSpace: NSNull()]
        let (name, image, texels): (String, CIImage, Texels)
        switch source.picture.source {
        case .file(let url):
            switch CIImage(contentsOf: url, options: options) {
            case let read?: (name, image, texels) = (url.lastPathComponent, read, Texels(read.properties))
            case nil: throw .unreadableImage(url)
            }
        case .image(let drawn): (name, image, texels) = ("The image", CIImage(cgImage: drawn, options: options), Texels(drawn))
        case .texture(let texture): return MaterialProgram.ImageBinding(texture)
        case .content, .made: throw .unmet(.requiredInput)
        }
        let bounds = try image.extent.finitePixelExtent()
        let isEncoded = isColor && texels.depth == .byte && image.colorSpace?.name == CGColorSpace.sRGB
        let (format, space): (MTLPixelFormat, PixelColorSpace?) =
            switch (isColor, isEncoded) {
            case (_, true): (.rgba8Unorm, .sRGB)
            case (true, false): (.rgba16Float, .extendedLinearSRGB)
            case (false, false): (texels.format, nil)
            }
        let filters = queue.device.supports32BitFloatFiltering || ![.r32Float, .rgba32Float].contains(format)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: bounds.width, height: bounds.height, mipmapped: source.isMipmapped && filters)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        try admit(descriptor, holding: name)
        let texture = try queue.device.texture(descriptor)
        let isSingle = !isColor && texels.isSingle
        try await context.render(isColor && texels.depth == .float ? Self.bounded(image) : image, to: texture, bounds: bounds.integral, on: queue) { destination in
            destination.colorSpace = space?.cgColorSpace
            destination.alphaMode = isSingle ? .none : .unpremultiplied
            destination.isFlipped = true
        }
        let view = texture.makeTextureView(
            pixelFormat: isEncoded ? .rgba8Unorm_srgb : format, textureType: .type2D, levels: 0..<texture.mipmapLevelCount, slices: 0..<1,
            swizzle: isSingle ? MTLTextureSwizzleChannels(red: .red, green: .red, blue: .red, alpha: .one) : MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .alpha))
        let shown =
            switch view {
            case let view?: view
            case nil: throw RenderingError.unavailable(.texture(width: bounds.width, height: bounds.height))
            }
        switch texture.mipmapLevelCount {
        case 1: ()
        default: try await reduce(isEncoded ? shown : texture)
        }
        return MaterialProgram.ImageBinding(shown)
    }

    private func admit(_ descriptor: MTLTextureDescriptor, holding name: String) throws(RenderingError) {
        let (side, extent) = (max(descriptor.width, descriptor.height), queue.device.maximumTexture2DExtent)
        switch side <= extent {
        case true: ()
        case false:
            throw .refused(
                RenderingError.Refusal(.outside(1...Double(extent)), stating: "\(name) is \(descriptor.width) by \(descriptor.height) pixels, and this GPU takes \(extent) a side"))
        }
        let (bytes, room) = (queue.device.heapTextureSizeAndAlign(descriptor: descriptor).size, PixelBudget.memory.bytes)
        switch bytes <= room {
        case true: ()
        case false:
            throw .refused(
                RenderingError.Refusal(
                    .outside(0...Double(room)),
                    stating: "\(name) takes \(bytes.formatted(.byteCount(style: .memory))) on the GPU, and a picture gets up to \(room.formatted(.byteCount(style: .memory))) here"))
        }
    }

    private static func bounded(_ image: CIImage) -> CIImage {
        let (most, filter) = (CGFloat(Float16.greatestFiniteMagnitude), CIFilter.colorClamp())
        filter.inputImage = image
        filter.minComponents = CIVector(x: -most, y: -most, z: -most, w: 0)
        filter.maxComponents = CIVector(x: most, y: most, z: most, w: 1)
        return filter.outputImage ?? image
    }

    private func reduce(_ texture: any MTLTexture) async throws(RenderingError) {
        let commands =
            switch queue.makeCommandBuffer() {
            case let commands?: commands
            case nil: throw RenderingError.unavailable(.commandBuffer(0))
            }
        switch commands.makeBlitCommandEncoder() {
        case let encoder?:
            encoder.generateMipmaps(for: texture)
            encoder.endEncoding()
        case nil: throw RenderingError.unavailable(.computeEncoder)
        }
        commands.commit()
        await commands.completed()
        switch commands.error {
        case let failure?: throw .renderFailed(failure as NSError)
        case nil: ()
        }
    }

    private static func modified(_ url: URL) -> Date? {
        switch url.isFileURL {
        case true: (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
        case false: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    @concurrent public func picture(at url: URL, isColor: Bool, isMipmapped: Bool = true) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try await pictures.picture(PictureCache.Source(picture: .file(url, holds: isColor ? .color : .data), isMipmapped: isMipmapped))
    }
}
