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
        self.layout = layout
        let documents = Set(layout.apps.flatMap(\.files))
        bookmarks = Dictionary(uniqueKeysWithValues: documents.compactMap { url in Result { try url.bookmarkData() }[case: \.success].map { bookmark in (url.absoluteString, bookmark) } })
    }

    init(from decoder: any Decoder) throws(any Error) {
        layout = try WorkspaceLayoutSnapshot(from: decoder)
        bookmarks = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([String: Data].self, forKey: .bookmarks) ?? [:]
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        try layout.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(bookmarks, forKey: .bookmarks)
    }

    var located: WorkspaceLayoutSnapshot { WorkspaceLayoutSnapshot(id: layout.id, name: layout.name, displays: layout.displays, apps: layout.apps.map { app in app.replacingFiles(with: current) }) }

    private func current(_ url: URL) -> URL {
        switch (FileManager.default.fileExists(atPath: url.path(percentEncoded: false)), bookmarks[url.absoluteString]) {
        case (false, let bookmark?):
            var isStale = false
            return Result { try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale) }[case: \.success] ?? url
        case (true, _), (false, nil): return url
        }
    }
}

struct LayoutPersistence: Sendable {
    let loadAll: @Sendable () async throws(WindowControlError) -> [WorkspaceLayoutSnapshot]
    let save: @Sendable (WorkspaceLayoutSnapshot) async throws(WindowControlError) -> Void
    let delete: @Sendable (WorkspaceLayoutSnapshot.ID) async throws(WindowControlError) -> Void
    var located: @Sendable (WorkspaceLayoutSnapshot) async -> WorkspaceLayoutSnapshot = { layout in layout }

    static func file(directory: FilePath, onFailure: @escaping @Sendable (WindowControlError) -> Void = { _ in }) -> Self {
        let path: @Sendable (WorkspaceLayoutSnapshot.ID) -> FilePath = { id in directory.appending("\(id.rawValue.uuidString).json") }
        let stored: @Sendable (FilePath) throws(WindowControlError) -> StoredLayout = { file throws(WindowControlError) in
            try persisting(file) { url in try JSONDecoder(dateDecodingStrategy: .iso8601).decode(StoredLayout.self, from: Data(contentsOf: url)) }
        }
        return Self(
            loadAll: { () throws(WindowControlError) in
                let files = try persisting(directory) { url in
                    try url.ifPresent { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? []
                }
                return files.filter { file in file.pathExtension == "json" }.sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }.compactMap { file in
                    switch Result(catching: { () throws(WindowControlError) in try stored(file.filePath) }) {
                    case .success(let layout): return layout.located
                    case .failure(let failure):
                        onFailure(failure)
                        return nil
                    }
                }
            },
            save: { layout throws(WindowControlError) in
                try persisting(path(layout.id)) { url in try url.writeAtomically(JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(StoredLayout(layout))) }
            }, delete: { id throws(WindowControlError) in _ = try persisting(path(id)) { url in try url.ifPresent { try FileManager.default.removeItem(at: url) } } },
            located: { layout in Result { () throws(WindowControlError) in try stored(path(layout.id)) }[case: \.success]?.located ?? layout })
    }

    private static func persisting<Value>(_ path: FilePath, _ body: (URL) throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(body(path.url)) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceAppSnapshot {
    fileprivate var files: [URL] { [documentURL, launchTarget?.file].compactMap(\.self).filter(\.isFileURL) }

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
