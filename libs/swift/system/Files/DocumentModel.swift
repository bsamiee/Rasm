private import Algorithms
private import AsyncAlgorithms
private import Concurrency
public import Encoding
public import Foundation
internal import MemberwiseInit
public import Observation
private import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum DocumentLocation: ~Sendable {
    case file(URL)
    case defaults(String, in: UserDefaults = .standard)

    public static func directory(
        _ directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask, appropriateFor item: URL? = nil, create: Bool = false, appending path: String,
        manager: FileManager = .default
    ) throws(FileError) -> Self { try FileError.catching { .file(try manager.url(for: directory, in: domain, appropriateFor: item, create: create).appending(path: path)) } }

    public static func applicationGroup(_ identifier: String? = nil, appending path: String) throws(FileError) -> Self { .file(try URL.applicationGroup(identifier).appending(path: path)) }

    public var url: URL? {
        switch self {
        case .file(let location): location.standardizedFileURL
        case .defaults: nil
        }
    }
}

public struct DocumentReference: Identifiable, Hashable, Sendable {
    public let url: URL
    public var id: URL { url }
    public var name: String { url.deletingPathExtension().lastPathComponent }

    public init(_ url: URL) { self.url = url.standardizedFileURL }
}

extension NSFileCoordinator {
    @MainActor public func coordinate<Output: Sendable>(
        _ intents: [NSFileAccessIntent], queue: OperationQueue = OperationQueue(), _ access: @escaping @Sendable ([NSFileAccessIntent]) throws(FileError) -> Output
    ) async throws(FileError) -> Output {
        try await intents.map(\.url).withSecurityScope { () async throws(FileError) in
            let result = Deferred<Output, FileError>()
            coordinate(with: intents, queue: queue) { error in
                result.resolve(
                    with: Result { () throws(FileError) in
                        try error.map { FileError($0) }?.raise()
                        return try access(intents)
                    })
            }
            return try await result.wait().get()
        }
    }
}

public struct FileVersion: Hashable, Identifiable, Sendable {
    public let url: URL
    public let modificationDate: Date

    public enum Kind: Sendable {
        case current
        case other
        case unresolvedConflicts
        case nonlocal
    }

    public static func read<Output: Sendable>(_ kind: Kind, of item: URL, _ transform: @escaping @Sendable (NSFileVersion) throws(any Error) -> Output) async throws(FileError) -> [Output] {
        try await [item].withSecurityScope { () async throws(FileError) in
            let path = try item.localPath
            do {
                let versions: [NSFileVersion] =
                    switch kind {
                    case .current: [NSFileVersion.currentVersionOfItem(at: item)].compactMap(\.self)
                    case .other: NSFileVersion.otherVersionsOfItem(at: item) ?? []
                    case .unresolvedConflicts: NSFileVersion.unresolvedConflictVersionsOfItem(at: item) ?? []
                    case .nonlocal: try await NSFileVersion.nonlocalVersionsOfItem(at: item)
                    }
                return try versions.map(transform)
            } catch { throw FileError(classifying: error, at: path) }
        }
    }

    public var id: URL { url }
}

private struct Contents<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    @JSONDocument var value: Value

    init(_ value: Value, keeping previous: Self? = nil) { _value = JSONDocument(value, keeping: previous?.$value) }

    init(from decoder: any Decoder) throws(any Error) {
        let input = try decoder.singleValueContainer()
        do { _ = try decoder.container(keyedBy: StringCodingKey.self) } catch DecodingError.typeMismatch, DecodingError.valueNotFound {
            _value = JSONDocument(try input.decode(Value.self))
            return
        }
        _value = try input.decode(JSONDocument<Value>.self)
    }

    func encode(to encoder: any Encoder) throws(any Error) {
        var output = encoder.singleValueContainer()
        try $value.unknown.isEmpty ? output.encode(value) : output.encode($value)
    }
}

private struct Revision<Value: Codable & Equatable & Sendable>: Sendable {
    let contents: Contents<Value>
    let revision: Stat.Revision?
    var error: FileError?
    var versions: [FileVersion] = []
    var warning: FileError?

    var cached: (Contents<Value>, Stat.Revision)? { error == nil ? revision.map { (contents, $0) } : nil }
}

