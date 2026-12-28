internal import Containers
package import CoreGraphics
package import Foundation
internal import ImageIO
@unsafe @preconcurrency public import Metal
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private struct UploadKey: Hashable {
    let device: UInt64
    let picture: FieldPicture.Source
    let holds: field_picture_content
}

private struct ImageKey: Hashable {
    let source: FieldPicture.Source
    let region: CGRect?
    var page = 0
    var changed: Date? = nil
}

private struct NumbersKey: Hashable {
    let source: FieldPicture.Source
    let most: Int
}

// --- [VALUES] --------------------------------------------------------------------------

private let images = Mutex(BoundedCache<ImageKey, CGImage>(capacity: 64, costLimit: 256 << 20) { _, image in (cost: image.bytesPerRow * image.height, pinned: false) })

private let uploads = Mutex(BoundedCache<UploadKey, any MTLTexture>(capacity: 64, costLimit: 256 << 20) { _, texture in (cost: texture.allocatedSize, pinned: false) })

private let decoded = Mutex(BoundedCache<NumbersKey, (texels: Data, width: Int, height: Int)?>(capacity: 16, costLimit: 64 << 20) { _, held in (cost: held?.texels.count ?? 0, pinned: false) })

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FieldPicture {
    package func texture(on device: any MTLDevice, made: (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> any MTLTexture {
        switch source {
        case .content: throw .unmet(.requiredInput)
        case .texture(let texture):
            try RenderingError.require(texture.device === device, .sameDevice)
            return texture
        case .made(let source): return try made(source)
        case .image, .file:
            switch try opened() {
            case let image?:
                return try uploads.value(forKey: UploadKey(device: device.registryID, picture: .image(image), holds: holds)) { () throws(RenderingError) in
                    try image.uploaded(to: device, holding: holds)
                }
            case nil: throw .unmet(.requiredInput)
            }
        }
    }

    public func texture(on device: (any MTLDevice)?) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(part == nil, .region)
        switch (source, device) {
        case (.texture(let texture), nil): return texture
        case (_, let device?): return try texture(on: device) { _ throws(RenderingError) in throw .unmet(.requiredInput) }
        case (.content, nil), (.file, nil), (.image, nil), (.made, nil): throw .unmet(.requiredInput)
        }
    }

    package func opened() throws(RenderingError) -> CGImage? {
        let whole: CGImage? =
            switch source {
            case .content, .texture, .made: nil
            case .image(let image): image
            case .file(let url):
                try images.value(forKey: ImageKey(source: source, region: nil, page: page, changed: url.changed)) { () throws(RenderingError) in
                    let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                    switch CGImageSourceCreateWithURL(url as CFURL, nil).flatMap({ source in CGImageSourceCreateImageAtIndex(source, page, options) }) {
                    case let image?: return image
                    case nil: throw .unreadable(url)
                    }
                }
            }
        switch (whole, region) {
        case (let whole?, let region?): return try images.value(forKey: ImageKey(source: .image(whole), region: region)) { () throws(RenderingError) in try whole.part(region) }
        case (_, nil), (nil, _): return whole
        }
    }

    package var part: CGRect? {
        switch source {
        case .image, .file: nil
        case .content, .texture, .made: region
        }
    }

    package func numbers(within most: Int = .max) throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        try opened().flatMap { image in decoded.value(forKey: NumbersKey(source: .image(image), most: most)) { image.numbers(within: most) } }
    }
}

extension URL { package var changed: Date? { (try? FileManager.default.attributesOfItem(atPath: path(percentEncoded: false)))?[.modificationDate] as? Date } }

extension CGImage {
    fileprivate func part(_ region: CGRect) throws(RenderingError) -> CGImage {
        switch cropping(to: region) {
        case let part?: return part
        case nil: throw .unmet(.region)
        }
    }

    private func drawn(_ width: Int, _ height: Int, bits: Int, in space: CGColorSpace?) -> (bytes: Data, row: Int)? {
        let stated = space?.model == .rgb ? space : CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let form = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: bits == 32 ? .order32Little : .order16Little)
        let row = width * bits / 2
        let context = stated.flatMap { space in unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: row, space: space, bitmapInfo: form) }
        context?.setBlendMode(.copy)
        context?.interpolationQuality = .high
        context?.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        return unsafe context?.data.map { bytes in unsafe (Data(bytes: bytes, count: row * height), row) }
    }

    fileprivate func numbers(within most: Int) -> (texels: Data, width: Int, height: Int)? {
        let share = min((Double(most) / Double(width * height)).squareRoot(), 1)
        let (across, down) = (max(Int(Double(width) * share), 1), max(Int(Double(height) * share), 1))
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
}
