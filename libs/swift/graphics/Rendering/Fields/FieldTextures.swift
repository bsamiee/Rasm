internal import Containers
internal import CoreGraphics
package import Foundation
internal import ImageIO
@unsafe @preconcurrency package import Metal
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private struct UploadKey: Hashable {
    let device: UInt64
    let picture: FieldPicture.Source
    let holds: field_picture_content
}

private struct FileKey: Hashable {
    let url: URL
    let changed: Date?

    init(_ url: URL) { (self.url, changed) = (url, (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date) }
}

private let files = Mutex(BoundedCache<FileKey, CGImage>(capacity: 64, costLimit: 256 << 20) { _, image in (cost: image.bytesPerRow * image.height, pinned: false) })

private let uploads = Mutex(BoundedCache<UploadKey, any MTLTexture>(capacity: 64, costLimit: 256 << 20) { _, texture in (cost: texture.allocatedSize, pinned: false) })

private let decoded = Mutex(
    BoundedCache<FieldPicture.Source, (texels: Data, width: Int, height: Int)?>(capacity: 16, costLimit: 64 << 20) { _, held in (cost: held?.texels.count ?? 0, pinned: false) })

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

    package func opened() throws(RenderingError) -> CGImage? {
        switch source {
        case .content, .texture, .made: nil
        case .image(let image): image
        case .file(let url):
            try files.value(forKey: FileKey(url)) { () throws(RenderingError) in
                let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                switch CGImageSourceCreateWithURL(url as CFURL, nil).flatMap({ source in CGImageSourceCreateImageAtIndex(source, 0, options) }) {
                case let image?: return image
                case nil: throw .unreadable(url)
                }
            }
        }
    }

    package func numbers() throws(RenderingError) -> (texels: Data, width: Int, height: Int)? {
        try opened().flatMap { image in decoded.value(forKey: .image(image)) { image.numbers() } }
    }
}

extension CGImage {
    private func drawn(bits: Int, in space: CGColorSpace?) -> (bytes: Data, row: Int)? {
        let stated = space?.model == .rgb ? space : CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let form = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: bits == 32 ? .order32Little : .order16Little)
        let row = width * bits / 2
        let context = stated.flatMap { space in unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: row, space: space, bitmapInfo: form) }
        context?.setBlendMode(.copy)
        context?.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        return unsafe context?.data.map { bytes in unsafe (Data(bytes: bytes, count: row * height), row) }
    }

    fileprivate func numbers() -> (texels: Data, width: Int, height: Int)? { drawn(bits: 32, in: colorSpace).map { drawn in (drawn.bytes, width, height) } }

    fileprivate func uploaded(to device: any MTLDevice, holding content: field_picture_content) throws(RenderingError) -> any MTLTexture {
        let (format, bits, space): (MTLPixelFormat, Int, CGColorSpace?) = content == .color ? (.rgba16Float, 16, CGColorSpace(name: CGColorSpace.extendedLinearSRGB)) : (.rgba32Float, 32, colorSpace)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        switch drawn(bits: bits, in: space) {
        case (let bytes, let row)?:
            _ = unsafe bytes.withUnsafeBytes { bytes in
                unsafe bytes.baseAddress.map { first in unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: first, bytesPerRow: row) }
            }
            return texture
        case nil: throw .unavailable(.bitmapContext(width: width, height: height))
        }
    }
}