private final class FilePresenter: NSObject, NSFilePresenter, Sendable {
    private let location: Mutex<(url: URL, move: (@MainActor @Sendable () -> Void)?)>
    private let moved: @MainActor @Sendable (URL) -> Void
    let changes = AsyncStream<Result<Void, FileError>>.makeStream(bufferingPolicy: .bufferingNewest(1))

    init(_ url: URL, moved: @escaping @MainActor @Sendable (URL) -> Void) {
        location = Mutex((url, nil))
        self.moved = moved
    }

    var presentedItemURL: URL? { location.withLock(\.url) }
    @MainActor func followMove() { location.withLock { $0.move.take() }?() }
    var presentedItemOperationQueue: OperationQueue { .main }

    func presentedItemDidMove(to newURL: URL) {
        location.withLock { [moved] in $0 = (newURL, { moved(newURL) }) }
        presentedItemDidChange()
    }

    func presentedItemDidChange() { changes.continuation.yield(.success(())) }
    func presentedItemDidChangeUbiquityAttributes(_: Set<URLResourceKey>) { presentedItemDidChange() }
    func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        completionHandler(nil)
        presentedItemDidChange()
    }
    func presentedItemDidGain(_: NSFileVersion) { presentedItemDidChange() }
    func presentedItemDidLose(_: NSFileVersion) { presentedItemDidChange() }
    func presentedItemDidResolveConflict(_: NSFileVersion) { presentedItemDidChange() }
}

private struct DocumentFile<Value: Codable & Equatable & Sendable>: Sendable {
    let url: URL
    let options: DocumentModel<Value>.Options
    var presenter: FilePresenter?

    private func file(at location: URL) -> CodableFile<Contents<Value>> {
        CodableFile(location, format: options.format, permissions: options.permissions, durability: options.durability, maximumBytes: options.maximumBytes, attempts: options.attempts)
    }

    private var coordinator: NSFileCoordinator {
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        coordinator.purposeIdentifier = options.purposeIdentifier ?? coordinator.purposeIdentifier
        return coordinator
    }

    @MainActor private func coordinate<Output: Sendable>(_ intent: NSFileAccessIntent, _ perform: @escaping @Sendable (Self) throws(FileError) -> Output) async throws(FileError) -> Output {
        try await coordinator.coordinate([intent]) { granted throws(FileError) in try perform(Self(url: granted[0].url, options: options)) }
    }

    // --- [READING]

    func initial(over previous: Revision<Value>, requiringExisting: Bool) throws(FileError) -> Revision<Value> {
        try [url].withSecurityScope { () throws(FileError) in
            var failure: NSError?
            var output: Result<Revision<Value>, FileError>?
            unsafe coordinator.coordinate(readingItemAt: url, options: options.readingOptions ?? [], error: &failure) { granted in
                output = Result { () throws(FileError) in
                    let read = try Self(url: granted, options: options).read(over: previous)
                    let path = try granted.localPath
                    try FileError.require(!requiringExisting || read.revision != nil, .system(.noSuchFileOrDirectory, at: path))
                    return read
                }
            }
            try failure.map { FileError($0) }?.raise()
            return try FileError.require(output, or: .cancelled).get()
        }
    }

    func read(over previous: Revision<Value>? = nil) throws(FileError) -> Revision<Value> {
        let input = try file(at: url).snapshot(reusing: previous?.cached)
        let contents: Contents<Value>
        switch (input?.value, previous) {
        case (.success(let decoded)?, _): contents = decoded
        case (nil, let previous?) where previous.error != nil && previous.revision == nil:
            try previous.error?.raise()
            contents = previous.contents
        case (_, let previous?): contents = previous.contents
        case (.failure(let error)?, nil): throw error
        case (nil, nil): throw .system(.noSuchFileOrDirectory, at: try url.localPath)
        }
        return Revision(contents: contents, revision: input?.revision, error: input?.value.failure, versions: try versions())
    }

    @MainActor func load(over previous: Revision<Value>? = nil) async throws(FileError) -> Revision<Value> {
        let intent = NSFileAccessIntent.readingIntent(with: url, options: options.readingOptions ?? (previous == nil ? [] : .withoutChanges))
        return try await coordinate(intent) { item throws(FileError) in try item.read(over: previous) }
    }

