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

    private struct Sample: Hashable, Sendable {
        let source: FieldPicture.Source
        let most: Int
    }

    @TaskLocal static var retained: [FieldPicture: (image: CGImage?, version: Version)] = [:]

    private let images = Mutex(
        BoundedCache<ImageKey, CGImage>(capacity: 64, costLimit: 256 << 20) { key, image in
            switch key {
            case .crop(let parent, _): parent.charge(beside: image.cost)
            case .page: (image.cost, false)
            }
        })

    private let samples = Mutex(
        BoundedCache<Sample, (texels: Data, width: Int, height: Int)?>(capacity: 16, costLimit: 64 << 20) { key, sample in key.source.charge(beside: sample?.texels.count ?? 0) })
    private let decoders = Mutex(BoundedCache<ImageKey, OSAllocatedUnfairLock<Void>>(capacity: 64))

    static var current: FieldUploads { Renderer.active?.fieldUploads ?? FieldUploads() }

    func resolved(_ picture: FieldPicture) throws(RenderingError) -> (image: CGImage?, version: Version) {
        switch Self.retained[picture] {
        case let retained?: return retained
        case nil: return try open(picture)
        }
    }

    private func open(_ picture: FieldPicture) throws(RenderingError) -> (image: CGImage?, version: Version) {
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

    func numbers(in image: CGImage, within most: Int) -> (texels: Data, width: Int, height: Int)? { samples.value(forKey: Sample(source: .image(image), most: most)) { image.numbers(within: most) } }

    private struct Key: Hashable, Sendable {
        let picture: FieldPicture.Source
        let holds: field_picture_content
    }

    private struct Upload: Sendable { let texture: any MTLTexture }

    private let uploads = Mutex(BoundedCache<Key, Upload>(capacity: 64, costLimit: 256 << 20) { key, upload in key.picture.charge(beside: upload.texture.allocatedSize) })

    func texture(_ image: CGImage, on device: any MTLDevice, holding content: field_picture_content) throws(RenderingError) -> any MTLTexture {
        try uploads.value(forKey: Key(picture: .image(image), holds: content)) { () throws(RenderingError) in Upload(texture: try image.uploaded(to: device, holding: content)) }.texture
    }

    func removeAll() {
        extendLifetime(uploads.withLock { uploads in uploads.removeAll { _, _ in true } })
        extendLifetime(images.withLock { images in images.removeAll { _, _ in true } })
        extendLifetime(samples.withLock { samples in samples.removeAll { _, _ in true } })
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

    package func numbers(within most: Int = .max) throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        try RenderingError.require(most > 0, .capacity(1, limit: most))
        let images = FieldUploads.current
        return try images.resolved(self).image.flatMap { image in images.numbers(in: image, within: most) }
    }
}

extension FieldPicture.Source {
    fileprivate func charge(beside bytes: Int) -> (cost: Int, pinned: Bool) {
        let held =
            switch self {
            case .image(let image): image.cost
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

    fileprivate var cost: Int { Int(clamping: Int128(bytesPerRow) * Int128(height)) }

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

    fileprivate func numbers(within most: Int) -> (texels: Data, width: Int, height: Int)? {
        let share = min((Double(most) / Double(width) / Double(height)).squareRoot(), 1)
        let scaled = SIMD2(max(Int(Double(width) * share), 1), max(Int(Double(height) * share), 1))
        let across = min(scaled.x, most / min(scaled.y, most))
        let down = min(scaled.y, most / across)
        let length = Int128(across) * Int128(down) * Int128(MemoryLayout<SIMD4<Float>>.stride)
        let scaledImage = CIImage(cgImage: self, options: [.colorSpace: NSNull()]).transformed(by: CGAffineTransform(scaleX: CGFloat(across) / CGFloat(width), y: CGFloat(down) / CGFloat(height)))
        return Int(exactly: length).flatMap { count in
            var texels = Data(count: count)
            let rendered: Void? = unsafe texels.withUnsafeMutableBytes { bytes in
                unsafe bytes.baseAddress.map { first in
                    unsafe Self.samples.render(scaledImage, toBitmap: first, rowBytes: count / down, bounds: CGRect(x: 0, y: 0, width: across, height: down), format: .RGBAf, colorSpace: nil)
                }
            }
            return rendered.map { (texels, across, down) }
        }
    }

    fileprivate func uploaded(to device: any MTLDevice, holding content: field_picture_content) throws(RenderingError) -> any MTLTexture {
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
            let sample = try RenderingError.require(numbers(within: .max), or: failed)
            _ = unsafe sample.texels.withUnsafeBytes { bytes in
                unsafe bytes.baseAddress.map { first in unsafe texture.replace(region: region, mipmapLevel: 0, withBytes: first, bytesPerRow: bytes.count / height) }
            }
        }
        return texture
    }
}
