internal import Algorithms
internal import CasePathsCore
internal import Encoding
internal import Files
internal import Foundation
internal import System
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private struct StoredLayout: Codable {
    private enum CodingKeys: String, CodingKey { case bookmarks }

    let layout: WorkspaceLayoutSnapshot
    private let bookmarks: [String: Data]

    init(_ layout: WorkspaceLayoutSnapshot) {
        self.layout = layout.persistable
        bookmarks = layout.files.compactMapValues { url in try? url.bookmarkData() }
    }

    init(from decoder: any Decoder) throws(any Error) {
        layout = try WorkspaceLayoutSnapshot(from: decoder)
        bookmarks = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([String: Data].self, forKey: .bookmarks) ?? [:]
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        try layout.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(bookmarks.isEmpty ? nil : bookmarks, forKey: .bookmarks)
    }

    func located(_ request: WorkspaceLayoutSnapshot) -> WorkspaceLayoutSnapshot {
        let files = (request.id == layout.id ? request.files : [:]).compactMapValues { url in
            bookmarks[url.absoluteString].flatMap { bookmark in
                var isStale = false
                return try? url.status() == nil ? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale) : nil
            }
        }
        return files.isEmpty ? request : WorkspaceLayoutSnapshot(
            id: request.id, name: request.name, displays: request.displays,
            apps: request.apps.map { app in app.replacingFiles { url in files[url.absoluteString] ?? url } })
    }
}

struct LayoutPersistence: Sendable {
    let loadAll: @Sendable () async throws(WindowControlError) -> [WorkspaceLayoutSnapshot]
    let save: @Sendable (WorkspaceLayoutSnapshot) async throws(WindowControlError) -> Void
    let delete: @Sendable (WorkspaceLayoutSnapshot.ID) async throws(WindowControlError) -> Void
    var located: @Sendable (WorkspaceLayoutSnapshot) async -> WorkspaceLayoutSnapshot = { layout in layout }

    static func file(directory: FilePath, onFailure: @escaping @Sendable (WindowControlError) -> Void = { _ in }) -> Self {
        let path: @Sendable (WorkspaceLayoutSnapshot.ID) -> FilePath = { id in directory.appending("\(id.rawValue.uuidString).json") }
        let stored: @Sendable (FilePath) -> StoredLayout? = { file in
            do throws(WindowControlError) {
                return try persisting(file) { url in
                    try url.contents().map { data in try JSONDecoder(dateDecodingStrategy: .iso8601).decode(StoredLayout.self, from: data) }
                }
            } catch {
                onFailure(error)
                return nil
            }
        }
        return Self(
            loadAll: { () throws(WindowControlError) in
                let files = try persisting(directory) { url in
                    try FileError.ifPresent { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? []
                }
                return files.filter { file in file.pathExtension == "json" }.sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }.compactMap { file in
                    stored(directory.appending(file.lastPathComponent)).map { $0.located($0.layout) }
                }
            },
            save: { layout throws(WindowControlError) in
                let file = path(layout.id)
                let bytes = try persisting(file) { _ in try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(StoredLayout(layout)) }
                let diagnostic = try WindowControlError.replacing(file) { () throws(FileError) in try file.url.writeAtomically(bytes) }
                [diagnostic].compactMap(\.self).forEach(onFailure)
            }, delete: { id throws(WindowControlError) in _ = try persisting(path(id)) { url in try url.remove() } },
            located: { layout in stored(path(layout.id))?.located(layout) ?? layout })
    }

    private static func persisting<Value>(_ path: FilePath, _ body: (URL) throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(body(path.url)) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLayoutSnapshot {
    fileprivate var files: [String: URL] {
        apps.lazy.flatMap { app in [app.documentURL, app.launchTarget?.file] }.compactMap(\.self).filter(\.isFileURL).keyed(by: \.absoluteString)
    }
}

extension WorkspaceAppSnapshot {
    fileprivate func replacingFiles(with current: (URL) -> URL) -> Self {
        var app = self
        app.documentURL =
            switch documentURL {
            case let url? where url.isFileURL: current(url)
            default: documentURL
            }
        app.launchTarget =
            switch launchTarget {
            case .file(let url): .file(url: current(url))
            case .appBundle, .url, .executable, nil: launchTarget
            }
        return app
    }
}