    // --- [WRITING]

    @MainActor func write(_ contents: Contents<Value>, over previous: Revision<Value>? = nil, replacing replacement: URL.Replacement = .any) async throws(FileError) -> Revision<Value> {
        try await coordinate(.writingIntent(with: url, options: options.writingOptions ?? (previous == nil ? .forReplacing : []))) { item throws(FileError) in
            let condition = previous.map { URL.Replacement.matching($0.revision) } ?? replacement
            let written = try item.file(at: item.url).commit(contents, replacing: condition, preservingVersion: options.versionLimit > 0)
            let versions = Result { () throws(FileError) in try item.versions(removingOlder: true) }
            return Revision(contents: contents, revision: written.status.revision, versions: versions.success ?? [], warning: FileError([written.warning, versions.failure]))
        }
    }

    // --- [VERSIONS]

    private func versions(removingOlder: Bool = false) throws(FileError) -> [FileVersion] {
        let target = try options.versionLimit > 0 ? FileError.ifPresent { () throws(FileError) in try url.canonical() } : nil
        return try target.map { item throws(FileError) in
            let versions = (NSFileVersion.otherVersionsOfItem(at: item) ?? []).compactMap { version in
                version.hasLocalContents && !version.isConflict ? version.modificationDate.map { (version, $0) } : nil
            }.sorted { $0.1 > $1.1 }
            let expired = removingOlder ? versions.dropFirst(options.versionLimit) : []
            try FileError.catching(at: item.localPath) { try expired.forEach { version, _ in try version.remove() } }
            return versions.prefix(options.versionLimit).map { version, date in FileVersion(url: version.url, modificationDate: date) }
        } ?? []
    }

    @MainActor func addVersion(of contents: Contents<Value>) async throws(FileError) -> [FileVersion] {
        switch options.versionLimit {
        case ...0: return []
        default:
            return try await coordinate(.writingIntent(with: url, options: options.writingOptions ?? [])) { item throws(FileError) in
                let target = try item.url.canonical()
                let folder = NSFileVersion.temporaryDirectoryURLForNewVersionOfItem(at: target)
                try FileError.withCleanup { () throws(FileError) in
                    let staged = folder.appending(component: target.lastPathComponent)
                    try item.file(at: staged).write(contents)
                    try FileError.catching(at: target.localPath) { _ = try NSFileVersion.addOfItem(at: target, withContentsOf: staged, options: .byMoving) }
                } cleanup: { () throws(FileError) in
                    _ = try folder.remove()
                }
                return try item.versions(removingOlder: true)
            }
        }
    }
}

private enum DefaultsValue: Decodable {
    case scalar(any Codable & Sendable)
    case array([Self])
    case dictionary([String: Self])

    init(from decoder: any Decoder) throws(any Error) {
        let input = try decoder.singleValueContainer()
        func scalar<T: Codable & Sendable>(_ type: T.Type) -> Self? { (try? input.decode(type)).map { .scalar($0) } }
        func number() -> Self? { scalar(Bool.self) ?? scalar(Int64.self) ?? scalar(UInt64.self) ?? scalar(Double.self) }
        self =
            try input.decodeNil()
            ? .scalar("$null")
            : scalar(String.self) ?? scalar(Data.self) ?? scalar(Date.self) ?? number() ?? input.decodeIfMatching([Self].self).map(Self.array) ?? .dictionary(input.decode([String: Self].self))
    }

    var property: any Sendable {
        switch self {
        case .scalar(let value): value
        case .array(let items): items.map(\.property)
        case .dictionary(let entries): entries.mapValues(\.property)
        }
    }
}

@MainActor extension DocumentLocation {
    fileprivate func initial<Value: Codable & Equatable & Sendable>(over empty: Revision<Value>, requiringExisting: Bool, options: DocumentModel<Value>.Options) throws(FileError) -> Revision<Value> {
        switch self {
        case .file(let url): try DocumentFile<Value>(url: url.standardizedFileURL, options: options).initial(over: empty, requiringExisting: requiringExisting)
        case .defaults(let key, let domain): try Self.read(key, in: domain, initial: empty.contents.value)
        }
    }

