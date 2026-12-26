internal import CryptoKit
internal import Foundation
@unsafe @preconcurrency internal import Metal

// --- [VALUES] --------------------------------------------------------------------------

private let archiveFamilyLimit = 6
private let archiveFileLimit = 8

// --- [TYPES] ---------------------------------------------------------------------------

struct PipelineArchives: Sendable {
    private let folder: URL
    private let family: URL?
    private let built: Date?

    init(folder: URL, built: Date?) {
        self.folder = folder
        family = nil
        self.built = built
    }

    init(of bundle: ShaderBundle, in folder: URL, device: (any MTLDevice)? = nil) {
        let resources = bundle.resources
        let family = folder.appending(component: resources.bundleURL.deletingPathExtension().lastPathComponent, directoryHint: .isDirectory)
        let library = resources.url(forResource: "default", withExtension: "metallib")
        let key = Self.key(for: library, device: device)
        self.folder = family.appending(component: key, directoryHint: .isDirectory)
        self.family = family
        built = library?.modified
    }

    func load<Archive>(_ open: (URL) -> Archive?) -> [Archive] {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let loaded = files.sorted { first, second in first.lastPathComponent < second.lastPathComponent }.map { file in (file: file, archive: isCurrent(file) ? open(file) : nil) }
        loaded.filter { $0.archive == nil }.forEach { try? manager.removeItem(at: $0.file) }
        _ = loaded.isEmpty ? nil : (try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.path(percentEncoded: false)))
        return loaded.compactMap(\.archive)
    }

    func next() throws(RenderingError) -> URL {
        let manager = FileManager.default
        let refusal: (NSError) -> RenderingError = { [folder] error in .archiveSerializationFailed(folder, error) }
        try RenderingError.bridging(as: refusal) { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        _ = try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.path(percentEncoded: false))
        evict(in: folder, limit: archiveFileLimit - 1, keeping: nil)
        _ = family.map { parent in evict(in: parent, limit: archiveFamilyLimit, keeping: folder.lastPathComponent) }
        return folder.appending(component: UUID().uuidString).appendingPathExtension("metallib")
    }

    private func isCurrent(_ file: URL) -> Bool {
        switch (file.modified, built) {
        case (let written?, let built?): written >= built
        case (nil, _), (_, nil): true
        }
    }

    private func evict(in directory: URL, limit: Int, keeping current: String?) {
        let manager = FileManager.default
        let entries = ((try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.lastPathComponent != current }
        let sorted = entries.sorted { first, second in (first.modified ?? .distantPast) > (second.modified ?? .distantPast) }
        sorted.dropFirst(max(0, limit)).forEach { entry in _ = try? manager.removeItem(at: entry) }
    }

    private static func key(for library: URL?, device: (any MTLDevice)?) -> String {
        var hasher = SHA256()
        _ = library.flatMap { url in try? Data(contentsOf: url, options: .mappedIfSafe) }.map { data in hasher.update(data: data) }
        hasher.update(data: Data([0]))
        hasher.update(data: Data(ProcessInfo.processInfo.operatingSystemVersionString.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data((device?.name ?? "").utf8))
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: Data(hasher.finalize()).prefix(16).flatMap { byte in [digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]] }, as: UTF8.self)
    }
}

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

extension URL { fileprivate var modified: Date? { (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate } }
