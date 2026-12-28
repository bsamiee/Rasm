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
        case .image(let image): return try held(on: device) { () throws(RenderingError) in image }
        case .file(let url):
            return try held(on: device) { () throws(RenderingError) in
                switch CGImageSourceCreateWithURL(url as CFURL, nil).flatMap({ source in CGImageSourceCreateImageAtIndex(source, 0, nil) }) {
                case let image?: image
                case nil: throw .unreadable(url)
                }
            }
        }
    }

    package func numbers() -> (texels: Data, width: Int, height: Int)? {
        switch source {
        case .image(let image): decoded.value(forKey: source) { image.numbers() }
        case .content, .texture, .file, .made: nil
        }
    }

    private func held(on device: any MTLDevice, _ image: () throws(RenderingError) -> CGImage) throws(RenderingError) -> any MTLTexture {
        try uploads.value(forKey: UploadKey(device: device.registryID, picture: source, holds: holds)) { () throws(RenderingError) in try image().uploaded(to: device, holding: holds) }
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