    fileprivate func load<Value: Codable & Equatable & Sendable>(
        over previous: Revision<Value>, initial: Value, options: DocumentModel<Value>.Options, presenter: FilePresenter?
    ) async throws(FileError) -> Revision<Value> {
        switch self {
        case .file(let url): try await DocumentFile<Value>(url: presenter?.presentedItemURL ?? url.standardizedFileURL, options: options, presenter: presenter).load(over: previous)
        case .defaults(let key, let domain): try Self.read(key, in: domain, initial: initial)
        }
    }

    private static func read<Value: Codable & Equatable & Sendable>(_ key: String, in defaults: UserDefaults, initial: Value) throws(FileError) -> Revision<Value> {
        let stored = try FileError.catching {
            try defaults.object(forKey: key).map { object in
                let data = try PropertyListSerialization.data(fromPropertyList: [object], format: .binary, options: 0)
                return try PropertyListDecoder().decode([Value].self, from: data)[0]
            }
        }
        return Revision(contents: Contents(stored ?? initial), revision: nil, error: nil)
    }

    fileprivate func write<Value: Codable & Equatable & Sendable>(
        _ next: Contents<Value>, over base: Revision<Value>?, replacing replacement: URL.Replacement, options: DocumentModel<Value>.Options, presenter: FilePresenter?
    ) async throws(FileError) -> Revision<Value> {
        switch self {
        case .file(let url):
            let item = DocumentFile<Value>(url: presenter?.presentedItemURL ?? url.standardizedFileURL, options: options, presenter: presenter)
            return try await item.write(next, over: base, replacing: replacement)
        case .defaults(let key, let defaults):
            let stored = try FileError.catching { try PropertyListDecoder().decode([DefaultsValue].self, from: PropertyListEncoder().encode([next.value])) }
            defaults.set(stored.first?.property, forKey: key)
            return Revision(contents: next, revision: nil, error: nil)
        }
    }

    fileprivate var conflictError: FileError { get throws(FileError) { try url.map { url throws(FileError) in .changedExternally(try url.localPath) } ?? .system(.resourceBusy, at: nil) } }
}

extension UndoManager {
    @MainActor fileprivate static var disabled: UndoManager {
        let manager = UndoManager()
        manager.disableUndoRegistration()
        return manager
    }
}

@MainActor @Observable @dynamicMemberLookup public final class DocumentModel<Value: Codable & Equatable & Sendable> {
    public enum Conflict: Sendable {
        case report
        case keepLocal
        case keepExternal
        case merge(@Sendable (_ base: Value, _ local: Value, _ external: Value) throws(FileError) -> Value)
    }

