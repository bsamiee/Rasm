internal import Containers
package import CoreGraphics
internal import Encoding
internal import Files
package import Foundation
internal import ImageIO
@unsafe @preconcurrency public import Metal
internal import ShadingLayout
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

final class FieldImages: Sendable {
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

    @TaskLocal static var retained: [FieldPicture: CGImage] = [:]

    let operation = UUID()

    private let images = Mutex(
        BoundedCache<ImageKey, CGImage>(capacity: 64, costLimit: 256 << 20) { key, image in
            switch key {
            case .crop(let parent, _): parent.charge(beside: image.cost)
            case .page: (image.cost, false)
            }
        })

    private let samples = Mutex(
        BoundedCache<Sample, (texels: Data, width: Int, height: Int)?>(capacity: 16, costLimit: 64 << 20) { key, sample in key.source.charge(beside: sample?.texels.count ?? 0) })

    static var current: FieldImages { SubmissionWaits.current?.pictures ?? FieldImages() }

    func resolved(_ picture: FieldPicture) throws(RenderingError) -> (image: CGImage?, version: Version) {
        let version: Version
        let image: CGImage?
        switch picture.source {
        case .content, .texture, .made: return (nil, .operation(operation))
        case .image(let held): (image, version) = (held, .image)
        case .file(let url):
            (image, version) = try [url].withSecurityScope { () throws(RenderingError) -> (CGImage, Version) in
                let before = try? url.status()?.contentVersion
                func load() throws(RenderingError) -> CGImage {
                    let source = try RenderingError.require(CGImageSourceCreateWithURL(url as CFURL, nil), or: .unreadable(url))
                    try RenderingError.require((0..<CGImageSourceGetCount(source)).contains(picture.page), .unreadable(url))
                    let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                    let page = try RenderingError.require(CGImageSourceCreateImageAtIndex(source, picture.page, options), or: .unreadable(url))
                    try RenderingError.require(before == (try? url.status()?.contentVersion), .unreadable(url))
                    return page
                }
                return switch before {
                case let stamp?: (try images.value(forKey: .page(url, stamp, picture.page), orInsert: load), .file(stamp))
                case nil: (try load(), .operation(operation))
                }
            }
        }
        switch (image, picture.region) {
        case (let whole?, let region?): return (try images.value(forKey: .crop(.image(whole), region)) { () throws(RenderingError) in try whole.part(region) }, version)
        default: return (image, version)
        }
    }

    func numbers(in image: CGImage, within most: Int) -> (texels: Data, width: Int, height: Int)? { samples.value(forKey: Sample(source: .image(image), most: most)) { image.numbers(within: most) } }
}

final class FieldUploads: Sendable {
    private struct Key: Hashable, Sendable {
        let picture: FieldPicture.Source
        let holds: field_picture_content
    }

    private struct Upload: Sendable { let texture: any MTLTexture }

    private let uploads = Mutex(BoundedCache<Key, Upload>(capacity: 64, costLimit: 256 << 20) { key, upload in key.picture.charge(beside: upload.texture.allocatedSize) })

    func texture(_ image: CGImage, on device: any MTLDevice, holding content: field_picture_content) throws(RenderingError) -> any MTLTexture {
        try uploads.value(forKey: Key(picture: .image(image), holds: content)) { () throws(RenderingError) in Upload(texture: try image.uploaded(to: device, holding: content)) }.texture
    }

    func removeAll() { extendLifetime(uploads.withLock { uploads in uploads.removeAll { _, _ in true } }) }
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
        try RenderingError.require(part == nil, .region)
        switch (source, device) {
        case (.texture(let texture), nil): return texture
        case (_, let device?): return try texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) }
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
            let image = try RenderingError.require(opened(), or: .unmet(.requiredInput))
            let renderer = try Renderer.current(for: device)
            try RenderingError.require(renderer.device === device, .sameDevice)
            bound = try renderer.fieldUploads.texture(image, on: device, holding: holds)
        }
        try RenderingError.require(bound.device === device, .sameDevice)
        try RenderingError.require(bound.textureType == form.textureType, .textureType(form.textureType))
        return bound
    }

    package func opened() throws(RenderingError) -> CGImage? {
        let retained = FieldImages.retained[self]
        return try retained == nil ? FieldImages.current.resolved(self).image : retained
    }

    package func numbers(within most: Int = .max) throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        try RenderingError.require(most > 0, .capacity(1, limit: most))
        return try opened().flatMap { image in FieldImages.current.numbers(in: image, within: most) }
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
    fileprivate var cost: Int { Int(clamping: Int128(bytesPerRow) * Int128(height)) }

    fileprivate func part(_ region: CGRect) throws(RenderingError) -> CGImage {
        _ = try region.region(in: SIMD2(width, height))
        return try RenderingError.require(cropping(to: region), or: .unmet(.region))
    }

    fileprivate func numbers(within most: Int) -> (texels: Data, width: Int, height: Int)? {
        let share = min((Double(most) / Double(width) / Double(height)).squareRoot(), 1)
        let scaled = SIMD2(max(Int(Double(width) * share), 1), max(Int(Double(height) * share), 1))
        let across = min(scaled.x, most / min(scaled.y, most))
        let down = min(scaled.y, most / across)
        return drawn(across, down, bits: 32, in: colorSpace).map { drawn in (drawn.bytes, across, down) }
    }

    fileprivate func uploaded(to device: any MTLDevice, holding content: field_picture_content) throws(RenderingError) -> any MTLTexture {
        let (format, bits, space): (MTLPixelFormat, Int, CGColorSpace?) = content == .color ? (.rgba16Float, 16, CGColorSpace(name: CGColorSpace.extendedLinearSRGB)) : (.rgba32Float, 32, colorSpace)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        switch drawn(width, height, bits: bits, in: space) {
        case (let bytes, let row)?:
            _ = unsafe bytes.withUnsafeBytes { bytes in
                unsafe bytes.baseAddress.map { first in unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: first, bytesPerRow: row) }
            }
            return texture
        case nil: throw .unavailable(.bitmapContext(width: width, height: height))
        }
    }

    private func drawn(_ width: Int, _ height: Int, bits: Int, in space: CGColorSpace?) -> (bytes: Data, row: Int)? {
        let stated = space?.model == .rgb ? space : CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let form = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: bits == 32 ? .order32Little : .order16Little)
        let row = Int(exactly: Int128(width) * Int128(bits / 2))
        return row.flatMap { row in
            let context =
                row > 0 && height > 0 && height <= Int.max / row
                ? stated.flatMap { space in unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: row, space: space, bitmapInfo: form) } : nil
            context?.setBlendMode(.copy)
            context?.interpolationQuality = .high
            context?.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            return unsafe context?.data.map { bytes in unsafe (Data(bytes: bytes, count: row * height), row) }
        }
    }
}
