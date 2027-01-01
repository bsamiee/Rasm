internal import Concurrency
public import CoreImage
internal import Encoding
internal import Files
internal import Foundation
public import Rendering
internal import System
public import UniformTypeIdentifiers

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageSource {
    @concurrent public func developRAW(
        _ output: any KeyPath<CIRAWFilter, CIImage?> & Sendable = \.outputImage, type: UTType? = nil, resourceTimeout: Duration? = nil,
        configure: @Sendable (CIRAWFilter) throws(RenderingError) -> Void = { _ in }
    ) async throws(RenderingError) -> RasterRevision {
        try RenderingError.checkCancellation()
        let (data, version): (Data, Stat?) =
            switch self {
            case .data(let bytes): (bytes, nil)
            case .file(let file) where file.isFileURL:
                try await OperationQueue.reading.run { () throws(RenderingError) -> (Data, Stat?) in
                    let version = try RenderingError.require(fileVersion, or: .unreadable(file))
                    let bytes = try RenderingError.bridging(as: RenderingError.interrupted) { try [file].withSecurityScope { try file.contents(maximumBytes: Int(version.size)) } }
                    return (try RenderingError.require(bytes, or: .unreadable(file)), version)
                }
            case .file, .movie: throw .refused(.init(.unsupported, stating: "Camera RAW development requires a local file or image data"))
            }
        try RenderingError.checkCancellation()
        let hint = type ?? url.flatMap { UTType(filenameExtension: $0.pathExtension, conformingTo: .rawImage) }
        let filter = try RenderingError.require(CIRAWFilter(imageData: data, identifierHint: hint?.identifier), or: .unreadable(url, as: "a camera RAW image"))
        try configure(filter)
        try RenderingError.checkCancellation()
        switch resourceTimeout {
        case nil: break
        case let timeout?:
            let downloaded = Deferred<Void, RenderingError>()
            let progress = filter.downloadResources(timeout: timeout / .seconds(1)) { error in downloaded.resolve(with: error.map { .failure(.interrupted($0 as NSError)) } ?? .success(())) }
            try await withTaskCancellationHandler { () async throws(RenderingError) in
                try await downloaded.value()
            } onCancel: {
                progress.cancel()
            }
        }
        let image = try RenderingError.require(
            filter[keyPath: output], or: output == \CIRAWFilter.outputImage ? .renderFailed(nil) : .refused(.init(.absent, stating: "The requested image is absent from this camera RAW file")))
        let revision = try RasterRevision(image, metadata: ImageSource.data(data).metadata())
        try RenderingError.checkCancellation()
        try RenderingError.require(version == nil || fileVersion == version, .cancelled)
        return revision
    }
}
