public import CoreTransferable
import CryptoKit
import Darwin
import Dispatch
import Files
public import Foundation
public import SwiftUI
import Synchronization
import System
import UniformTypeIdentifiers
import os

// --- [MODELS] --------------------------------------------------------------------------

private struct ThemeField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { return nil }
}

public struct InterfaceThemeDocument: Codable, Equatable, Identifiable, Sendable {
    // --- [SCHEMA]

    public enum Appearance: String, Codable, CodingKeyRepresentable, Sendable {
        case all
        case light
        case dark
        case lightIncreasedContrast
        case darkIncreasedContrast

        fileprivate var layers: [Self] {
            switch self {
                case .all: [.all]
                case .light, .dark: [.all, self]
                case .lightIncreasedContrast: [.all, .light, self]
                case .darkIncreasedContrast: [.all, .dark, self]
            }
        }

        fileprivate init(_ environment: EnvironmentValues) {
            self =
                switch (environment.colorScheme, environment.colorSchemeContrast) {
                    case (.dark, .increased): .darkIncreasedContrast
                    case (.dark, _): .dark
                    case (_, .increased): .lightIncreasedContrast
                    case (_, _): .light
                }
        }
    }

    private typealias LinearColors = [Appearance: [InterfacePalette.Role: SIMD4<Float>]]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id
        case name
        case parent
        case colors
        case metrics
        case typography
    }

    private static let currentVersion = 1
    private static let resolvedAppearances: [Appearance] = [.light, .dark, .lightIncreasedContrast, .darkIncreasedContrast]

    public let id: UUID
    public var name: String
    public var parent: UUID?
    public var colors: [Appearance: [InterfacePalette.Role: Color.Resolved]]
    public var metrics: InterfaceMetrics?
    public var typography: InterfaceTypography?

    public init(
        name: String,
        id: UUID = UUID(),
        parent: UUID? = nil,
        colors: [Appearance: [InterfacePalette.Role: Color.Resolved]] = [:],
        metrics: InterfaceMetrics? = nil,
        typography: InterfaceTypography? = nil,
    ) {
        self.id = id
        self.name = name
        self.parent = parent
        self.colors = colors
        self.metrics = metrics
        self.typography = typography
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let version = try fields.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: fields.codingPath + [CodingKeys.schemaVersion],
                    debugDescription: "Unsupported theme schema version \(version)",
                    underlyingError: InterfaceThemeDocumentError.unsupportedVersion(version),
                )
            )
        }
        try validateThemeFields(CodingKeys.self, in: decoder)
        let id = try fields.decode(UUID.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        guard !name.allSatisfy(\.isWhitespace) else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: fields, debugDescription: "Empty theme name")
        }
        let linearColors = try fields.decodeIfPresent(LinearColors.self, forKey: .colors) ?? [:]
        guard linearColors.values.lazy.flatMap(\.values).allSatisfy(Self.validColor) else {
            throw DecodingError.dataCorruptedError(forKey: .colors, in: fields, debugDescription: "Invalid linear color components")
        }
        let colors = linearColors.mapValues { layer in
            layer.mapValues { channels in
                Color.Resolved(colorSpace: .sRGBLinear, red: channels.x, green: channels.y, blue: channels.z, opacity: channels.w)
            }
        }
        try self.init(
            name: name,
            id: id,
            parent: fields.decodeIfPresent(UUID.self, forKey: .parent),
            colors: colors,
            metrics: fields.decodeIfPresent(InterfaceMetrics.self, forKey: .metrics),
            typography: fields.decodeIfPresent(InterfaceTypography.self, forKey: .typography),
        )
    }

    public func encode(to encoder: any Encoder) throws {
        guard !name.allSatisfy(\.isWhitespace) else {
            throw EncodingError.invalidValue(
                name,
                .init(codingPath: encoder.codingPath + [CodingKeys.name], debugDescription: "Empty theme name"),
            )
        }
        let linearColors: LinearColors = colors.mapValues { layer in
            layer.mapValues(Self.channels)
        }
        guard linearColors.values.lazy.flatMap(\.values).allSatisfy(Self.validColor) else {
            throw EncodingError.invalidValue(
                linearColors,
                .init(codingPath: encoder.codingPath + [CodingKeys.colors], debugDescription: "Invalid linear color components"),
            )
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(Self.currentVersion, forKey: .schemaVersion)
        try fields.encode(id, forKey: .id)
        try fields.encode(name, forKey: .name)
        try fields.encodeIfPresent(parent, forKey: .parent)
        try fields.encode(linearColors, forKey: .colors)
        try fields.encodeIfPresent(metrics, forKey: .metrics)
        try fields.encodeIfPresent(typography, forKey: .typography)
    }

    // --- [RESOLUTION]

    public struct Resolved: Sendable {
        private struct AdaptiveColor: ShapeStyle, Hashable {
            let variants: [Appearance: Color.Resolved]
            let fallback: Color

            func resolve(in environment: EnvironmentValues) -> Color.Resolved {
                variants[Appearance(environment)] ?? fallback.resolve(in: environment)
            }
        }

        public let document: InterfaceThemeDocument

        fileprivate init(document: InterfaceThemeDocument) {
            self.document = document
        }

        public func theme(in environment: EnvironmentValues) -> InterfaceTheme {
            applying(to: environment.interfaceTheme)
        }

        public func accent(in environment: EnvironmentValues) -> Color? {
            document.colors[Appearance(environment)]?[.accent].map { Color($0) }
        }

        fileprivate func applying(to inherited: InterfaceTheme) -> InterfaceTheme {
            var theme = inherited
            for role in InterfacePalette.Role.allCases {
                let variants = Dictionary(
                    uniqueKeysWithValues: document.colors.compactMap { appearance, colors in
                        colors[role].map { (appearance, $0) }
                    }
                )
                if !variants.isEmpty {
                    theme.colors[role] = Color(AdaptiveColor(variants: variants, fallback: inherited.colors[role]))
                }
            }
            theme.metrics = document.metrics?.merging(over: inherited.metrics) ?? inherited.metrics
            theme.typography = document.typography?.merging(over: inherited.typography) ?? inherited.typography
            return theme
        }
    }

    public func resolve(lookingUp lookup: (UUID) -> Self?) throws(InterfaceThemeDocumentError) -> Resolved {
        var memo: [UUID: Result<Resolved, InterfaceThemeDocumentError>] = [:]
        return try resolve(lookingUp: lookup, memo: &memo).get()
    }

    fileprivate func resolve(
        lookingUp lookup: (UUID) -> Self?,
        memo: inout [UUID: Result<Resolved, InterfaceThemeDocumentError>],
    ) -> Result<Resolved, InterfaceThemeDocumentError> {
        if let result = memo[id] { return result }
        var chain = [self]
        var visited: Set<UUID> = [id]
        var inherited: Result<Resolved?, InterfaceThemeDocumentError> = .success(nil)
        while let child = chain.last, let id = child.parent {
            if let cached = memo[id] {
                inherited = cached.map(Optional.some)
                break
            }
            guard visited.insert(id).inserted else {
                inherited = .failure(.inheritanceCycle(document: child.id, ancestor: id))
                break
            }
            guard let ancestor = lookup(id), ancestor.id == id else {
                inherited = .failure(.missingParent(document: child.id, parent: id))
                break
            }
            chain.append(ancestor)
        }

        for ancestor in chain.dropFirst().reversed() {
            let result = inherited.flatMap { ancestor.resolving(over: $0) }
            memo[ancestor.id] = result
            inherited = result.map(Optional.some)
        }
        let result = inherited.flatMap { resolving(over: $0) }
        memo[id] = result
        return result
    }

    private func resolving(over inherited: Resolved?) -> Result<Resolved, InterfaceThemeDocumentError> {
        guard !name.allSatisfy(\.isWhitespace) else { return .failure(.invalidName(id)) }
        guard colors.values.lazy.flatMap(\.values).allSatisfy({ Self.validColor(Self.channels($0)) }) else {
            return .failure(.invalidColor(id))
        }
        let flattened = Dictionary(
            uniqueKeysWithValues: Self.resolvedAppearances.map { appearance in
                let layers = appearance.layers
                let roleColors = layers.reduce(into: inherited?.document.colors[appearance] ?? [:]) { result, layer in
                    if let overrides = colors[layer] {
                        result.merge(overrides, uniquingKeysWith: { _, child in child })
                    }
                }
                return (appearance, roleColors)
            }
        )
        let metrics = metrics?.merging(over: inherited?.document.metrics) ?? inherited?.document.metrics
        let typography = typography?.merging(over: inherited?.document.typography) ?? inherited?.document.typography
        return .success(Resolved(document: Self(name: name, id: id, colors: flattened, metrics: metrics, typography: typography)))
    }

    // --- [TRANSFER]

    public func encoded() throws(InterfaceThemeDocumentError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do { data = try encoder.encode(self) } catch { throw .encoding(document: id, cause: error) }
        guard data.count <= Self.maximumDocumentBytes else { throw .oversizedDocument(id, bytes: data.count) }
        return data
    }

    public func duplicate(name: String) -> Self {
        Self(name: name, parent: parent, colors: colors, metrics: metrics, typography: typography)
    }

    private static func channels(_ color: Color.Resolved) -> SIMD4<Float> {
        SIMD4(color.linearRed, color.linearGreen, color.linearBlue, color.opacity)
    }

    private static func validColor(_ channels: SIMD4<Float>) -> Bool {
        channels.x.isFinite && channels.y.isFinite && channels.z.isFinite && (0...1).contains(channels.w)
    }

    fileprivate static let maximumDocumentBytes = 1 << 20
}

