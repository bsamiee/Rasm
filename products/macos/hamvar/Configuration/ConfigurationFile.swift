private import Concurrency
private import CryptoKit
internal import Encoding
internal import Files
internal import Foundation
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ConfigurationFile: Sendable {
    struct Version: Sendable {
        let document: JSONDocument<Preferences>
        let revision: Stat.Revision
    }

    struct RestorePoint: Sendable {
        let url: URL
        let date: Date
        let revision: Stat.Revision

        fileprivate func discard() -> FileError? {
            do throws(FileError) {
                let path = try url.localPath
                switch try url.status(followingLinks: false) {
                case nil: break
                case let current? where current.type == .regular && current.revision == revision: try FileError.catching(at: path) { try path.unlink() }
                default: return .system(.resourceBusy, at: path)
                }
                return nil
            } catch { return error }
        }
    }

    enum Mode: Sendable {
        case existing
        case new
        case initial
    }

    enum Change: Sendable {
        case write(JSONDocument<Preferences>, replacing: Stat.Revision?)
        case reload(Version)
    }

    private let url: URL
    private let directory: URL
    private let retention: Int

    init(_ url: URL, directory: URL, retention: Int) {
        self.url = url
        self.directory = directory.appending(component: "Restore Points", directoryHint: .isDirectory)
        self.retention = retention
    }

    private func document(at location: URL) -> JSONFile<JSONDocument<Preferences>> {
        JSONFile(location, encoder: JSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
    }

    private func destination(excluding selected: URL? = nil) throws(SettingsStore.Failure) -> Stat.Revision? {
        let target = url.resolvingSymlinksInPath()
        let archived = target.pathComponents.starts(with: directory.resolvingSymlinksInPath().pathComponents)
        try SettingsStore.Failure.require(!archived && target != selected?.resolvingSymlinksInPath(), .notWritable(url))
        let revision = try SettingsStore.Failure.catching(url.status()?.revision, as: SettingsStore.Failure.file)
        let writable = revision == nil || [target, target.deletingLastPathComponent()].allSatisfy { FileManager.default.isWritableFile(atPath: $0.path(percentEncoded: false)) }
        try SettingsStore.Failure.require(writable, .notWritable(url))
        return revision
    }

    // --- [READING]

    func open(_ mode: Mode, reusing previous: Version? = nil) throws(SettingsStore.Failure) -> Version {
        switch (mode, try destination()) {
        case (.new, _), (.initial, nil):
            let value = JSONDocument(Preferences())
            let revision = try SettingsStore.Failure.catching(document(at: url).write(value, replacing: nil), as: SettingsStore.Failure.init)
            return Version(document: value, revision: revision)
        case (.existing, _), (.initial, .some): return try read(reusing: previous)
        }
    }

    @concurrent func select(_ mode: Mode) async throws(SettingsStore.Failure) -> (Version, [RestorePoint]) {
        let points = try history()
        return (try open(mode), points)
    }

    private func read(reusing previous: Version? = nil) throws(SettingsStore.Failure) -> Version {
        let saved = try SettingsStore.Failure.catching(document(at: url).readWithRevision(reusing: previous.map { ($0.document, $0.revision) }), as: SettingsStore.Failure.init)
        let value = try SettingsStore.Failure.require(saved, or: .missingFile(url))
        return Version(document: value.value, revision: value.revision)
    }

    @concurrent func reload(_ previous: Version?) async throws(SettingsStore.Failure) -> Version { try open(.existing, reusing: previous) }

    @concurrent func importing(_ point: RestorePoint?) async throws(SettingsStore.Failure) -> JSONDocument<Preferences> {
        let value = try read()
        switch point {
        case let point?:
            let current = try SettingsStore.Failure.catching(url.status(followingLinks: false), as: SettingsStore.Failure.file)
            try SettingsStore.Failure.require(current?.revision == point.revision && value.revision == point.revision, .changedOutsideApp(url))
        case nil: break
        }
        return value.document
    }

    @concurrent func replacement(for previous: Version?) async throws(SettingsStore.Failure) -> Stat.Revision? {
        let current = try destination()
        switch current {
        case nil, previous?.revision: return current
        default:
            do throws(SettingsStore.Failure) { _ = try read() } catch .file(.decoding) { return current }
            throw .changedOutsideApp(url)
        }
    }

    // --- [PUBLICATION]

    @concurrent func export(_ value: JSONDocument<Preferences>, excluding selected: URL) async throws(SettingsStore.Failure) {
        let revision = try destination(excluding: selected)
        _ = try SettingsStore.Failure.catching(document(at: url).write(value, replacing: revision), as: SettingsStore.Failure.init)
    }

    @concurrent func commit(
        _ change: Change, preserving previous: JSONDocument<Preferences>?, history: [RestorePoint]
    ) async throws(SettingsStore.Failure) -> (version: Version, history: [RestorePoint], warning: FileError?) {
        try SettingsStore.Failure.checkCancellation()
        let current = try destination()
        let expected: Stat.Revision? =
            switch change {
            case .write(_, let revision): revision
            case .reload(let incoming): incoming.revision
            }
        try SettingsStore.Failure.require(current == expected, .changedOutsideApp(url))
        let point = try SettingsStore.Failure.catching(record(previous, after: history.first), as: SettingsStore.Failure.init)
        let publication = Result { () throws(FileError) -> Version in
            switch change {
            case .write(let value, let revision): return Version(document: value, revision: try document(at: url).write(value, replacing: revision))
            case .reload(let incoming):
                let status = try url.status()
                let path = try url.localPath
                try FileError.require(status?.revision == incoming.revision, .system(.resourceBusy, at: path))
                return incoming
            }
        }
        let receipt: Result<(Version, FileError?), SettingsStore.Failure> = publication.map { ($0, nil) }.flatMapError { error in
            switch (error.committedReplacement, change) {
            case (.some, .write(let value, _)):
                return Result { () throws(SettingsStore.Failure) in
                    let version = try withTaskCancellationShield { () throws(SettingsStore.Failure) in try read() }
                    try SettingsStore.Failure.require(version.document == value, .changedOutsideApp(url))
                    return (version, error)
                }.mapError { $0.adding([.file(error)]) }
            default:
                let failure: SettingsStore.Failure =
                    switch error {
                    case .system(.resourceBusy, _): .changedOutsideApp(url)
                    default: .init(error)
                    }
                return .failure(failure.adding([point?.discard().map(SettingsStore.Failure.file)]))
            }
        }
        let (version, warning) = try receipt.get()
        let points = [point].compactMap(\.self) + history
        let failures = points.dropFirst(retention).map { $0.discard() }
        return (version, Array(points.prefix(retention)), FileError([warning] + failures))
    }

    // --- [RESTORE_POINTS]

    private func archive() throws(FileError) -> URL {
        let key = SHA256.hash(bytes: url.standardizedFileURL.absoluteString.utf8Span.span.bytes).hexEncodedString()
        let folder = directory.appending(component: key, directoryHint: .isDirectory)
        let locations = try [directory, folder].map { location throws(FileError) in try location.status(followingLinks: false) }
        try FileError.require(locations.allSatisfy { $0 == nil || $0?.type == .directory }, .invalidPath(folder))
        return folder
    }

    func history() throws(SettingsStore.Failure) -> [RestorePoint] {
        do throws(FileError) {
            let folder = try archive()
            let entries = try FileError.ifPresent(folder) { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? []
            return try entries.filter { $0.pathExtension == "json" }.map { entry throws(FileError) -> RestorePoint? in
                let name = entry.deletingPathExtension().lastPathComponent
                switch try? Date.ISO8601FormatStyle.fractionalISO8601.parse(name) {
                case let stamp? where stamp.formatted(.fractionalISO8601) == name:
                    return try entry.status(followingLinks: false).flatMap { $0.type == .regular ? RestorePoint(url: entry, date: stamp, revision: $0.revision) : nil }
                default: return nil
                }
            }.compactMap(\.self).sorted(using: KeyPathComparator(\.date, order: .reverse))
        } catch { throw .file(error) }
    }

    private func record(_ previous: JSONDocument<Preferences>?, after latest: RestorePoint?) throws(FileError) -> RestorePoint? {
        switch previous {
        case let previous? where retention > 0:
            let stamp = max(Date.now, (latest?.date ?? .distantPast) + Duration.milliseconds(1) / .seconds(1))
            let point = try archive().appending(component: "\(stamp.formatted(.fractionalISO8601)).json")
            let revision = try document(at: point).write(previous, replacing: nil)
            return RestorePoint(url: point, date: stamp, revision: revision)
        default: return nil
        }
    }
}
