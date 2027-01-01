@unsafe @preconcurrency internal import CoreImage
internal import Encoding
internal import Files
public import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct FileObservation: Hashable, Sendable {
    let version: Stat?
    let identity: UInt64

    func isCurrent(at url: URL) -> Bool { version == nil || ImageSource.file(url).fileVersion == version }
}

struct MaterialPicture: Hashable, Sendable {
    let picture: FieldPicture
    let layer: String?
    let isMipmapped: Bool
    private let file: FileObservation?

    init(_ picture: FieldPicture, layer: String? = nil, isMipmapped: Bool = true, observing file: FileObservation? = nil) {
        (self.picture, self.layer, self.isMipmapped) = (picture, layer, isMipmapped)
        self.file = file ?? picture.fileURL.map { url in FileObservation(version: ImageSource.file(url).fileVersion, identity: 0) }
    }

    var isReusable: Bool { file.map { file in file.version != nil } ?? true }
    var isCurrent: Bool { picture.fileURL.flatMap { url in file?.isCurrent(at: url) } ?? true }
}

final class PictureCache: Sendable {
    private struct Used: Sendable { weak var texture: (any MTLTexture)? }

    let imaging: ImagingQueue
    private let kept: RasterCache<MaterialPicture, MaterialProgram.ImageBinding>
    private let used = Mutex<[MaterialPicture: Used]>([:])

    init(on device: any MTLDevice, bytes: Int?) throws(RenderingError) {
        imaging = try Renderer.shared(for: device).imageContext(color: PixelContract(prefersDisplayP3: false, isDeep: true))
        kept = RasterCache(.init(bytes: bytes ?? PixelBudget.memory.bytes / 4, unreadFrames: nil, idle: nil)) { binding in binding.texture.residentByteCount }
    }

    func texture(of key: MaterialPicture) async throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(key.layer == nil, .unsupported, stating: "Only a caller that resolves its pictures opens the layer \(key.layer ?? "") of one")
        return switch key.picture.source {
        case .texture(let texture): texture
        case .file, .image, .content, .made: try await key.isReusable ? shared(key) : read(key)
        }
    }

    private func shared(_ key: MaterialPicture) async throws(RenderingError) -> any MTLTexture {
        let loaded = try await kept.prepare(key) { [self] () async throws(RenderingError) in
            switch used.withLock({ held in held[key]?.texture }) {
            case let live?: MaterialProgram.ImageBinding(live)
            case nil: try await MaterialProgram.ImageBinding(read(key))
            }
        }
        try RenderingError.require(key.isCurrent, .cancelled)
        let result = used.withLock { held -> (texture: any MTLTexture, retired: [MaterialPicture: Used]?) in
            switch held[key]?.texture {
            case let live?: return (live, nil)
            case nil:
                let prior = held
                held = prior.filter { _, other in other.texture != nil }
                held[key] = Used(texture: loaded.texture)
                return (loaded.texture, prior)
            }
        }
        extendLifetime(result.retired)
        return result.texture
    }

    private func read(_ key: MaterialPicture) async throws(RenderingError) -> any MTLTexture {
        try await [key.picture.fileURL].compactMap(\.self).withSecurityScope { () async throws(RenderingError) in
            let texture = try await imaging.texture(of: key.picture, isMipmapped: key.isMipmapped)
            try RenderingError.require(key.isCurrent, .cancelled)
            return texture
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    private static let software = CIContext(options: [.useSoftwareRenderer: true])
    var ciContext: CIContext { imaging?.ciContext ?? Self.software }
    var requiredPictures: PictureCache { get throws(RenderingError) { try RenderingError.require(pictures, or: .unavailable(.commandQueue)) } }

    @concurrent public func picture(at url: URL, isColor: Bool, isMipmapped: Bool = true) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try await MaterialProgram.ImageBinding(requiredPictures.texture(of: MaterialPicture(.file(url, holds: isColor ? .color : .data), isMipmapped: isMipmapped)))
    }
}

extension RenderingError {
    static func placed<Value>(at place: String, _ body: () async throws(Self) -> Value) async throws(Self) -> Value {
        do throws(Self) { return try await body() } catch .refused(let refusal) where refusal.place == nil {
            throw .refused(Refusal(refusal.reason, at: place, row: refusal.row, value: refusal.value, stating: "\(place): \(refusal.description)"))
        }
    }
}
