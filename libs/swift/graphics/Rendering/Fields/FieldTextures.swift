internal import Concurrency
internal import Containers
package import CoreGraphics
internal import CoreImage
internal import Encoding
internal import Files
package import Foundation
internal import ImageIO
@unsafe @preconcurrency public import Metal
internal import ShadingLayout
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

final class FieldUploads: Sendable {
    enum Version: Hashable, Sendable {
        case file(Stat.Revision)
        case image
        case operation(UUID)
    }

    private enum ImageKey: Hashable, Sendable {
        case page(URL, Stat.Revision, Int)
        case crop(FieldPicture.Source, CGRect)
    }

    private enum Decode: Sendable {
        case ready(CGImage)
        case waiting(Deferred<CGImage, RenderingError>)
        case start(Deferred<CGImage, RenderingError>)
    }

    private struct SampleKey: Hashable, Sendable {
        let source: FieldPicture.Source
        let size: SIMD2<Int>
    }

    private struct Upload: Sendable {
        let texture: any MTLTexture
        let cost: Int
    }

    @TaskLocal static var retained: [FieldPicture: (image: CGImage?, version: Version)] = [:]
    private static let standalone = FieldUploads(limits: .init(images: 0, samples: 0))

    private let images: Mutex<(ready: BoundedCache<ImageKey, CGImage>, loading: [ImageKey: Deferred<CGImage, RenderingError>])>
    private let samples: Mutex<BoundedCache<SampleKey, FieldPicture.Samples>>
    private let uploads: Mutex<BoundedCache<FieldPicture, Upload>>

    init(limits: Renderer.Limits = .init()) {
        let cache = BoundedCache<ImageKey, CGImage>(capacity: limits.images, costLimit: limits.imageBytes) { key, image in
            switch key {
            case .crop(let parent, _): parent.charge(beside: image.byteCount)
            case .page: (image.byteCount, false)
            }
        }
        images = Mutex((ready: cache, loading: [:]))
        samples = Mutex(BoundedCache(capacity: limits.samples, costLimit: limits.sampleBytes) { key, sample in key.source.charge(beside: sample.byteCount) })
        uploads = Mutex(BoundedCache(capacity: limits.images, costLimit: limits.imageBytes) { _, upload in (upload.cost, false) })
    }

    static var current: FieldUploads { Renderer.active?.fieldUploads ?? Renderer.defaultDevice.flatMap(Renderer.sharedUploads(on:)) ?? standalone }

    func resolved(_ picture: FieldPicture) throws(RenderingError) -> (image: CGImage?, version: Version) {
        switch Self.retained[picture] {
        case let retained?: return retained
        case nil: break
        }
        var operation: Version { .operation(SubmissionWaits.current?.pictureOperation ?? UUID()) }
        let version: Version
        let image: CGImage
        switch picture.source {
        case .content, .texture, .made: return (nil, operation)
        case .image(let held): (image, version) = (held, .image)
        case .file(let url):
            (image, version) = try [url].withSecurityScope { () throws(RenderingError) -> (CGImage, Version) in
                let status = url.isFileURL ? (try? url.status()) : nil
                switch status {
                case let file? where file.type == .regular:
                    let stamp = file.revision
                    let page = try decoded(.page(url, stamp, picture.page)) { () throws(RenderingError) in
                        let opened = try RenderingError.catching(
                            url.readRegularFile(maximumBytes: nil, attempts: 1) { data in
                                Result { () throws(RenderingError) in try CGImage.page(picture.page, from: CGImageSourceCreateWithData(data as CFData, nil), at: url) }
                            },
                            as: { (error: FileError) in
                                switch error {
                                case .cancelled: .cancelled
                                default: .unreadable(url)
                                }
                            })
                        let read = try RenderingError.require(opened, or: .unreadable(url))
                        try RenderingError.require(read.revision == stamp, .unreadable(url))
                        return try read.value.get()
                    }
                    return (page, .file(stamp))
                default: return (try CGImage.page(picture.page, from: CGImageSourceCreateWithURL(url as CFURL, nil), at: url), operation)
                }
            }
        }
        let cropped = try picture.region.map { region throws(RenderingError) in
            _ = try region.region(in: SIMD2(image.width, image.height))
            func crop() throws(RenderingError) -> CGImage { try RenderingError.require(image.cropping(to: region), or: .unmet(.region)) }
            return switch version {
            case .operation: try crop()
            case .image, .file: try decoded(.crop(.image(image), region), crop)
            }
        }
        return (cropped ?? image, version)
    }

