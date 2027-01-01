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

internal import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

final class FieldUploads: Sendable {
    enum Version: Hashable, Sendable {
        case file(Stat)
        case image
        case operation(UUID)
    }

    private enum ImageKey: Hashable, Sendable {
        case page(URL, Stat, Int)
        case crop(FieldPicture.Source, CGRect)
    }

    private struct SampleKey: Hashable, Sendable {
        let source: FieldPicture.Source
        let size: SIMD2<Int>
    }

    private struct Upload: Sendable { let texture: any MTLTexture }

    @TaskLocal static var retained: [FieldPicture: (image: CGImage?, version: Version)] = [:]

    private let images: Mutex<BoundedCache<ImageKey, CGImage>>
    private let samples: Mutex<BoundedCache<SampleKey, FieldPicture.Samples>>
    private let decoders: Mutex<BoundedCache<ImageKey, OSAllocatedUnfairLock<Void>>>
    private let uploads: Mutex<BoundedCache<FieldPicture, Upload>>

    init(limits: Renderer.Limits = .init()) {
        images = Mutex(
            BoundedCache(capacity: limits.images, costLimit: limits.imageBytes) { key, image in
                switch key {
                case .crop(let parent, _): parent.charge(beside: image.byteCount)
                case .page: (image.byteCount, false)
                }
            })
        samples = Mutex(BoundedCache(capacity: limits.samples, costLimit: limits.sampleBytes) { key, sample in key.source.charge(beside: sample.byteCount) })
        decoders = Mutex(BoundedCache(capacity: limits.images))
        uploads = Mutex(BoundedCache(capacity: limits.images, costLimit: limits.imageBytes) { key, upload in key.source.charge(beside: upload.texture.allocatedSize) })
    }

    static var current: FieldUploads { Renderer.active?.fieldUploads ?? FieldUploads() }

    func resolved(_ picture: FieldPicture) throws(RenderingError) -> (image: CGImage?, version: Version) {
        switch Self.retained[picture] {
        case let retained?: return retained
        case nil: break
        }
        var operation: Version { .operation(SubmissionWaits.current?.pictureOperation ?? UUID()) }
        let version: Version
        let image: CGImage?
        switch picture.source {
        case .content, .texture, .made: return (nil, operation)
        case .image(let held): (image, version) = (held, .image)
        case .file(let url):
            (image, version) = try [url].withSecurityScope { () throws(RenderingError) -> (CGImage, Version) in
                let before = try? url.status()?.contentVersion
                @Sendable func load() throws(RenderingError) -> CGImage {
                    let source = try RenderingError.require(CGImageSourceCreateWithURL(url as CFURL, nil), or: .unreadable(url))
                    try RenderingError.require((0..<CGImageSourceGetCount(source)).contains(picture.page), .unreadable(url))
                    let options = [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldAllowFloat: true] as CFDictionary
                    let raw = try RenderingError.require(CGImageSourceCreateImageAtIndex(source, picture.page, options), or: .unreadable(url))
                    let properties = CGImageSourceCopyPropertiesAtIndex(source, picture.page, nil) as? [CFString: Any]
                    let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
                    let page = try RenderingError.require(raw.oriented(orientation), or: .unreadable(url))
                    try RenderingError.require(before == (try? url.status()?.contentVersion), .unreadable(url))
                    return page
                }
                switch before {
                case let stamp?:
                    let key = ImageKey.page(url, stamp, picture.page)
                    let decoder = decoders.value(forKey: key) { OSAllocatedUnfairLock() }
                    let image = decoder.withLock { Result { () throws(RenderingError) in try self.images.value(forKey: key, orInsert: load) } }
                    return (try image.get(), .file(stamp))
                case nil: return (try load(), operation)
                }
            }
        }
        switch (image, picture.region) {
        case (let whole?, let region?): return (try images.value(forKey: .crop(.image(whole), region)) { () throws(RenderingError) in try whole.part(region) }, version)
        default: return (image, version)
        }
    }

    fileprivate func numbers(in image: CGImage, within most: Int) throws(RenderingError) -> FieldPicture.Samples {
        let size = image.sampleSize(within: most)
        return try samples.value(forKey: SampleKey(source: .image(image), size: size)) { () throws(RenderingError) in try image.numbers(at: size) }
    }

    func texture(_ image: CGImage, on device: any MTLDevice, holding content: field_picture_content) throws(RenderingError) -> any MTLTexture {
        try uploads.value(forKey: .image(image, holds: content)) { () throws(RenderingError) in Upload(texture: try image.uploaded(to: device, holding: content, using: self)) }.texture
    }

    func removeAll() {
        func clear<Key: Hashable & Sendable, Value: Sendable>(_ cache: borrowing Mutex<BoundedCache<Key, Value>>) {
            extendLifetime(
                cache.withLock { entries in
                    defer { entries.removeAll() }
                    return entries
                })
        }
        clear(uploads)
        clear(images)
        clear(samples)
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
            let image = try RenderingError.require(renderer.fieldUploads.resolved(self).image, or: .unmet(.requiredInput))
            bound = try renderer.fieldUploads.texture(image, on: device, holding: holds)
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
        return try images.resolved(self).image.map { image throws(RenderingError) in try images.numbers(in: image, within: most) }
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

    fileprivate func oriented(_ orientation: CGImagePropertyOrientation) -> CGImage? {
        switch orientation {
        case .up: return self
        default:
            let page = CIImage(cgImage: self, options: [.colorSpace: NSNull()]).oriented(orientation)
            return Self.samples.createCGImage(page, from: page.extent, format: .RGBAf, colorSpace: colorSpace?.model == .rgb ? colorSpace : CGColorSpaceCreateDeviceRGB())
        }
    }

    fileprivate func part(_ region: CGRect) throws(RenderingError) -> CGImage {
        _ = try region.region(in: SIMD2(width, height))
        return try RenderingError.require(cropping(to: region), or: .unmet(.region))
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

    fileprivate func uploaded(to device: any MTLDevice, holding content: field_picture_content, using cache: FieldUploads) throws(RenderingError) -> any MTLTexture {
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
            let sample = try cache.numbers(in: self, within: .max)
            sample.texels.withUnsafeBytes { bytes in unsafe texture.replace(region: region, mipmapLevel: 0, withBytes: bytes.baseAddress.unsafelyUnwrapped, bytesPerRow: bytes.count / height) }
        }
        return texture
    }
}
