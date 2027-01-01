private import Algorithms
private import AsyncAlgorithms
internal import Concurrency
private import Configuration
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import Observation
private import System

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class SettingsStore {
    @DomainError nonisolated enum Failure: AggregateError, CancellableError {
        case cancelled
        case configurationNotFound(String)
        case ambiguousConfiguration(String)
        case profileNotFound(Profile.ID)
        case missingFile(URL)
        case notWritable(URL)
        case changedOutsideApp(URL)
        case editedDuringOperation(URL)
        case file(FileError)
        case preferences(HostingError)
        case aggregate([Self])

        init(_ error: FileError) {
            self =
                switch error {
                case .cancelled: .cancelled
                default: .file(error)
                }
        }

        var errorDescription: String? {
            switch self {
            case .file(.decoding(let error, let path)):
                let message =
                    switch error {
                    case .typeMismatch(_, let detail), .valueNotFound(_, let detail), .keyNotFound(_, let detail), .dataCorrupted(let detail): detail.debugDescription
                    @unknown default: error.localizedDescription
                    }
                let field = error.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: "/")
                return [path?.string, field, message].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
            default: return reason.description
            }
        }
    }

    private nonisolated enum Update: Sendable {
        case edit
        case file(Result<Void, FileError>)
    }

    private static let locations: ConfigKey = "configurations"
    private let identity: AppIdentity
    private let retention: Int
    private let writeDelay: Duration
    private let writes = AsyncLock()
    private let edits = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
    @ObservationIgnored private var accepted: ConfigurationFile.Version?
    @ObservationIgnored private var opening: (document: JSONDocument<Preferences>, depth: Int)?
    @ObservationIgnored private var generation = 0
    private var document = JSONDocument(Preferences())
    private var history: [ConfigurationFile.RestorePoint] = []

    let undoManager = UndoManager()
    private(set) var configurations: [URL]

    init(identity: AppIdentity = .current, retention: Int = 20, writeDelay: Duration = .milliseconds(250)) {
        (self.identity, self.retention, self.writeDelay) = (identity, max(0, retention), writeDelay)
        let paths = identity.settings.stringArray(forKey: Self.locations, default: [])
        configurations = Array(paths.lazy.map { URL(filePath: $0).standardizedFileURL }.uniqued())
    }

    var url: URL { configurations.first ?? identity.state.appending(component: "settings.json") }
    var restorePoints: [URL] { history.prefix(retention).map(\.url) }

    var preferences: Preferences {
        get { document.known }
        set { edit(JSONDocument(newValue, keeping: document)) }
    }

    private var file: ConfigurationFile { configuration(at: url) }
    private func configuration(at location: URL) -> ConfigurationFile { ConfigurationFile(location, directory: identity.state, retention: retention) }

    // --- [EDITING]

    func editingChanged(_ active: Bool) {
        switch opening {
        case nil where active: opening = (document, 1)
        case let current? where !active && current.depth == 1:
            opening = nil
            finish(current.document)
        case .some: opening?.depth += active ? 1 : -1
        case nil: break
        }
    }

    private func finish(_ previous: JSONDocument<Preferences>) {
        switch previous {
        case document: break
        default: undoManager.registerUndo(withTarget: self) { $0.edit(previous) }
        }
        edits.continuation.yield(url)
    }

    private func edit(_ next: JSONDocument<Preferences>) {
        let interrupted = undoManager.isUndoing || undoManager.isRedoing ? opening.take() : nil
        switch next {
        case document where interrupted == nil: break
        default:
            generation += 1
            let previous = exchange(&document, with: next)
            switch opening {
            case nil: finish(interrupted?.document ?? previous)
            case .some: break
            }
        }
    }

    func reset() { edit(JSONDocument(Preferences())) }

    // --- [LIFETIME]

    func load() throws(Failure) {
        let active = file
        history = try active.history()
        try accept(active.open(configurations.isEmpty ? .initial : .existing), at: url)
    }

    private func accept(_ next: ConfigurationFile.Version, at location: URL) throws(Failure) {
        switch configurations.first {
        case location where accepted != nil && next.document == document:
            accepted = next
            return
        case location: break
        default:
            let ordered = [location] + configurations.filter { $0 != location }
            try Failure.catching(identity.store(ordered.map { $0.path(percentEncoded: false) }, forKey: Self.locations), as: Failure.preferences)
            configurations = ordered
        }
        undoManager.removeAllActions()
        generation += 1
        (accepted, document) = (next, next.document)
    }

    func run(in session: Session) async {
        let files = Observations { [self] in url }.removeDuplicates().flatMapLatest { url in FileEvent.changes(of: [url]).results().map { @Sendable in (url, Update.file($0)) } }
        let pending = edits.stream.debounce(for: writeDelay).map { @Sendable in ($0, Update.edit) }
        await merge(files, pending).forEach { location, event in
            do throws(Failure) {
                try await writes.withLock { () async throws(Failure) in
                    switch event {
                    case _ where location != url: break
                    case .file(.failure(let error)): throw Failure(error)
                    case _ where opening == nil: try await synchronize(event)
                    case .edit, .file: break
                    }
                }
            } catch .cancelled {} catch { session.report(error) }
        }
    }

    private func synchronize(_ event: Update) async throws(Failure) {
        let incoming = try await file.reload(accepted)
        switch (event, accepted) {
        case _ where opening != nil: return
        case (_, nil) where generation == 0: try accept(incoming, at: url)
        case (.file, let prior?) where prior.revision == incoming.revision: break
        case (_, let prior) where incoming.document == document || incoming.document == prior?.document:
            accepted = incoming
            try await save()
        default: try await publish(.reload(incoming), preserving: document)
        }
    }

    func flush() async throws(Failure) { try await withTaskCancellationShield { () async throws(Failure) in try await writes.withLock { () async throws(Failure) in try await save() } } }

    private func save() async throws(Failure) {
        let next = document
        switch accepted {
        case let prior? where prior.document != next: try await publish(.write(next, replacing: prior.revision), preserving: prior.document)
        case nil where generation > 0: throw .missingFile(url)
        default: break
        }
    }

    private func publish(_ change: ConfigurationFile.Change, preserving previous: JSONDocument<Preferences>?) async throws(Failure) {
        let requested = generation
        let draft = document
        let update = try await file.commit(change, preserving: previous, history: history)
        history = update.history
        let warning = update.warning.map(Failure.file)
        switch change {
        case .reload:
            try requireUnchanged(requested)
            let clean = accepted?.document == draft
            try accept(update.version, at: url)
            switch previous {
            case let value? where !clean:
                finish(value)
                throw Failure.changedOutsideApp(url).adding([warning])
            default: break
            }
        case .write(let next, _):
            accepted = update.version
            switch next {
            case draft: break
            case _ where generation == requested && opening == nil: edit(next)
            default:
                edits.continuation.yield(url)
                throw Failure.editedDuringOperation(url).adding([warning])
            }
        }
        switch warning {
        case let issue?: throw issue
        case nil: break
        }
    }

    // --- [CONFIGURATIONS]

    private func requireUnchanged(_ requested: Int) throws(Failure) { try Failure.require(requested == generation && opening == nil, .editedDuringOperation(url)) }

    private func transaction(_ operation: (Int) async throws(Failure) -> Void) async throws(Failure) {
        let requested = generation
        try await writes.withLock { () async throws(Failure) in
            try requireUnchanged(requested)
            try await operation(requested)
        }
    }

    func select(name: String) async throws(Failure) {
        let matches = configurations.filter { $0.deletingPathExtension().lastPathComponent == name }
        try Failure.require(matches.count < 2, .ambiguousConfiguration(name))
        try await select(Failure.require(matches.first, or: .configurationNotFound(name)))
    }

    func select(_ url: URL) async throws(Failure) { try await open(url, mode: .existing) }
    func create(at url: URL) async throws(Failure) { try await open(url, mode: .new) }

    private func open(_ location: URL, mode: ConfigurationFile.Mode) async throws(Failure) {
        let selected = location.standardizedFileURL
        try await transaction { requested async throws(Failure) in
            switch accepted {
            case .some: try await save()
            case nil: break
            }
            try requireUnchanged(requested)
            let (loaded, points) = try await configuration(at: selected).select(mode)
            try requireUnchanged(requested)
            try accept(loaded, at: selected)
            history = points
        }
    }

    func export(to destination: URL) async throws(Failure) {
        try await transaction { _ async throws(Failure) in
            switch destination.standardizedFileURL {
            case url: try await save()
            case let target: try await configuration(at: target).export(document, excluding: url)
            }
        }
    }

    func importSettings(from origin: URL) async throws(Failure) { try await replace(from: origin) }

    func restore(_ point: URL) async throws(Failure) { try await restore(profile: nil, from: point) }

    func restore(profile: Profile.ID?, from point: URL) async throws(Failure) {
        let selected = try Failure.require(history.prefix(retention).first { $0.url == point }, or: .missingFile(point))
        try await replace(from: point, restoring: selected, profile: profile)
    }

    private func replace(from origin: URL, restoring point: ConfigurationFile.RestorePoint? = nil, profile: Profile.ID? = nil) async throws(Failure) {
        try await transaction { requested async throws(Failure) in
            let revision = try await file.replacement(for: accepted)
            let selected = try await configuration(at: origin).importing(point)
            try requireUnchanged(requested)
            let incoming =
                try profile.map { id throws(Failure) in
                    var restored = document
                    try restored.known.profiles.restore(id, from: selected.known.profiles)
                    return restored
                } ?? selected
            switch accepted {
            case let prior? where prior.revision == revision && incoming == document: try await save()
            default: try await publish(.write(incoming, replacing: revision), preserving: generation == 0 ? nil : document)
            }
        }
    }
}