    private func decoded(_ key: ImageKey, _ load: () throws(RenderingError) -> CGImage) throws(RenderingError) -> CGImage {
        let waits = SubmissionWaits.current
        var lookup: SubmissionWaits.Lookup { .init(key, from: self, as: CGImage.self) }
        let read =
            waits?.found(lookup, as: CGImage.self).map(Decode.ready)
            ?? images.withLock { state -> Decode in
                switch (state.ready[key], state.loading[key]) {
                case (let image?, _): return .ready(image)
                case (nil, let active?): return .waiting(active)
                case (nil, nil):
                    let decoder = Deferred<CGImage, RenderingError>()
                    state.loading[key] = decoder
                    return .start(decoder)
                }
            }
        switch read {
        case .ready(let image): return image
        case .waiting(let decoder):
            switch waits {
            case let waits?: return try waits.value(lookup, requiring: .requiredInput, decoder.value)
            case nil: return try decoder.wait().get()
            }
        case .start(let decoder):
            let result = Result(catching: load)
            decoder.resolve(with: result)
            let displaced = images.withLock { state -> [(key: ImageKey, value: CGImage)] in
                state.loading[key] = nil
                return switch result {
                case .success(let image): state.ready.insert(image, forKey: key).displaced
                case .failure: []
                }
            }
            extendLifetime(displaced)
            return try result.get()
        }
    }

    fileprivate func numbers(in image: CGImage, within most: Int, version: Version) throws(RenderingError) -> FieldPicture.Samples {
        let size = image.sampleSize(within: most)
        func read() throws(RenderingError) -> FieldPicture.Samples { try image.numbers(at: size) }
        return switch version {
        case .operation: try read()
        case .image, .file: try samples.value(forKey: SampleKey(source: .image(image), size: size), orInsert: read)
        }
    }

    fileprivate func texture(for picture: FieldPicture, on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let (held, version) = try resolved(picture)
        let image = try RenderingError.require(held, or: .unmet(.requiredInput))
        func upload() throws(RenderingError) -> any MTLTexture {
            try image.uploaded(to: device, holding: picture.holds) { () throws(RenderingError) in try numbers(in: image, within: .max, version: version) }
        }
        return switch version {
        case .operation: try upload()
        case .image, .file:
            try uploads.value(forKey: .image(image, holds: picture.holds)) { () throws(RenderingError) in
                let texture = try upload()
                return Upload(texture: texture, cost: FieldPicture.Source.image(image).charge(beside: texture.allocatedSize).cost)
            }.texture
        }
    }

    func removeAll() {
        extendLifetime(uploads.withLock { $0.takeAll() })
        extendLifetime(images.withLock { $0.ready.takeAll() })
        extendLifetime(samples.withLock { $0.takeAll() })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldPicture {
    package var part: CGRect? {
        switch source {
        case .image, .file: nil
        case .content, .texture, .made: region
        }
    }

    public func texture(on device: (any MTLDevice)?) throws(RenderingError) -> any MTLTexture {
        switch (source, device) {
        case (.texture(let texture), nil): try sampled(texture)
        case (_, let device?): try texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) }
        default: throw .unmet(.requiredInput)
        }
    }

