internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
public import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class PictureCache: Sendable {
    struct Source: Hashable, Sendable {
        let url: URL
        let isColor: Bool
        var isMipmapped = false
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
        let key = Key(source: source, modified: Self.modified(source.url))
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
        let options: [CIImageOption: Any] = source.isColor ? [.applyOrientationProperty: true] : [.applyOrientationProperty: true, .colorSpace: NSNull()]
        let image =
            switch CIImage(contentsOf: source.url, options: options) {
            case let image?: image
            case nil: throw RenderingError.unreadableImage(source.url)
            }
        let bounds = try image.extent.finitePixelExtent()
        let format: MTLPixelFormat = source.isColor && image.contentHeadroom == 1 ? .rgba16Float : .rgba32Float
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: bounds.width, height: bounds.height, mipmapped: source.isMipmapped)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        let texture = try queue.device.texture(descriptor)
        try await context.render(image, to: texture, bounds: bounds.integral, on: queue) { destination in
            destination.colorSpace = source.isColor ? PixelColorSpace.extendedLinearSRGB.cgColorSpace : nil
            destination.alphaMode = .unpremultiplied
            destination.isFlipped = true
        }
        switch texture.mipmapLevelCount {
        case 1: ()
        default: try await reduce(texture)
        }
        return MaterialProgram.ImageBinding(texture)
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
    @concurrent public func picture(at url: URL, isColor: Bool, isMipmapped: Bool = false) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try await pictures.picture(PictureCache.Source(url: url, isColor: isColor, isMipmapped: isMipmapped))
    }
}
