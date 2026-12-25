internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct PipelineArchives: Sendable {
    private let folder: URL
    private let built: Date?

    init(folder: URL, built: Date?) {
        self.folder = folder
        self.built = built
    }

    init(of bundle: ShaderBundle, in folder: URL) {
        let resources = bundle.resources
        self.init(folder: folder.appending(component: resources.bundleURL.deletingPathExtension().lastPathComponent), built: resources.url(forResource: "default", withExtension: "metallib")?.modified)
    }

    func load<Archive>(_ open: (URL) -> Archive?) -> [Archive] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let loaded = files.sorted { first, second in first.lastPathComponent < second.lastPathComponent }.map { file in (file: file, archive: isCurrent(file) ? open(file) : nil) }
        loaded.filter { $0.archive == nil }.forEach { try? FileManager.default.removeItem(at: $0.file) }
        return loaded.compactMap(\.archive)
    }

    func next() throws(RenderingError) -> URL {
        let refusal: (NSError) -> RenderingError = { [folder] error in .archiveSerializationFailed(folder, error) }
        try RenderingError.bridging(as: refusal) { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return folder.appending(component: UUID().uuidString).appendingPathExtension("metallib")
    }

    private func isCurrent(_ file: URL) -> Bool {
        switch (file.modified, built) {
        case (let written?, let built?): written >= built
        case (nil, _), (_, nil): true
        }
    }
}

extension URL { fileprivate var modified: Date? { (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate } }
