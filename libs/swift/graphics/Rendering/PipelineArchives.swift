internal import CryptoKit
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

struct PipelineArchives: Sendable {
    static var sharedDirectory: URL? {
        let environment = ProcessInfo.processInfo.environment
        return switch (environment["MTL_SHADER_VALIDATION"], environment["METAL_PIPELINE_ARCHIVE_DIR"]) {
        case ("1", _): nil
        case (_, let path?) where !path.isEmpty: URL(filePath: path, directoryHint: .isDirectory)
        default: URL.cachesDirectory.appending(component: "metal-pipeline-archives", directoryHint: .isDirectory)
        }
    }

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
        self.init(folder: family.appending(component: hash.finalize().hexEncodedString(), directoryHint: .isDirectory), built: bytes == nil ? library?.modified : nil)
    }

    func load<Archive>(_ open: (URL) -> Archive?) -> [Archive] {
        let files = folder.entries.filter { !$0.hasDirectoryPath }
        let loaded = files.sorted { first, second in first.lastPathComponent < second.lastPathComponent }.map { file in (file: file, archive: isCurrent(file) ? open(file) : nil) }
        loaded.filter { $0.archive == nil }.forEach { try? FileManager.default.removeItem(at: $0.file) }
        return loaded.compactMap(\.archive)
    }

    func next() throws(RenderingError) -> URL {
        let refusal: (NSError) -> RenderingError = { [folder] error in .archiveSerializationFailed(folder, error) }
        try RenderingError.bridging(as: refusal) { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return folder.appending(component: UUID().uuidString).appendingPathExtension("metallib")
    }

    func save(_ serialize: (URL) throws(RenderingError) -> Void) throws(RenderingError) {
        let file = try next()
        let staging = folder.appending(component: "." + file.lastPathComponent)
        let manager = FileManager.default
        defer { _ = try? manager.removeItem(at: staging) }
        try serialize(staging)
        try RenderingError.bridging(as: { .archiveSerializationFailed(file, $0) }, { try manager.moveItem(at: staging, to: file) })
        let files = folder.entries.filter { $0.pathExtension == file.pathExtension && $0.lastPathComponent != file.lastPathComponent }
        let variants = folder.deletingLastPathComponent().entries.filter { $0.hasDirectoryPath && $0.lastPathComponent != folder.lastPathComponent }
        files.newestFirst.dropFirst(7).forEach { try? manager.removeItem(at: $0) }
        variants.newestFirst.dropFirst(5).forEach { try? manager.removeItem(at: $0) }
    }

    private func isCurrent(_ file: URL) -> Bool {
        switch (file.modified, built) {
        case (let written?, let built?): written >= built
        case (nil, _), (_, nil): true
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    func pipelineArchive(at url: URL) throws(RenderingError) -> any MTL4Archive {
        let unreadable: (NSError) -> RenderingError = { error in .archiveSerializationFailed(url, error) }
        let file = try RenderingError.bridging(as: unreadable) { try Data(contentsOf: url, options: .alwaysMapped) }
        let slices = file.dropFirst(4).prefix(4).reduce(0) { count, byte in count << 8 | Int(byte) }
        return switch file.starts(with: [0xCB, 0xFE, 0xBA, 0xBE]) && file.count >= 8 + 20 * slices {
        case true: try RenderingError.bridging(as: unreadable) { try makeArchive(url: url) }
        case false: throw unreadable(CocoaError(.fileReadCorruptFile) as NSError)
        }
    }
}

extension URL {
    fileprivate var entries: [URL] { (try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)) ?? [] }
    fileprivate var modified: Date? { (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
}

extension Array where Element == URL { fileprivate var newestFirst: [URL] { sorted { lhs, rhs in (lhs.modified ?? .distantPast) > (rhs.modified ?? .distantPast) } } }
