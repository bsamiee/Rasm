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
    private let kept = RasterCache<MaterialPicture, MaterialProgram.ImageBinding>(.init(bytes: PixelBudget.memory.bytes / 4, unreadFrames: nil, idle: nil)) { binding in
        binding.texture.residentByteCount
    }
    private let used = Mutex<[MaterialPicture: Used]>([:])

    init(on device: any MTLDevice) throws(RenderingError) { imaging = try Renderer.shared(for: device).imageContext(color: PixelContract(prefersDisplayP3: false, isDeep: true)) }

    func binding(of key: MaterialPicture) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try RenderingError.require(key.layer == nil, .unsupported, stating: "Only a caller that resolves its pictures opens the layer \(key.layer ?? "") of one")
        return switch key.picture.source {
        case .texture(let texture): MaterialProgram.ImageBinding(texture)
        case .file, .image, .content, .made: try await key.isReusable ? shared(key) : read(key)
        }
    }

    private func shared(_ key: MaterialPicture) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        let binding = try await kept.prepare(key) { [self] () async throws(RenderingError) in
            switch used.withLock({ held in held[key]?.texture }) {
            case let live?: MaterialProgram.ImageBinding(live)
            case nil: try await read(key)
            }
        }
        try RenderingError.require(key.isCurrent, .cancelled)
        return used.withLock { held in
            switch held[key]?.texture {
            case let live?: return MaterialProgram.ImageBinding(live)
            case nil:
                held = held.filter { _, other in other.texture != nil }
                held[key] = Used(texture: binding.texture)
                return binding
            }
        }
    }

    private func read(_ key: MaterialPicture) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try await [key.picture.fileURL].compactMap(\.self).withSecurityScope { () async throws(RenderingError) in
            let texture = try await imaging.texture(of: key.picture, isMipmapped: key.isMipmapped)
            try RenderingError.require(key.isCurrent, .cancelled)
            return MaterialProgram.ImageBinding(texture)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    private static let software = CIContext(options: [.useSoftwareRenderer: true])
    var ciContext: CIContext { imaging?.ciContext ?? Self.software }
    var requiredPictures: PictureCache { get throws(RenderingError) { try RenderingError.require(pictures, or: .unavailable(.commandQueue)) } }

    @concurrent public func picture(at url: URL, isColor: Bool, isMipmapped: Bool = true) async throws(RenderingError) -> MaterialProgram.ImageBinding {
        try await requiredPictures.binding(of: MaterialPicture(.file(url, holds: isColor ? .color : .data), isMipmapped: isMipmapped))
    }
}

extension RenderingError {
    static func placed<Value>(at place: String, _ body: () async throws(Self) -> Value) async throws(Self) -> Value {
        do throws(Self) { return try await body() } catch .refused(let refusal) where refusal.place == nil {
            throw .refused(Refusal(refusal.reason, at: place, row: refusal.row, value: refusal.value, stating: "\(place): \(refusal.description)"))
        }
    }
}
