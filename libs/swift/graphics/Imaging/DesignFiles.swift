internal import Concurrency
@unsafe @preconcurrency package import CoreImage
public import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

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
        let design = naming(try await named.saved(beside: url, copies: gathers, by: queue.ciContext), relativeTo: url.deletingLastPathComponent())
        try RenderingError.bridging(as: RenderingError.unwritten) { try design.text.write(to: url, atomically: true, encoding: .utf8) }
        return design
    }
}

extension [String: FieldPicture] {
    package func saved(beside url: URL, copies: Bool, by context: CIContext) async throws(RenderingError) -> [String: String] {
        let (folder, stem) = (url.deletingLastPathComponent(), url.deletingPathExtension().lastPathComponent)
        let files = sorted { one, other in one.key < other.key }.enumerated().map { index, file in (path: file.key, picture: file.value, name: "\(stem)_\(index + 1)") }
        let paths = try await files.concurrentMap { file async throws(RenderingError) -> (String, String) in
            (file.path, try await file.picture.saved(in: folder, named: file.name, copies: copies, by: context))
        }
        return [String: String](uniqueKeysWithValues: paths)
    }
}

extension FieldPicture {
    fileprivate func saved(in folder: URL, named name: String, copies: Bool, by context: CIContext) async throws(RenderingError) -> String {
        let options: [CIImageOption: Any] = holds == .color ? [:] : [.colorSpace: NSNull()]
        switch source {
        case .file(let url): return try await url.placed(in: folder, named: "\(name)_\(url.lastPathComponent)", copies: copies)
        case .image(let drawn): return try await written(CIImage(cgImage: drawn, options: options), in: folder, named: name, by: context)
        case .texture(let texture):
            switch CIImage(mtlTexture: texture, options: [.colorSpace: NSNull()]) {
            case let image?: return try await written(image.oriented(.downMirrored), in: folder, named: name, by: context)
            case nil: throw .refused(.init(.unfit, at: name, stating: "This texture is in no format a picture file is made of"))
            }
        case .content, .made: throw .refused(.init(.unfit, at: name, stating: "A picture made for each frame has no file a design can name"))
        }
    }

    private func written(_ image: CIImage, in folder: URL, named name: String, by context: CIContext) async throws(RenderingError) -> String {
        let (extent, width, height) = try image.extent.finitePixelExtent()
        let pixels = try await context.floatPixels(of: image, in: extent, colorSpace: holds == .color ? PixelColorSpace.extendedLinearSRGB.cgColorSpace : nil, alphaMode: .unpremultiplied)
        let file = OpenEXR(width: width, height: height, layers: [OpenEXR.Layer("", channels: ["R", "G", "B", "A"])])
        try await file.write(to: folder.appending(component: "\(name).exr")) { lines in [Array(pixels[(lines.lowerBound * width)..<(lines.upperBound * width)])] }
        return "\(name).exr"
    }
}

extension URL {
    fileprivate func placed(in folder: URL, named name: String, copies: Bool) async throws(RenderingError) -> String {
        let isInside = standardizedFileURL.pathComponents.starts(with: folder.standardizedFileURL.pathComponents)
        return try await copies && !isInside ? copied(into: folder, named: name) : path(from: folder)
    }

    private func copied(into folder: URL, named name: String) async throws(RenderingError) -> String {
        _ = try await deliver(to: folder) { staging throws(RenderingError) in
            try RenderingError.bridging(as: RenderingError.unwritten) { try FileManager.default.copyItem(at: self, to: staging.appending(component: name)) }
            return [name]
        }
        return name
    }
}
