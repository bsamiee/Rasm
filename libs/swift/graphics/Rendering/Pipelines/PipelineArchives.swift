internal import CryptoKit
internal import Encoding
internal import Files
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.internal) struct PipelineArchives: Sendable {
    @Init(.internal) private let folder: URL
    @Init(.internal) private let built: Date?

    init(of bundle: ShaderBundle, in folder: URL, device: any MTLDevice) {
        let resources = bundle.resources
        let identity = Data(resources.bundleURL.standardizedFileURL.absoluteString.utf8)
        let family = folder.appending(component: SHA256.hash(data: identity).hexEncodedString(), directoryHint: .isDirectory)
        let library = resources.url(forResource: "default", withExtension: "metallib")
        let bytes = library.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
        var hash = SHA256()
        hash.update(data: Data("\(device.name)\0\(ProcessInfo.processInfo.operatingSystemVersionString)\0".utf8))
        hash.update(data: bytes ?? identity)
        self.init(folder: family.appending(component: hash.finalize().hexEncodedString(), directoryHint: .isDirectory), built: bytes == nil ? (try? library?.status())?.modificationDate : nil)
    }

    static var validatesShaders: Bool { ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] == "1" }

    static var sharedDirectory: URL? {
        switch ProcessInfo.processInfo.environment["METAL_PIPELINE_ARCHIVE_DIR"] {
        case _ where validatesShaders: nil
        case let path? where !path.isEmpty: URL(filePath: path, directoryHint: .isDirectory)
        default: URL.cachesDirectory.appending(component: "metal-pipeline-archives", directoryHint: .isDirectory)
        }
    }

    func load<Archive>(_ open: (URL) -> Archive?) -> [Archive] {
        folder.newest(.regular, where: \.isArchive).compactMap { url, modified -> Archive? in
            let stale = built.map { modified < $0 } ?? false
            let archive = stale ? nil : open(url)
            let discard = stale || (archive == nil && !url.holdsArchive && FileManager.default.isReadableFile(atPath: url.path(percentEncoded: false)))
            try? (discard ? url : nil)?.localPath.unlink()
            return archive
        }
    }

    func next() throws(RenderingError) -> URL {
        try RenderingError.archiving(at: folder) { try folder.createDirectory() }
        return folder.appending(component: UUID().uuidString).appendingPathExtension("metallib")
    }

    func prune(keeping file: URL, limits: PipelineLibrary.CacheLimits = .init()) {
        let older = folder.newest(.regular) { url in url.lastPathComponent != file.lastPathComponent && url.isArchive }
        older.dropFirst(max(1, limits.archivesPerLibrary) - 1).forEach { archive in try? archive.url.localPath.unlink() }
        let family = folder.deletingLastPathComponent()
        let variants = family.newest(.directory) { url in url.lastPathComponent != folder.lastPathComponent && url.isLibraryVersion }
        variants.dropFirst(max(1, limits.libraryVersions) - 1).forEach { $0.url.removeOwnedArchives() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderingError {
    static func archiving<Value: ~Copyable, Failure: Error>(at url: URL, _ body: () throws(Failure) -> Value) throws(Self) -> Value { try bridging(as: { .archiveSerializationFailed(url, $0) }, body) }
}

extension MTLDevice {
    func pipelineArchive(at url: URL) throws(RenderingError) -> any MTL4Archive {
        try RenderingError.archiving(at: url) {
            _ = try url.checkResourceIsReachable()
            try CocoaError.require(url.holdsArchive, CocoaError(.fileReadCorruptFile))
            return try makeArchive(url: url)
        }
    }
}

extension URL {
    fileprivate func newest(_ type: FileType, where wanted: (URL) -> Bool) -> [(url: URL, modified: Date)] {
        let managed = [deletingLastPathComponent(), self].allSatisfy { (try? $0.status(followingLinks: false))?.type == .directory }
        let files = managed ? entries(where: wanted) : []
        return files.compactMap { url, result -> (url: URL, modified: Date)? in
            switch try? result.get() {
            case let status? where status.type == type: (url, status.modificationDate)
            default: nil
            }
        }.sorted { newer, older in newer.modified > older.modified }
    }

    fileprivate func removeOwnedArchives() {
        let files = try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil)
        switch files {
        case let files? where entries(among: files).allSatisfy({ $0.url.isArchive && (try? $0.status.get())?.type == .regular }):
            files.forEach { file in try? file.localPath.unlink() }
            try? localPath.removeDirectory()
        default: break
        }
    }

    fileprivate var isLibraryVersion: Bool {
        let name = lastPathComponent
        return name.utf8.count == SHA256.Digest.byteCount * 2 && name.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    fileprivate var isArchive: Bool { pathExtension == "metallib" && UUID(uuidString: deletingPathExtension().lastPathComponent) != nil }
    fileprivate var holdsArchive: Bool { unsafe withUnsafeFileSystemRepresentation { path in unsafe path.map(scheduling_archive_readable) ?? false } }
}