extension InterfaceThemeDocument.Resolved: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { resolved in
            try resolved.document.encoded()
        }
        .suggestedFileName { resolved in resolved.document.name }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

public enum InterfaceThemeDocumentError: Error {
    case unsupportedVersion(Int)
    case invalidName(UUID)
    case invalidColor(UUID)
    case missingParent(document: UUID, parent: UUID)
    case inheritanceCycle(document: UUID, ancestor: UUID)
    case duplicateDocument(UUID)
    case mismatchedReplacement(original: UUID, replacement: UUID)
    case staleDocument(UUID)
    case staleFile(URL)
    case oversizedDocument(UUID, bytes: Int)
    case oversizedFile(URL, atLeastBytes: Int64)
    case invalidFileURL(URL)
    case invalidDirectory(URL)
    case notRegularFile(URL)
    case decoding(file: URL, cause: DecodingError)
    case encoding(document: UUID, cause: any Error)
    case filesystem(URL, cause: NSError)
    case coordination(directory: URL, file: URL?, cause: NSError?)
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor InterfaceThemeLibrary {
    // --- [CATALOG]

    fileprivate struct Revision: Equatable, Sendable {
        let metadata: Stat
        let digest: SHA256.Digest?
    }

    public struct SavedDocument: Sendable {
        public let document: InterfaceThemeDocument
        public let file: URL
        fileprivate let library: UUID
        fileprivate let revision: Revision

        fileprivate func issue(_ error: InterfaceThemeDocumentError) -> Catalog.Issue {
            Catalog.Issue(file: file, error: error, library: library, revision: revision)
        }
    }

    public struct Catalog: Sendable {
        public struct Issue: Sendable {
            public let file: URL
            public let error: InterfaceThemeDocumentError
            fileprivate let library: UUID
            fileprivate let revision: Revision?
        }

        public let themes: [UUID: InterfaceThemeDocument.Resolved]
        public let issues: [Issue]
        public let entries: [UUID: SavedDocument]
        fileprivate let reserved: Set<UUID>
    }

    private enum IndexedFile {
        case saved(SavedDocument)
        case issue(Catalog.Issue, status: Result<Stat, Errno>)

        var revision: Revision? {
            switch self {
                case .saved(let entry): entry.revision
                case .issue(let issue, _): issue.revision
            }
        }

        func document() throws(InterfaceThemeDocumentError) -> InterfaceThemeDocument {
            switch self {
                case .saved(let entry): return entry.document
                case .issue(let issue, _): throw issue.error
            }
        }

        func matches(_ previous: Self?) -> Bool {
            guard let previous else { return false }
            switch (self, previous) {
                case (.saved(let entry), .saved(let old)):
                    return entry.revision == old.revision
                case (.issue(let issue, let status), .issue(let old, let oldStatus)):
                    guard status == oldStatus, issue.revision == old.revision else { return false }
                    return switch (issue.error, old.error) {
                        case (.filesystem(_, let cause), .filesystem(_, let previous)): cause == previous
                        case (.oversizedFile(_, let size), .oversizedFile(_, let previous)): size == previous
                        case (.decoding, .decoding), (.notRegularFile, .notRegularFile), (.staleFile, .staleFile): true
                        default: false
                    }
                default:
                    return false
            }
        }
    }

    // --- [DIRECTORY]

    private enum Scan {
        case directory(reloadBytes: Bool)
        case files(Set<URL>)
    }

    private static let logger = Logger()

    public let directory: URL
    private let identity = UUID()
    private let fileExecutor = DispatchSerialQueue(label: String(reflecting: InterfaceThemeLibrary.self))
    private var indexedFiles: [URL: IndexedFile] = [:]
    private var catalog = Catalog(themes: [:], issues: [], entries: [:], reserved: [])

    public init(directory: URL) {
        self.directory = directory.resolvingSymlinksInPath()
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe fileExecutor.asUnownedSerialExecutor() }

    public func read() throws(InterfaceThemeDocumentError) -> Catalog {
        try reconcile(in: directory)
    }

    private func reconcile(in directory: URL, _ scan: Scan = .directory(reloadBytes: false)) throws(InterfaceThemeDocumentError) -> Catalog {
        try validateDirectory(directory)
        let (files, incremental, reloadBytes) =
            switch scan {
                case .directory(let reloadBytes): (try Self.themeFiles(in: directory), false, reloadBytes)
                case .files(let files): (Array(files), true, true)
            }
        var next: [URL: IndexedFile] = incremental ? indexedFiles : [:]
        var changed = !incremental && files.count != indexedFiles.count
        for file in files {
            let status = Self.revision(of: file)
            if incremental, case .failure(let error) = status {
                guard error == .noSuchFileOrDirectory else { return try reconcile(in: directory, .directory(reloadBytes: true)) }
                if next.removeValue(forKey: file) != nil { changed = true }
                continue
            }
            let previous = indexedFiles[file]
            let updated = index(file, at: status, previous: previous, reloadBytes: reloadBytes)
            next[file] = updated
            changed = changed || !updated.matches(previous)
        }
        if changed { install(next) }
        return catalog
    }

    private func install(_ files: [URL: IndexedFile]) {
        indexedFiles = files
        var candidates: [UUID: [SavedDocument]] = [:]
        var issues: [Catalog.Issue] = []
        for entry in files.values {
            switch entry {
                case .saved(let saved):
                    candidates[saved.document.id, default: []].append(saved)
                case .issue(let issue, _):
                    issues.append(issue)
            }
        }

        let unique = candidates.compactMapValues { matches in matches.count == 1 ? matches.first : nil }
        var themes: [UUID: InterfaceThemeDocument.Resolved] = [:]
        var memo: [UUID: Result<InterfaceThemeDocument.Resolved, InterfaceThemeDocumentError>] = [:]
        for (id, matches) in candidates where matches.count > 1 {
            issues += matches.map { match in match.issue(.duplicateDocument(id)) }
        }
        for source in unique.values.sorted(using: KeyPathComparator(\.file.lastPathComponent)) {
            switch source.document.resolve(lookingUp: { unique[$0]?.document }, memo: &memo) {
                case .success(let theme): themes[source.document.id] = theme
                case .failure(let error):
                    issues.append(source.issue(error))
            }
        }

        catalog = Catalog(
            themes: themes,
            issues: issues.sorted(using: KeyPathComparator(\.file.lastPathComponent)),
            entries: unique,
            reserved: Set(candidates.keys),
        )
        let subscribers = observation.withLock { state in Array(state.subscribers.values) }
        for continuation in subscribers { continuation.yield(catalog) }
    }

    private func index(_ file: URL, at status: Result<Stat, Errno>, previous: IndexedFile?, reloadBytes: Bool) -> IndexedFile {
        do throws(InterfaceThemeDocumentError) {
            let metadata = try Self.withFile(file) { try status.get() }
            return try Self.withReader(file) { descriptor, opened in
                guard opened == metadata else { throw InterfaceThemeDocumentError.staleFile(file) }
                if !reloadBytes, let previous, previous.revision?.metadata == opened { return previous }
                let data = try Self.readBytes(file, from: descriptor, at: opened)
                let digest = SHA256.hash(data: data)
                let revision = Revision(metadata: opened, digest: digest)
                if let previous, previous.revision == revision { return previous }
                do throws(InterfaceThemeDocumentError) {
                    let document =
                        if let previous, previous.revision?.digest == digest {
                            try previous.document()
                        } else {
                            try Self.decode(data, from: file)
                        }
                    return .saved(SavedDocument(document: document, file: file, library: identity, revision: revision))
                } catch {
                    return .issue(Catalog.Issue(file: file, error: error, library: identity, revision: revision), status: status)
                }
            }
        } catch {
            let revision: Revision? =
                switch (error, status) {
                    case (.oversizedFile, .success(let metadata)) where metadata.size > InterfaceThemeDocument.maximumDocumentBytes:
                        Revision(metadata: metadata, digest: nil)
                    default: nil
                }
            return .issue(Catalog.Issue(file: file, error: error, library: identity, revision: revision), status: status)
        }
    }

    @discardableResult
    public func create(_ document: InterfaceThemeDocument) throws(InterfaceThemeDocumentError) -> URL {
        try coordinateWrite { directory, _ throws(InterfaceThemeDocumentError) -> URL in
            let catalog = try reconcile(in: directory)
            guard !catalog.reserved.contains(document.id) else { throw InterfaceThemeDocumentError.duplicateDocument(document.id) }
            _ = try document.resolve { catalog.entries[$0]?.document }
            return try publish(id: document.id, data: document.encoded(), in: directory)
        }
    }

    public func update(_ document: InterfaceThemeDocument, replacing original: SavedDocument) throws(InterfaceThemeDocumentError) {
        let id = document.id
        guard id == original.document.id else { throw .mismatchedReplacement(original: original.document.id, replacement: id) }
        guard identity == original.library else { throw .staleDocument(id) }
        try coordinateChange(to: original.file) { directory, file throws(InterfaceThemeDocumentError) in
            guard Self.revision(of: file) == .success(original.revision.metadata) else { throw .staleDocument(id) }
            let catalog = try reconcile(in: directory)
            guard catalog.entries[id]?.file.filePath == file.filePath else { throw .staleDocument(id) }
            guard document != original.document else {
                try Self.validate(original, at: file)
                return
            }
            _ = try document.resolve { catalog.entries[$0]?.document }
            let staged = try Self.stage(document.encoded(), near: file, named: file.lastPathComponent)
            var replacing = false
            defer { Self.discardStaging(staged.directory, onlyIfEmpty: replacing) }
            try Self.validate(original, at: file)
            replacing = true
            try Self.withFile(file) {
                _ = try FileManager.default.replaceItemAt(file, withItemAt: staged.file)
            }
        }
    }

    public func trash(_ entry: SavedDocument) throws(InterfaceThemeDocumentError) {
        let id = entry.document.id
        guard identity == entry.library else { throw .staleDocument(id) }
        try coordinateChange(to: entry.file, options: .forDeleting) { directory, file throws(InterfaceThemeDocumentError) in
            let catalog = try reconcile(in: directory)
            guard catalog.entries[id]?.file.filePath == file.filePath else { throw .staleDocument(id) }
            try Self.validate(entry, at: file)
            try Self.withFile(file) { try file.trash() }
        }
    }

    public func trash(_ issue: Catalog.Issue) throws(InterfaceThemeDocumentError) {
        guard identity == issue.library, let revision = issue.revision, revision.metadata.type == .regular else { throw .staleFile(issue.file) }
        try coordinateChange(to: issue.file, options: .forDeleting) { directory, file throws(InterfaceThemeDocumentError) in
            let catalog = try reconcile(in: directory, .directory(reloadBytes: true))
            let matches = catalog.issues.contains { current in
                current.file.filePath == file.filePath && current.revision == revision
            }
            guard matches, Self.revision(of: file) == .success(revision.metadata) else { throw .staleFile(file) }
            try Self.withFile(file) { try file.trash() }
        }
    }

    @discardableResult
    public func importDocument(from file: URL) throws(InterfaceThemeDocumentError) -> URL {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let original = try Self.readBytes(file).data
        let document = try Self.decode(original, from: file)
        return try coordinateWrite { directory, _ throws(InterfaceThemeDocumentError) -> URL in
            var catalog = try reconcile(in: directory)
            _ = try document.resolve { catalog.entries[$0]?.document }
            if !catalog.reserved.contains(document.id) {
                do throws(InterfaceThemeDocumentError) {
                    return try publish(id: document.id, data: original, in: directory)
                } catch .duplicateDocument {
                    catalog = try reconcile(in: directory)
                }
            }

            let names = Set(catalog.entries.values.lazy.map(\.document.name))
            var suffix = 2
            while names.contains("\(document.name) \(suffix)") { suffix += 1 }
            let copy = document.duplicate(name: "\(document.name) \(suffix)")
            _ = try copy.resolve { catalog.entries[$0]?.document }
            return try publish(id: copy.id, data: copy.encoded(), in: directory)
        }
    }

    // --- [OBSERVATION]

    private struct Observation {
        var subscribers: [UUID: AsyncThrowingStream<Catalog, any Error>.Continuation] = [:]
        var watcher: (id: UUID, task: Task<Void, Never>)?
    }

    private let observation = Mutex(Observation())

    deinit { finishUpdates() }

    public func updates() throws(InterfaceThemeDocumentError) -> AsyncThrowingStream<Catalog, any Error> {
        let current = try read()
        let id = UUID()
        let (updates, continuation) = AsyncThrowingStream<Catalog, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let needsWatcher = observation.withLock { state in
            state.subscribers[id] = continuation
            return state.watcher == nil
        }
        if needsWatcher {
            let parent = directory.deletingLastPathComponent()
            do throws(InterfaceThemeDocumentError) {
                try Self.withFile(parent) { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
            } catch {
                removeSubscriber(id)
                throw error
            }
            observation.withLock { state in
                let task = Task { [weak library = self] in
                    for await delivery in FileEvent.events(of: [parent], latency: .milliseconds(150)) {
                        guard !Task.isCancelled, let library else { return }
                        do throws(InterfaceThemeDocumentError) {
                            let event = try Self.withFile(parent) { try delivery.get() }
                            try await library.receive(event, from: id)
                        } catch {
                            library.finishUpdates(id, throwing: error)
                            return
                        }
                    }
                    library?.finishUpdates(id)
                }
                state.watcher = (id, task)
            }
        }
        continuation.onTermination = { [weak self] _ in
            self?.removeSubscriber(id)
        }
        continuation.yield(current)
        return updates
    }

    private func receive(_ delivery: FileEvent.Delivery, from watcher: UUID) throws(InterfaceThemeDocumentError) {
        guard observation.withLock({ state in state.watcher?.id == watcher }) else { return }
        switch delivery {
            case .fresh, .resumed:
                _ = try reconcile(in: directory, .directory(reloadBytes: true))
            case .events(let events, _):
                let lostHistory: FileEvent.Flags = [.userDropped, .kernelDropped, .eventIdsWrapped, .mount, .unmount]
                let rootChanges: FileEvent.Flags = [.itemCreated, .itemRemoved, .itemRenamed]
                let rootEvents = events.filter { event in event.url.filePath == directory.filePath }
                let reload =
                    events.contains { event in event.mustScanSubDirs || !event.flags.isDisjoint(with: lostHistory) }
                    || rootEvents.contains { event in !event.flags.isDisjoint(with: rootChanges) }
                if reload {
                    _ = try reconcile(in: directory, .directory(reloadBytes: true))
                    return
                }
                let files = Set(events.lazy.map(\.url.standardizedFileURL).filter { Self.contains($0, in: self.directory) })
                guard !files.isEmpty || !rootEvents.isEmpty else { return }
                _ = try reconcile(in: directory, files.isEmpty ? .directory(reloadBytes: false) : .files(files))
        }
    }

    private nonisolated func removeSubscriber(_ id: UUID) {
        let task = observation.withLock { state -> Task<Void, Never>? in
            guard state.subscribers.removeValue(forKey: id) != nil, state.subscribers.isEmpty else { return nil }
            let task = state.watcher?.task
            state.watcher = nil
            return task
        }
        task?.cancel()
    }

    private nonisolated func finishUpdates(_ id: UUID? = nil, throwing error: InterfaceThemeDocumentError? = nil) {
        let active = observation.withLock { state -> Observation in
            guard id == nil || state.watcher?.id == id else { return Observation() }
            let active = state
            state = Observation()
            return active
        }
        active.watcher?.task.cancel()
        for continuation in active.subscribers.values { continuation.finish(throwing: error) }
    }

    // --- [FILES]

    private func coordinateChange(
        to candidate: URL,
        options: NSFileCoordinator.WritingOptions = [],
        _ operation: (URL, URL) throws(InterfaceThemeDocumentError) -> Void,
    ) throws(InterfaceThemeDocumentError) {
        try coordinateWrite(file: candidate, options: options) { directory, file throws(InterfaceThemeDocumentError) in
            guard let file, file.filePath == candidate.filePath, Self.contains(file, in: directory) else {
                throw .staleFile(candidate)
            }
            try operation(directory, file)
        }
    }

    private func coordinateWrite<Value>(
        file: URL? = nil,
        options: NSFileCoordinator.WritingOptions = [],
        _ operation: (URL, URL?) throws(InterfaceThemeDocumentError) -> Value,
    ) throws(InterfaceThemeDocumentError) -> Value {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var outcome: Result<Value, InterfaceThemeDocumentError>?
        if let file {
            unsafe coordinator.coordinate(
                writingItemAt: directory,
                options: [],
                writingItemAt: file,
                options: options,
                error: &coordinationError,
            ) { directory, file in
                outcome = Result { () throws(InterfaceThemeDocumentError) in try operation(directory, file) }
            }
        } else {
            unsafe coordinator.coordinate(writingItemAt: directory, error: &coordinationError) { directory in
                outcome = Result { () throws(InterfaceThemeDocumentError) in try operation(directory, nil) }
            }
        }
        guard let outcome else {
            throw .coordination(directory: directory, file: file, cause: coordinationError)
        }
        return try outcome.get()
    }

    private func validateDirectory(_ directory: URL) throws(InterfaceThemeDocumentError) {
        guard directory.isFileURL, directory.resolvingSymlinksInPath().filePath == self.directory.filePath else {
            throw .invalidDirectory(directory)
        }
    }

    private static func themeFiles(in directory: URL) throws(InterfaceThemeDocumentError) -> [URL] {
        let entries = try withFile(directory) {
            try directory.ifPresent {
                try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            }
        }
        return Array((entries ?? []).lazy.filter(Self.isThemeFile).map(\.standardizedFileURL))
    }

    private static func revision(of file: URL) -> Result<Stat, Errno> {
        Result { () throws(Errno) -> Stat in
            normalized(try file.filePath.stat(followTargetSymlink: false))
        }
    }

    private static func normalized(_ metadata: Stat) -> Stat {
        var revision = metadata
        revision.st_atim = metadata.st_mtim
        return revision
    }

    private static func validate(_ entry: SavedDocument, at file: URL) throws(InterfaceThemeDocumentError) {
        let id = entry.document.id
        guard revision(of: file) == .success(entry.revision.metadata) else { throw .staleDocument(id) }
        let sample = try readBytes(file)
        guard sample.revision == entry.revision.metadata, SHA256.hash(data: sample.data) == entry.revision.digest,
            revision(of: file) == .success(sample.revision)
        else { throw .staleDocument(id) }
    }

    private func publish(id: UUID, data: Data, in directory: URL) throws(InterfaceThemeDocumentError) -> URL {
        try Self.withFile(directory) { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let stem = id.uuidString
        let staged = try Self.stage(data, near: directory, named: stem)
        defer { Self.discardStaging(staged.directory) }

        var attempt = 1
        while true {
            let name = attempt == 1 ? stem : "\(stem)-\(attempt)"
            let file = directory.appending(component: name).appendingPathExtension(for: .json)
            do {
                try staged.file.filePath.rename(to: file.filePath, options: .exclusive)
                return file
            } catch let error where error == .fileExists {
                if let sample = try? Self.readBytes(file), (try? Self.decode(sample.data, from: file))?.id == id {
                    throw .duplicateDocument(id)
                }
                attempt += 1
            } catch {
                throw .filesystem(file, cause: error as NSError)
            }
        }
    }

    private static func stage(_ data: Data, near destination: URL, named name: String) throws(InterfaceThemeDocumentError) -> (directory: URL, file: URL) {
        let directory = try withFile(destination) {
            try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        }
        let file = directory.appending(component: name)
        do {
            try data.write(to: file, options: .withoutOverwriting)
        } catch {
            discardStaging(directory)
            throw .filesystem(file, cause: error as NSError)
        }
        return (directory, file)
    }

    private static func discardStaging(_ directory: URL, onlyIfEmpty: Bool = false) {
        do {
            if onlyIfEmpty {
                let failure: Errno? = unsafe directory.filePath.withPlatformString { path in
                    unsafe rmdir(path) == 0 ? nil : Errno(rawValue: errno)
                }
                if let failure, failure != .noSuchFileOrDirectory { throw failure }
            } else {
                _ = try directory.ifPresent { try FileManager.default.removeItem(at: directory) }
            }
        } catch {
            logger.warning("Retained theme staging directory \(directory.path(), privacy: .private): \(error.localizedDescription, privacy: .private)")
        }
    }

    private static func isThemeFile(_ file: URL) -> Bool {
        !file.lastPathComponent.hasPrefix(".") && file.pathExtension.lowercased() == UTType.json.preferredFilenameExtension
    }

    private static func contains(_ file: URL, in directory: URL) -> Bool {
        file.isFileURL && file.deletingLastPathComponent().filePath == directory.filePath && isThemeFile(file)
    }

    private static func withReader<Value>(_ file: URL, _ read: (FileDescriptor, Stat) throws -> Value) throws(InterfaceThemeDocumentError) -> Value {
        guard file.isFileURL else { throw .invalidFileURL(file) }
        return try withFile(file) {
            let descriptor = try FileDescriptor.open(file.filePath, .readOnly, options: [.noFollow, .nonBlocking, .closeOnExec])
            return try descriptor.closing {
                let info = normalized(try descriptor.stat())
                guard info.type == .regular else { throw InterfaceThemeDocumentError.notRegularFile(file) }
                return try read(descriptor, info)
            }
        }
    }

    private static func readBytes(_ file: URL) throws(InterfaceThemeDocumentError) -> (data: Data, revision: Stat) {
        try withReader(file) { descriptor, info in (try readBytes(file, from: descriptor, at: info), info) }
    }

    private static func readBytes(_ file: URL, from descriptor: FileDescriptor, at info: Stat) throws -> Data {
        let limit = InterfaceThemeDocument.maximumDocumentBytes
        guard info.size <= limit else { throw InterfaceThemeDocumentError.oversizedFile(file, atLeastBytes: info.size) }
        let reader = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: false)
        let data = try reader.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw InterfaceThemeDocumentError.oversizedFile(file, atLeastBytes: Int64(data.count)) }
        guard Int64(data.count) == info.size, normalized(try descriptor.stat()) == info else {
            throw InterfaceThemeDocumentError.staleFile(file)
        }
        return data
    }

    private static func decode(_ data: Data, from file: URL) throws(InterfaceThemeDocumentError) -> InterfaceThemeDocument {
        try withFile(file) {
            do { return try JSONDecoder().decode(InterfaceThemeDocument.self, from: data) } catch let error as DecodingError {
                throw InterfaceThemeDocumentError.decoding(file: file, cause: error)
            }
        }
    }

    private static func withFile<Value>(_ file: URL, _ operation: () throws -> Value) throws(InterfaceThemeDocumentError) -> Value {
        do { return try operation() } catch let error as InterfaceThemeDocumentError { throw error } catch {
            throw .filesystem(file, cause: error as NSError)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func validateThemeFields<Key: CodingKey>(_ keys: Key.Type, in decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: ThemeField.self)
    if let unknown = fields.allKeys.first(where: { field in keys.init(stringValue: field.stringValue) == nil }) {
        throw DecodingError.dataCorruptedError(forKey: unknown, in: fields, debugDescription: "Unsupported theme field")
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct InterfaceThemeDocumentModifier: ViewModifier {
    @Environment(\.interfaceTheme) private var inherited

    let document: InterfaceThemeDocument.Resolved

    func body(content: Content) -> some View {
        content.interfaceTheme(document.applying(to: inherited))
    }
}

extension View {
    public func interfaceTheme(_ document: InterfaceThemeDocument.Resolved) -> some View {
        modifier(InterfaceThemeDocumentModifier(document: document))
    }
}