    @MemberwiseInit(.public) public struct Options: Sendable {
        public var autosavingDelay: Duration = .milliseconds(250)
        public var versionLimit: Int = 0
        public var observesExternalChanges: Bool = false
        public var replacesInvalidContents: Bool = false
        public var isUndoRegistrationEnabled: Bool = false
        public var format: DocumentFormat = .json(encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]), endsWithNewline: true)
        public var conflict: Conflict = .report
        public var readingOptions: NSFileCoordinator.ReadingOptions? = nil
        public var writingOptions: NSFileCoordinator.WritingOptions? = nil
        public var purposeIdentifier: String? = nil
        public var selfEvents: FileEvent.SelfEvents = .include
        public var latency: Duration = .zero
        public var acceptsEvent: @Sendable (FileEvent) -> Bool = { _ in true }
        public var permissions: FilePermissions = .ownerReadWrite
        public var durability: URL.Durability = .ordered
        public var maximumBytes: Int? = nil
        public var attempts: Int = 3
    }

    private struct Field {
        let changes = ObservationRegistrar()
        let differs: (Value, Value) -> Bool
    }

    private enum Change {
        case edit
        case update(Value)
        case replace(Contents<Value>)
        case create(URL.Replacement)
    }

    private struct Catalog {
        let key: String
        let defaults: UserDefaults

        var recent: [URL] { (defaults.stringArray(forKey: key) ?? []).map { URL(filePath: $0) } }
        func save(_ documents: [DocumentReference]) { defaults.set(documents.map { $0.url.path(percentEncoded: false) }, forKey: key) }
    }

    public let undoManager: UndoManager
    public private(set) var location: DocumentLocation
    public var url: URL? { location.url }
    public private(set) var documents: [DocumentReference] { didSet { catalog?.save(documents) } }
    private let catalog: Catalog?
    public private(set) var failure: FileError?
    public private(set) var conflict: (local: Value, external: Value)?
    private let initial: Value
    private let options: Options
    private let fileAccess = AsyncLock()
    private var changeCount: UInt = 0
    private var edit: (original: Contents<Value>, depth: Int)?
    private var saved: Revision<Value>
    @ObservationIgnored private var contents: Contents<Value>
    @ObservationIgnored private var presenter: FilePresenter?
    @ObservationIgnored private var fields: [PartialKeyPath<Value>: Field] = [:]

    public init(_ source: DocumentLocation, initial: Value, options: Options = .init(), catalog: (key: String, defaults: UserDefaults)? = nil) {
        let catalog = catalog.map { Catalog(key: $0.key, defaults: $0.defaults) }
        let recent = catalog?.recent ?? []
        let selected = source.url.flatMap { _ in recent.first }
        let location = selected.map(DocumentLocation.file) ?? source
        let empty = Revision(contents: Contents(initial), revision: nil, error: nil)
        let result = Result { () throws(FileError) in try location.initial(over: empty, requiringExisting: selected != nil, options: options) }
        let read = result.success ?? Revision(contents: empty.contents, revision: nil, error: result.failure)
        (self.initial, self.options, self.location, failure) = (initial, options, location, read.error)
        self.catalog = catalog
        documents = Array((recent + [source.url].compactMap(\.self)).map(DocumentReference.init).uniqued())
        (contents, saved) = (read.contents, read)
        undoManager = options.isUndoRegistrationEnabled ? UndoManager() : .disabled
        undoManager.groupsByEvent = false
    }

    public var versions: [FileVersion] { saved.versions }

    // --- [VALUE]

    public var value: Value {
        get {
            access(keyPath: \.value)
            return contents.value
        }
        set { editContents(with: Contents(newValue, keeping: contents)) }
    }

    public subscript<Member: Equatable>(dynamicMember member: WritableKeyPath<Value, Member>) -> Member {
        get {
            let field = fields[member] ?? Field { previous, next in previous[keyPath: member] != next[keyPath: member] }
            fields[member] = field
            field.changes.access(self, keyPath: \.value)
            return contents.value[keyPath: member]
        }
        set {
            var next = contents
            next.value[keyPath: member] = newValue
            editContents(with: next)
        }
    }

    private func publish(_ next: Contents<Value>) {
        switch next.value {
        case contents.value: contents = next
        default:
            let changed = fields.values.filter { field in field.differs(contents.value, next.value) }
            changed.forEach { field in field.changes.willSet(self, keyPath: \.value) }
            withMutation(keyPath: \.value) { contents = next }
            changed.forEach { field in field.changes.didSet(self, keyPath: \.value) }
        }
    }

    // --- [EDITING]

    public func editing(_ isActive: Bool) {
        switch (edit, isActive) {
        case (nil, true): edit = (contents, 1)
        case (let open?, false) where open.depth == 1:
            edit = nil
            recordChange(from: open.original)
        case (_, true): edit?.depth += 1
        case (_, false): edit?.depth -= 1
        }
    }

    private func editContents(with next: Contents<Value>) {
        let original = contents
        publish(next)
        switch edit {
        case nil: recordChange(from: original)
        case let active? where undoManager.isUndoing || undoManager.isRedoing:
            edit = nil
            recordChange(from: active.original)
        default: return
        }
    }

    private func recordChange(from original: Contents<Value>) {
        switch (original, undoManager.isUndoRegistrationEnabled) {
        case (contents, _): return
        case (_, false): break
        case (_, true):
            undoManager.beginUndoGrouping()
            undoManager.registerUndo(withTarget: self) { model in model.editContents(with: original) }
            undoManager.endUndoGrouping()
        }
        changeCount += 1
    }

    // --- [LIFETIME]

    public func run(clock: some Clock<Duration> = SuspendingClock(), onFailure: @escaping @MainActor (FileError) -> Void = { _ in }) async {
        do throws(FileError) { try failure?.raise() } catch { onFailure(error) }
        async let watching: Void = observeFile(onFailure: onFailure)
        let finished = Observations { [self] in edit == nil ? changeCount : nil }.compactMap(\.self)
        await finished.debounce(for: max(.zero, options.autosavingDelay), clock: clock).forEach { generation in
            do throws(FileError) {
                try await withFileAccess { () async throws(FileError) in
                    switch edit {
                    case nil where changeCount == generation: try await commit()?.warning?.raise()
                    default: return
                    }
                }
            } catch where error.isCancellation {} catch { onFailure(error) }
        }
        await watching
        do throws(FileError) { try await withTaskCancellationShield { () async throws(FileError) in _ = try await save() } } catch { onFailure(error) }
    }

    private func observeFile(onFailure: @escaping @MainActor (FileError) -> Void) async {
        let locations = Observations<URL?, Never>.untilFinished { [self] in options.observesExternalChanges ? .next(url) : .finish }.removeDuplicates()
        await locations.forEachLatest { @MainActor [self] watched in
            switch watched {
            case nil:
                await NotificationCenter.default.messages(of: UserDefaults.self, for: .didChange).forEach { _ in
                    do throws(FileError) { try await withFileAccess { () async throws(FileError) in try await reconcile() } } catch where error.isCancellation {} catch { onFailure(error) }
                }
            case let watched?:
                let item = FilePresenter(watched) { [weak self] destination in
                    self?.location = .file(destination)
                    self?.remember(destination, replacing: watched)
                }
                presenter = item
                NSFileCoordinator.addFilePresenter(item)
                defer {
                    NSFileCoordinator.removeFilePresenter(item)
                    presenter = nil
                }
                let changes = merge(item.changes.stream, FileEvent.changes(of: [watched], selfEvents: options.selfEvents, latency: options.latency, accepting: options.acceptsEvent).results())
                await changes.forEach { change in
                    do throws(FileError) {
                        _ = await Observations { [self] in edit == nil }.contains(true)
                        try await withFileAccess { () async throws(FileError) in
                            try FileError.require(presenter === item && url == watched, .cancelled)
                            try change.get()
                            item.followMove()
                            try await reconcile()
                        }
                    } catch where error.isCancellation {} catch { onFailure(error) }
                }
            }
        }
    }

    private func withFileAccess<Output>(_ work: () async throws(FileError) -> Output) async throws(FileError) -> Output {
        do throws(FileError) { return try await fileAccess.withLock { () async throws(FileError) in try await withTaskCancellationShield(operation: work) } } catch where error.isCancellation {
            throw error
        } catch {
            failure = error
            throw error
        }
    }

    // --- [SAVING]

    @discardableResult public func save(_ change: (Value) -> Value? = { $0 }, to destination: URL? = nil, publishing publish: (Value) -> Void = { _ in }) async throws(FileError) -> Bool {
        try await withFileAccess { () async throws(FileError) in
            let previous = contents
            switch (change(previous.value), destination?.standardizedFileURL) {
            case (nil, _): return false
            case (let next?, let location?) where location != url:
                let copy = DocumentFile<Value>(url: location, options: options)
                try await copy.write(Contents(next, keeping: previous)).warning?.raise()
                return true
            case (let next?, _):
                let written = try await commit(next == previous.value ? .edit : .update(next))
                publish(previous.value)
                return written != nil
            }
        }
    }

    @discardableResult private func commit(_ change: Change = .edit, attempt: Int = 1) async throws(FileError) -> Revision<Value>? {
        let original = contents
        let next: Contents<Value>
        let base: Revision<Value>?
        let replacement: URL.Replacement
        switch change {
        case .edit where contents == saved.contents && !(options.replacesInvalidContents && saved.error != nil && saved.revision != nil): return nil
        case .create(let condition): (next, base, replacement) = (Contents(initial), nil, condition)
        case .replace(let incoming): (next, base, replacement) = (incoming, saved, .any)
        case .update(let value): (next, base, replacement) = (Contents(value, keeping: contents), saved, .any)
        case .edit: (next, base, replacement) = (contents, saved, .any)
        }
        switch (change, base?.error) {
        case (.replace, .decoding?): break
        case (_, .decoding?) where options.replacesInvalidContents: break
        case (_, let error?): throw error
        case (_, nil) where base?.revision != nil && next == saved.contents:
            editContents(with: next)
            return nil
        case (_, nil): break
        }
        do throws(FileError) {
            let result = try await location.write(next, over: base, replacing: replacement, options: options, presenter: presenter)
            (saved, failure, conflict) = (result, result.warning, nil)
            editContents(with: contents == original ? next : contents)
            return result
        } catch where base != nil && attempt < options.attempts && error.isContention {
            try await reconcile(proposing: next, replacing: original)
            return try await commit(.edit, attempt: attempt + 1)
        }
    }

    private func savePendingEdits() async throws(FileError) { while let written = try await commit(), written.contents != contents {} }

    private func reconcile(proposing proposed: Contents<Value>? = nil, replacing original: Contents<Value>? = nil) async throws(FileError) {
        let (previous, starting) = (saved, original ?? contents)
        let found = try await location.load(over: previous, initial: initial, options: options, presenter: presenter)
        switch contents {
        case starting: break
        case _ where proposed == nil: return
        default: throw try location.conflictError
        }
        let (incoming, local) = (found.contents, proposed ?? contents)
        saved = found
        switch found.error {
        case _? where proposed == nil && previous.error != nil && previous.revision == found.revision: return
        case let error?: throw error
        case nil: break
        }
        failure = nil
        switch incoming {
        case previous.contents: publish(local)
        case local: editContents(with: incoming)
        case _ where incoming.value == previous.contents.value && local.$value.unknown == previous.contents.$value.unknown: publish(Contents(local.value, keeping: incoming))
        case _ where local == previous.contents: editContents(with: incoming)
        default:
            switch options.conflict {
            case .keepLocal: publish(local)
            case .keepExternal: editContents(with: incoming)
            case .merge(let combine):
                let merged = try combine(previous.contents.value, local.value, incoming.value)
                editContents(with: Contents(merged, keeping: incoming))
            case .report:
                conflict = (local.value, incoming.value)
                editContents(with: incoming)
                let item = url.map { DocumentFile<Value>(url: presenter?.presentedItemURL ?? $0, options: options, presenter: presenter) }
                saved.versions = try await item?.addVersion(of: local) ?? saved.versions
                throw try location.conflictError
            }
        }
    }

    // --- [DOCUMENTS]

    private func remember(_ url: URL, replacing previous: URL? = nil) { documents = Array(([DocumentReference(url)] + documents.filter { $0.url != previous }).uniqued()) }

    public func forget(_ document: DocumentReference) { documents.removeAll { $0 == document } }

    public func open(_ location: URL, creating: URL.Replacement? = nil) async throws(FileError) {
        let target = DocumentFile<Value>(url: location.standardizedFileURL, options: options)
        try await withFileAccess { () async throws(FileError) in
            switch (url, creating) {
            case (target.url?, nil):
                try await reconcile()
                try await commit()
            case (target.url?, let condition?): try await commit(.create(condition))
            default:
                try await savePendingEdits()
                let opened =
                    switch creating {
                    case let condition?: try await target.write(Contents(initial), replacing: condition)
                    case nil: try await target.load()
                    }
                try await savePendingEdits()
                undoManager.removeAllActions()
                presenter = nil
                (self.location, edit, saved, failure, conflict) = (.file(target.url), nil, opened, opened.warning, nil)
                publish(opened.contents)
            }
            remember(target.url)
        }
    }

    public func contents(of source: URL) async throws(FileError) -> Value { try await DocumentFile<Value>(url: source, options: options).load().contents.value }

    public func restore(from source: URL? = nil) async throws(FileError) {
        try await withFileAccess { () async throws(FileError) in
            let document = source.map { DocumentFile<Value>(url: $0, options: options) }
            let incoming = try await document?.load().contents ?? Contents(initial, keeping: contents)
            try await commit(.replace(incoming))
        }
    }
}
