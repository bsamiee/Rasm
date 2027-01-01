internal import Concurrency
@unsafe @preconcurrency internal import CoreImage
internal import Encoding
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
    private struct Entry: Sendable { weak var texture: (any MTLTexture)? }

    fileprivate static let color = PixelContract(prefersDisplayP3: false, isDeep: true)

    let imaging: ImagingQueue
    private let kept: RasterCache<MaterialPicture, MaterialProgram.ImageBinding>
    private let active = Mutex((entries: [MaterialPicture: Entry](), remaining: 0))

    init(on device: any MTLDevice, bytes: Int?) throws(RenderingError) {
        imaging = try Renderer.shared(for: device).imageContext(color: Self.color)
        kept = RasterCache(.init(bytes: bytes ?? PixelBudget.memory.bytes / 4, unreadFrames: nil, idle: nil)) { binding in binding.texture.residentByteCount }
    }

    func texture(of key: MaterialPicture) async throws(RenderingError) -> any MTLTexture {
        try RenderingError.checkCancellation()
        try RenderingError.require(key.layer == nil, .unsupported, stating: "Only a caller that resolves its pictures opens the layer \(key.layer ?? "") of one")
        switch key.picture.source {
        case .texture(let texture):
            try RenderingError.require(texture.device === imaging.device, .sameDevice)
            return texture
        case .file, .image, .content, .made: return try await key.isReusable ? shared(key) : read(key).texture
        }
    }

    private func shared(_ key: MaterialPicture) async throws(RenderingError) -> any MTLTexture {
        let loaded = try await kept.prepare(key) { [self] () async throws(RenderingError) in
            switch active.withLock({ held in held.entries[key]?.texture }) {
            case let live?: MaterialProgram.ImageBinding(live)
            case nil: try await read(key)
            }
        }
        try RenderingError.require(key.isCurrent, .cancelled)
        let selected = try active.withLock { held throws(RenderingError) -> (texture: any MTLTexture, expired: [MaterialPicture]) in
            try RenderingError.checkCancellation()
            switch held.entries[key]?.texture {
            case let live?: return (live, [])
            case nil:
                let expired = held.remaining == 0 ? held.entries.compactMap { picture, entry in entry.texture == nil ? picture : nil } : []
                expired.forEach { picture in held.entries[picture] = nil }
                held.entries[key] = Entry(texture: loaded.texture)
                held.remaining = held.remaining == 0 ? held.entries.count : held.remaining - 1
                return (loaded.texture, expired)
            }
        }
        extendLifetime(selected.expired)
        return selected.texture
    }

    private func read(_ key: MaterialPicture) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        let texture = try await imaging.texture(of: key.picture, isMipmapped: key.isMipmapped)
        try RenderingError.checkCancellation()
        try RenderingError.require(key.isCurrent, .cancelled)
        return MaterialProgram.ImageBinding(texture)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    private static let software: CIContext = {
        let color = PictureCache.color
        var options: [CIContextOption: Any] = [.workingFormat: color.ciFormat(for: .working).rawValue, .cacheIntermediates: false, .useSoftwareRenderer: true]
        options[.workingColorSpace] = color.pixelColorSpace(for: .working)?.cgColorSpace
        return CIContext(options: options)
    }()
    var ciContext: CIContext { imaging?.ciContext ?? Self.software }
    var requiredPictures: PictureCache { get throws(RenderingError) { try RenderingError.require(pictures, or: .unavailable(.commandQueue)) } }

    @concurrent public func picture(at url: URL, page: Int = 0, isColor: Bool, isMipmapped: Bool = true) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        let cache = try requiredPictures
        try RenderingError.require(page >= 0 && Int32(exactly: page) != nil, .parameters)
        let picture = FieldPicture.file(url, holds: isColor ? .color : .data, page: page)
        return try await MaterialProgram.ImageBinding(cache.texture(of: MaterialPicture(picture, isMipmapped: isMipmapped)))
    }
}

extension RenderingError {
    static func placed<Value>(at place: String, _ body: () async throws(Self) -> Value) async throws(Self) -> Value {
        do throws(Self) { return try await body() } catch .refused(let refusal) where refusal.place == nil {
            throw .refused(Refusal(refusal.reason, at: place, row: refusal.row, value: refusal.value, stating: "\(place): \(refusal.description)"))
        }
    }
}
