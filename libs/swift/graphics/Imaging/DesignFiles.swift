internal import Concurrency
@unsafe @preconcurrency package import CoreImage
internal import Encoding
internal import Files
public import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private struct SavedPicture: Sendable {
    let path: String
    let file: URL
    var write: (@Sendable (URL) async throws(RenderingError) -> Void)? = nil

    init(_ path: String, at file: URL, _ write: (@Sendable (URL) async throws(RenderingError) -> Void)? = nil) { (self.path, self.file, self.write) = (path, file.standardizedFileURL, write) }

    init(_ name: String, in folder: URL, drawing image: CIImage, by context: CIContext, space: PixelColorSpace?, alpha: CIRenderDestinationAlphaMode) {
        self.init(name, at: folder.appending(component: name)) { target async throws(RenderingError) in
            let (extent, width, height) = try image.extent.finitePixelExtent()
            let file = OpenEXR(width: width, height: height, layers: [OpenEXR.Layer("", channels: ["R", "G", "B", "A"])])
            try await file.store(at: target) { lines async throws(RenderingError) in
                let rows = CGRect(x: extent.minX, y: extent.maxY - CGFloat(lines.upperBound), width: extent.width, height: CGFloat(lines.count))
                return [try await context.floatPixels(of: image, in: rows, colorSpace: space?.cgColorSpace, alphaMode: alpha)]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLIPS]

extension Design {
    @concurrent public func openingClips(longestSide: Int? = nil, using queue: ImagingQueue) async -> DesignCatalog {
        let opened = await Set(clips.values).concurrentMap { url async -> (URL, Result<any Sendable, RenderingError>) in
            (url, await Result { () async throws(RenderingError) -> any Sendable in try await ClipDecoder(url, longestSide: longestSide, using: queue) })
        }
        return DesignCatalog(opened: Dictionary(uniqueKeysWithValues: opened))
    }
}

// --- [WRITING]

extension Design {
    @discardableResult @concurrent public func write(to url: URL, gatheringFiles gathers: Bool = false, using queue: ImagingQueue) async throws(RenderingError) -> Self {
        let shown = Dictionary(pictures.map { shown in (shown.path, shown.picture) }) { first, _ in first }
        let named = clips.mapValues { clip in FieldPicture.file(clip) }.merging(shown) { _, picture in picture }
        return try await named.saved(beside: url, copies: gathers, by: queue.ciContext) { paths throws(RenderingError) in
            let design = naming(paths, relativeTo: url.deletingLastPathComponent())
            return (design, try RenderingError.bridging(as: RenderingError.unwritten) { try design.text })
        }
    }
}

extension [String: FieldPicture] {
    package func saved<Document: Sendable>(
        beside url: URL, copies: Bool, by context: CIContext, document: ([String: String]) throws(RenderingError) -> (value: Document, text: String)
    ) async throws(RenderingError) -> Document {
        try await [url].withSecurityScope { () async throws(RenderingError) in
            let (folder, name) = (url.deletingLastPathComponent(), url.lastPathComponent)
            let stem = url.deletingPathExtension().lastPathComponent
            let pictures = try sorted { one, other in one.key < other.key }.enumerated().map { index, file throws(RenderingError) in
                (key: file.key, saved: try file.value.saved(as: file.key, in: folder, named: "\(stem)_\(index + 1)", copies: copies, by: context))
            }
            let written = pictures.compactMap { _, saved in saved.write.map { write in (name: saved.path, file: saved.file, write: write) } }
            let kept = Set(pictures.lazy.filter { _, saved in saved.write == nil }.map { _, saved in saved.file })
            let targets = [(name: name, file: url.standardizedFileURL)] + written.map { picture in (name: picture.name, file: picture.file) }
            let taken = targets.first { target in kept.contains(target.file) || targets.count { other in other.file == target.file } > 1 }
            try RenderingError.require(taken == nil, .repeated, at: taken?.name, stating: "A picture this design names stands where another file would be written")
            let (value, text) = try document([String: String](uniqueKeysWithValues: pictures.map { key, saved in (key, saved.path) }))
            _ = try await deliver(to: folder) { staging async throws(RenderingError) in
                try await written.concurrentForEach { picture async throws(RenderingError) in try await picture.write(staging.appending(component: picture.name)) }
                try RenderingError.bridging(as: RenderingError.unwritten) { try Data(text.utf8).write(to: staging.appending(component: name)) }
                return written.map(\.name) + [name]
            }
            return value
        }
    }
}

extension FieldPicture {
    fileprivate func saved(as key: String, in folder: URL, named name: String, copies: Bool, by context: CIContext) throws(RenderingError) -> SavedPicture {
        let space: PixelColorSpace? = holds == .color ? .extendedLinearSRGB : nil
        switch source {
        case .file(let file) where !copies:
            let isKept = URL(filePath: key, directoryHint: .notDirectory, relativeTo: folder).standardizedFileURL == file.standardizedFileURL
            return SavedPicture(isKept ? key : file.path(from: folder), at: file)
        case .file(let file):
            return try [file].withSecurityScope { () throws(RenderingError) in
                let original = try RenderingError.bridging(as: { _ in .unreadable(file) }) { try file.canonical() }
                let (home, copied) = (try RenderingError.bridging(as: RenderingError.unwritten) { try folder.canonical().localPath }, "\(name)_\(file.lastPathComponent)")
                var inside = try RenderingError.require(FilePath(original), or: .unreadable(file))
                return inside.removePrefix(home)
                    ? SavedPicture(inside.string, at: folder.appending(path: inside.string))
                    : SavedPicture(copied, at: folder.appending(component: copied)) { target async throws(RenderingError) in try await copyFile(from: file, to: target) }
            }
        case .image(let drawn):
            return SavedPicture("\(name).exr", in: folder, drawing: RasterRevision(drawn, holds: holds).image(), by: context, space: space, alpha: .unpremultiplied)
        case .texture(let texture):
            let image = CIImage(mtlTexture: texture, options: [.colorSpace: space?.cgColorSpace.map { space in space as Any } ?? NSNull()])
            let refusal = RenderingError.refused(.init(.unfit, at: name, stating: "This texture is in no format a picture file is made of"))
            let upright = try RenderingError.require(image?.oriented(.downMirrored), or: refusal)
            return SavedPicture("\(name).exr", in: folder, drawing: upright, by: try ImageResources.context(on: texture.device), space: space, alpha: .premultiplied)
        case .content, .made: throw .refused(.init(.unfit, at: name, stating: "A picture made for each frame has no file a design can name"))
        }
    }
}