    package func texture(on device: any MTLDevice, made: (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> any MTLTexture {
        let bound: any MTLTexture
        switch source {
        case .content: throw .unmet(.requiredInput)
        case .texture(let texture): bound = texture
        case .made(let source): bound = try made(source)
        case .image, .file:
            let renderer = try Renderer.current(for: device)
            try RenderingError.require(renderer.device === device, .sameDevice)
            bound = try renderer.fieldUploads.texture(for: self, on: device)
        }
        try RenderingError.require(bound.device === device, .sameDevice)
        return try sampled(bound)
    }

    func sampled(_ bound: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(part == nil, .region)
        try RenderingError.require(bound.textureType == form.textureType, .textureType(form.textureType))
        try RenderingError.require(bound.sampleCount == 1, .sampleCount(1))
        try RenderingError.require(bound.allows(.shaderRead), .textureUsage(.shaderRead))
        return bound
    }

    package func opened() throws(RenderingError) -> CGImage? { try FieldUploads.current.resolved(self).image }

    package func numbers(within most: Int = .max) throws(RenderingError) -> Samples? {
        try RenderingError.require(most > 0, .capacity(1, limit: most))
        let images = FieldUploads.current
        let (image, version) = try images.resolved(self)
        return try image.map { image throws(RenderingError) in try images.numbers(in: image, within: most, version: version) }
    }
}

extension FieldPicture.Source {
    fileprivate func charge(beside bytes: Int) -> (cost: Int, pinned: Bool) {
        let held =
            switch self {
            case .image(let image): image.byteCount
            case .content, .texture, .file, .made: 0
            }
        return (Int(clamping: Int128(held) + Int128(bytes)), false)
    }
}

extension field_picture_form {
    var textureType: MTLTextureType {
        switch self {
        case .single: .type2D
        case .layers: .type2DArray
        case .volume: .type3D
        }
    }
}

extension CGRect {
    package func region(in size: SIMD2<Int>) throws(RenderingError) -> MTLRegion {
        let x = try RenderingError.require(Int(exactly: origin.x), or: .unmet(.region))
        let y = try RenderingError.require(Int(exactly: origin.y), or: .unmet(.region))
        let width = try RenderingError.require(Int(exactly: self.size.width), or: .unmet(.region))
        let height = try RenderingError.require(Int(exactly: self.size.height), or: .unmet(.region))
        try RenderingError.require(x >= 0 && y >= 0 && width > 0 && height > 0 && x < size.x && y < size.y && width <= size.x - x && height <= size.y - y, .region)
        return MTLRegionMake2D(x, y, width, height)
    }
}

extension CGImage {
    private static let samples = CIContext(options: [
        .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .outputPremultiplied: false, .workingFormat: CIFormat.RGBAf.rawValue, .highQualityDownsample: true, .cacheIntermediates: false,
        .useSoftwareRenderer: true
    ])

    package var byteCount: Int { Int(clamping: Int128(bytesPerRow) * Int128(height)) }

    fileprivate static func page(_ index: Int, from source: CGImageSource?, at url: URL) throws(RenderingError) -> CGImage {
        let source = try RenderingError.require(source, or: .unreadable(url))
        try RenderingError.require((0..<CGImageSourceGetCount(source)).contains(index), .unreadable(url))
        let options = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldAllowFloat: true] as CFDictionary
        let raw = try RenderingError.require(CGImageSourceCreateImageAtIndex(source, index, options), or: .unreadable(url))
        try RenderingError.require(CGImageSourceGetStatusAtIndex(source, index) == .statusComplete, .unreadable(url))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        return try RenderingError.require(raw.oriented(orientation), or: .unreadable(url))
    }

    private func oriented(_ orientation: CGImagePropertyOrientation) -> CGImage? {
        switch orientation {
        case .up: return self
        default:
            let page = CIImage(cgImage: self, options: [.colorSpace: NSNull()]).oriented(orientation)
            return Self.samples.createCGImage(page, from: page.extent, format: .RGBAf, colorSpace: colorSpace?.model == .rgb ? colorSpace : CGColorSpaceCreateDeviceRGB())
        }
    }

    fileprivate func sampleSize(within most: Int) -> SIMD2<Int> {
        switch width {
        case ...(most / height): return SIMD2(width, height)
        default:
            let share = (Double(most) / Double(width) / Double(height)).squareRoot()
            let down = min(most, max(Int(Double(height) * share), 1))
            return SIMD2(min(most / down, max(Int(Double(width) * share), 1)), down)
        }
    }

    fileprivate func numbers(at size: SIMD2<Int>) throws(RenderingError) -> FieldPicture.Samples {
        let stride = MemoryLayout<SIMD4<Float>>.stride
        let count = size.x * size.y
        try RenderingError.require(count <= Int.max / stride, .capacity(count, limit: Int.max / stride))
        let bounds = CGRect(x: 0, y: 0, width: size.x, height: size.y)
        let image = CIImage(cgImage: self, options: [.colorSpace: NSNull()])
        let scaled = image.transformed(by: CGAffineTransform(scaleX: bounds.width / CGFloat(width), y: bounds.height / CGFloat(height)))
        var texels = [SIMD4<Float>](repeating: .zero, count: count)
        texels.withUnsafeMutableBytes { bytes in
            unsafe Self.samples.render(scaled, toBitmap: bytes.baseAddress.unsafelyUnwrapped, rowBytes: size.x * stride, bounds: bounds, format: .RGBAf, colorSpace: nil)
        }
        return FieldPicture.Samples(texels: texels, width: size.x)
    }

    fileprivate func uploaded(
        to device: any MTLDevice, holding content: field_picture_content, reading samples: () throws(RenderingError) -> FieldPicture.Samples
    ) throws(RenderingError) -> any MTLTexture {
        let format: MTLPixelFormat = content == .color ? .rgba16Float : .rgba32Float
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        let failed = RenderingError.unavailable(.bitmapContext(width: width, height: height))
        let region = MTLRegionMake2D(0, 0, width, height)
        switch content {
        case .color:
            let space = try RenderingError.require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB), or: failed)
            let form = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little)
            let bits = MemoryLayout<Float16>.size * UInt8.bitWidth
            let context = try unsafe RenderingError.require(CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: form), or: failed)
            defer { extendLifetime(context) }
            context.setBlendMode(.copy)
            context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = try unsafe RenderingError.require(context.data, or: failed)
            unsafe texture.replace(region: region, mipmapLevel: 0, withBytes: bytes, bytesPerRow: context.bytesPerRow)
        case .data:
            let sample = try samples()
            sample.texels.withUnsafeBytes { bytes in unsafe texture.replace(region: region, mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: bytes.count / height) }
        }
        return texture
    }
}
