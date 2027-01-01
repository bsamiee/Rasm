internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
package import CoreImage
internal import Encoding
internal import Files
public import Foundation
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
public import Rendering
internal import ShadingLayout
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

private struct SavedPicture: Sendable {
    let path: String
    let file: URL
    let output: (source: FieldPicture, write: @Sendable (URL) async throws(RenderingError) -> Void)?

    init(_ path: String, at file: URL) { (self.path, self.file, output) = (path, file.standardizedFileURL, nil) }

    init(_ name: String, in folder: URL, from source: FieldPicture, _ write: @escaping @Sendable (URL) async throws(RenderingError) -> Void) {
        (path, file, output) = (name, folder.appending(component: name).standardizedFileURL, (source, write))
    }

    init(_ name: String, in folder: URL, from picture: FieldPicture, drawing image: CIImage, by context: CIContext, space: PixelColorSpace?, alpha: CIRenderDestinationAlphaMode) {
        self.init(name, in: folder, from: picture) { target async throws(RenderingError) in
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
        let shown = pictures.lazy.map { shown in (shown.path, shown.picture) }
        let named = Dictionary(chain(shown, clips.lazy.map { path, clip in (path, FieldPicture.file(clip)) })) { first, _ in first }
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
            try RenderingError.checkCancellation()
            let (folder, name) = (url.deletingLastPathComponent(), url.lastPathComponent)
            let stem = url.deletingPathExtension().lastPathComponent
            lazy var home = Result { () throws(RenderingError) in try RenderingError.bridging(as: RenderingError.unwritten) { try folder.canonical().localPath } }
            let pictures = try sorted { one, other in one.key < other.key }.enumerated().map { index, file throws(RenderingError) in
                try RenderingError.checkCancellation()
                let saved = try file.value.saved(as: file.key, in: folder, named: "\(stem)_\(index + 1)", copies: copies, home: home.get(), by: context)
                return (key: file.key, saved: saved)
            }
            let written = pictures.compactMap { picture in picture.saved.output.map { output in (source: output.source, name: picture.saved.path, file: picture.saved.file, write: output.write) } }
            let uses = [URL: Int](pictures.lazy.map { picture in (picture.saved.file, 1) }, uniquingKeysWith: +)
            let taken = uses[url.standardizedFileURL] == nil ? written.first { picture in uses[picture.file] != 1 }?.name : name
            try RenderingError.require(taken == nil, .repeated, at: taken, stating: "A picture this design names stands where another file would be written")
            let (value, text) = try document([String: String](uniqueKeysWithValues: pictures.lazy.map { picture in (picture.key, picture.saved.path) }))
            _ = try await deliver(to: folder) { staging async throws(RenderingError) in
                let groups = OrderedDictionary(grouping: written, by: \.source)
                try await groups.values.concurrentForEach { group async throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    let first = group[group.startIndex]
                    let output = staging.appending(component: first.name)
                    try await first.write(output)
                    try await group.dropFirst().async.forEach { other async throws(RenderingError) in try await copyFile(from: output, to: staging.appending(component: other.name)) }
                }
                try RenderingError.checkCancellation()
                try RenderingError.bridging(as: RenderingError.unwritten) { try Data(text.utf8).write(to: staging.appending(component: name)) }
                return written.map(\.name) + [name]
            }
            return value
        }
    }
}

extension FieldPicture {
    fileprivate func saved(
        as key: String, in folder: URL, named name: String, copies: Bool, home: @autoclosure () throws(RenderingError) -> FilePath, by context: CIContext
    ) throws(RenderingError) -> SavedPicture {
        let space: PixelColorSpace? = holds == .color ? .extendedLinearSRGB : nil
        switch source {
        case .file(let file) where !copies:
            let isKept = URL(filePath: key, directoryHint: .notDirectory, relativeTo: folder).standardizedFileURL == file.standardizedFileURL
            return SavedPicture(isKept ? key : file.path(from: folder), at: file)
        case .file(let file):
            return try [file].withSecurityScope { () throws(RenderingError) in
                let original = try RenderingError.bridging(as: { _ in .unreadable(file) }) { try file.canonical() }
                let copied = "\(name)_\(file.lastPathComponent)"
                var inside = try RenderingError.require(FilePath(original), or: .unreadable(file))
                return try inside.removePrefix(home())
                    ? SavedPicture(inside.string, at: folder.appending(path: inside.string))
                    : SavedPicture(copied, in: folder, from: .file(original)) { target async throws(RenderingError) in try await copyFile(from: file, to: target) }
            }
        case .image(let drawn): return SavedPicture("\(name).exr", in: folder, from: self, drawing: RasterRevision(drawn, holds: holds).image(), by: context, space: space, alpha: .unpremultiplied)
        case .texture(let texture):
            let image = CIImage(mtlTexture: texture, options: [.colorSpace: space?.cgColorSpace.map { space in space as Any } ?? NSNull()])
            let refusal = RenderingError.refused(.init(.unfit, at: name, stating: "This texture is in no format a picture file is made of"))
            let upright = try RenderingError.require(image?.oriented(.downMirrored), or: refusal)
            return SavedPicture("\(name).exr", in: folder, from: self, drawing: upright, by: try ImageResources.context(on: texture.device), space: space, alpha: .premultiplied)
        case .content, .made: throw .refused(.init(.unfit, at: name, stating: "A picture made for each frame has no file a design can name"))
        }
    }
}
