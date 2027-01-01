internal import CryptoKit
internal import Encoding
internal import Files
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct PipelineArchives: Sendable {
    private let folder: URL
    private let built: Date?

    init(folder: URL, built: Date?) {
        self.folder = folder
        self.built = built
    }

    init(of bundle: ShaderBundle, in folder: URL, device: any MTLDevice) {
        let resources = bundle.resources
        let family = folder.appending(component: resources.bundleURL.deletingPathExtension().lastPathComponent, directoryHint: .isDirectory)
        let library = resources.url(forResource: "default", withExtension: "metallib")
        let bytes = library.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        var hash = SHA256()
        hash.update(data: Data("\(device.name)\0\(ProcessInfo.processInfo.operatingSystemVersionString)\0".utf8))
        hash.update(data: bytes ?? Data(resources.bundleURL.absoluteString.utf8))
        self.init(folder: family.appending(component: hash.finalize().hexEncodedString(), directoryHint: .isDirectory), built: bytes == nil ? (try? library?.status())?.modificationDate : nil)
    }

    static var sharedDirectory: URL? {
        let environment = ProcessInfo.processInfo.environment
        return switch (environment["MTL_SHADER_VALIDATION"], environment["METAL_PIPELINE_ARCHIVE_DIR"]) {
        case ("1", _): nil
        case (_, let path?) where !path.isEmpty: URL(filePath: path, directoryHint: .isDirectory)
        default: URL.cachesDirectory.appending(component: "metal-pipeline-archives", directoryHint: .isDirectory)
        }
    }

    func load<Archive>(_ open: (URL) -> Archive?) -> [Archive] {
        folder.archives.compactMap { (file: StoredFile) -> Archive? in
            let isStale = built.map { built in file.modified < built } ?? false
            let archive = isStale ? nil : open(file.url)
            let isMalformed = archive == nil && !file.url.holdsArchive && FileManager.default.isReadableFile(atPath: file.url.path(percentEncoded: false))
            _ = try? (isStale || isMalformed ? file.url : nil)?.remove()
            return archive
        }
    }

    func next() throws(RenderingError) -> URL {
        let refusal: (NSError) -> RenderingError = { [folder] error in .archiveSerializationFailed(folder, error) }
        try RenderingError.bridging(as: refusal) { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return folder.appending(component: UUID().uuidString).appendingPathExtension("metallib")
    }

    func prune(keeping file: URL, limits: PipelineLibrary.CacheLimits = .init()) {
        let older = folder.archives.lazy.filter { archive in archive.url.lastPathComponent != file.lastPathComponent }
        older.dropFirst(max(1, limits.archivesPerLibrary) - 1).forEach { archive in _ = try? archive.url.remove() }
        let variants = folder.deletingLastPathComponent().entries.filter { entry in entry.type == .directory && entry.url.lastPathComponent != folder.lastPathComponent }
        variants.dropFirst(max(1, limits.libraryVersions) - 1).lazy.map { variant in (folder: variant.url, files: variant.url.entries) }.filter { variant in variant.files.allSatisfy(\.url.isArchive) }
            .forEach { variant in
                variant.files.forEach { file in _ = try? file.url.remove() }
                try? variant.folder.localPath.removeDirectory()
            }
    }
}

private struct StoredFile {
    let url: URL
    let type: FileType
    let modified: Date
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    func pipelineArchive(at url: URL) throws(RenderingError) -> any MTL4Archive {
        let unreadable: (NSError) -> RenderingError = { error in .archiveSerializationFailed(url, error) }
        _ = try RenderingError.bridging(as: unreadable) { try url.checkResourceIsReachable() }
        try RenderingError.require(url.holdsArchive, unreadable(CocoaError(.fileReadCorruptFile) as NSError))
        return try RenderingError.bridging(as: unreadable) { try makeArchive(url: url) }
    }
}

extension URL {
    fileprivate var entries: [StoredFile] {
        let listed = (try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil)) ?? []
        let files = listed.compactMap { (url: URL) -> StoredFile? in
            (try? url.status(followingLinks: false)).map { status in StoredFile(url: url, type: status.type, modified: status.modificationDate) }
        }
        return files.sorted { (first: StoredFile, second: StoredFile) -> Bool in first.modified > second.modified }
    }

    fileprivate var archives: [StoredFile] { entries.filter { entry in entry.url.isArchive && entry.type == .regular } }
    fileprivate var isArchive: Bool { pathExtension == "metallib" && UUID(uuidString: deletingPathExtension().lastPathComponent) != nil }
    fileprivate var holdsArchive: Bool { unsafe withUnsafeFileSystemRepresentation { path in unsafe path.map(scheduling_archive_readable) ?? false } }
}
