internal import AppKit
internal import Containers
public import Foundation
public import SwiftUI
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public struct FileIconRules: Hashable, Sendable {
    // --- [FOLDERS]

    public enum FolderState: Hashable, Sendable {
        case collapsed
        case expanded
    }

    public struct FolderIcons: Equatable, Sendable {
        public let collapsed: SymbolSource
        public let expanded: SymbolSource

        public init(collapsed: SymbolSource, expanded: SymbolSource) {
            self.collapsed = collapsed
            self.expanded = expanded
        }

        fileprivate func icon(for state: FolderState) -> SymbolSource {
            switch state {
            case .collapsed: collapsed
            case .expanded: expanded
            }
        }
    }

    // --- [OVERRIDES]

    private let types: [UTType: SymbolSource]
    private let filenames: [String: SymbolSource]
    private let folders: [String: FolderIcons]
    private let defaultFolder: FolderIcons?
    private let digest: Int

    public init(types: [UTType: SymbolSource] = [:], filenames: [String: SymbolSource] = [:], folders: [String: FolderIcons] = [:], defaultFolder: FolderIcons? = nil) {
        self.types = types
        self.filenames = filenames
        self.folders = folders
        self.defaultFolder = defaultFolder
        var hasher = Hasher()
        hasher.combine(types.keys.map(\.identifier).sorted())
        hasher.combine(filenames.keys.sorted())
        hasher.combine(folders.keys.sorted())
        hasher.combine(defaultFolder != nil)
        self.digest = hasher.finalize()
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.digest == rhs.digest && lhs.types == rhs.types && lhs.filenames == rhs.filenames && lhs.folders == rhs.folders && lhs.defaultFolder == rhs.defaultFolder
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(digest) }

    // --- [RESOLUTION]

    func icon(for contentType: UTType, folderState: FolderState? = nil, filename: String? = nil) -> SymbolSource? {
        let named = filename.flatMap { name in folderState.flatMap { folders[name]?.icon(for: $0) } ?? filenames[name] }
        let exact = named ?? types[contentType]
        return exact ?? bestSupertypeMatch(for: contentType) ?? folderState.flatMap { defaultFolder?.icon(for: $0) }
    }

    private func bestSupertypeMatch(for contentType: UTType) -> SymbolSource? {
        let matching = types.keys.filter { candidate in contentType.conforms(to: candidate) }
        let mostSpecific = matching.filter { candidate in !matching.contains { other in other != candidate && other.conforms(to: candidate) } }
        return mostSpecific.min { lhs, rhs in lhs.identifier < rhs.identifier }.flatMap { winner in types[winner] }
    }
}

enum FileIconRequest: Hashable, Sendable {
    case contentType(UTType)
    case file(URL, contentType: UTType)
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor FileIconCache {
    // --- [IDENTITY]

    private struct FileRevision: Hashable, Sendable {
        let inode: UInt64
        let volume: String?
        let generation: Data?
        let created: Date?
        let contentChanged: Date?
        let attributesChanged: Date
    }

    private struct CacheKey: Hashable, Sendable {
        let request: FileIconRequest
        let revision: FileRevision?
    }

    private struct CachedIcon: Sendable {
        let source: SymbolSource
        let cost: Int
    }

    private enum Resolver: Sendable {
        case native
        case custom(@Sendable (FileIconRequest) -> SymbolSource)
    }

    // --- [STATE]

    public static let shared = FileIconCache()
    public static let defaultCostLimit = 32 * 1024 * 1024

    private static let maximumResolutionDepth = 8

    private var entries: BoundedCache<CacheKey, CachedIcon>
    private var pending: [CacheKey: Task<CachedIcon, Never>] = [:]
    private let resolver: Resolver

    public init(capacity: Int = 256, costLimit: Int = FileIconCache.defaultCostLimit) {
        entries = BoundedCache(capacity: capacity, costLimit: costLimit) { _, entry in (cost: entry.cost, pinned: false) }
        resolver = .native
    }

    init(capacity: Int = 256, costLimit: Int = FileIconCache.defaultCostLimit, nativeResolver: @escaping @Sendable (FileIconRequest) -> SymbolSource) {
        entries = BoundedCache(capacity: capacity, costLimit: costLimit) { _, entry in (cost: entry.cost, pinned: false) }
        resolver = .custom(nativeResolver)
    }

    @MainActor private static func resolveNativeIcon(_ request: FileIconRequest) -> CachedIcon {
        let image: NSImage =
            switch request {
            case .contentType(let type): NSWorkspace.shared.icon(for: type)
            case .file(let url, _): NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
            }
        return CachedIcon(source: .image(Image(nsImage: image)), cost: Self.estimatedByteCost(of: image))
    }

    @MainActor private static func estimatedByteCost(of image: NSImage) -> Int {
        let represented = image.representations.reduce(0) { total, rep in
            let pixels = max(0, rep.pixelsWide) * max(0, rep.pixelsHigh)
            return total + pixels * 4
        }
        let fallback = image.size.width.isFinite && image.size.height.isFinite ? Int(max(1, image.size.width * image.size.height * 16)) : 4096
        return max(1, represented > 0 ? represented : fallback)
    }

    private static func cachedIcon(of source: SymbolSource) -> CachedIcon {
        let cost =
            switch source {
            case .drawing(let drawing): max(1, drawing.layers.count * 256)
            case .image: 4096
            case .system, .resource, .file, .contentType: 64
            }
        return CachedIcon(source: source, cost: cost)
    }

    // --- [LOOKUP]

    public func clear() {
        entries.removeAll()
        pending.values.forEach { task in task.cancel() }
        pending.removeAll()
    }

    public func resolveSymbol(_ source: SymbolSource) async -> SymbolSource { await resolveSymbol(source, visited: [], depth: 0) }

    public func icon(for contentType: UTType, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) async -> SymbolSource {
        let type = folderState != nil && !contentType.conforms(to: .directory) ? .folder : contentType
        return switch rules.icon(for: type, folderState: folderState) {
        case let override?: override
        case nil: await resolve(.contentType(type))
        }
    }

    public func icon(for url: URL, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) async -> SymbolSource {
        let metadata = await Self.readMetadata(for: url)
        let type = metadata?.type ?? (url.hasDirectoryPath ? .folder : UTType(filenameExtension: url.pathExtension) ?? .item)
        let isDirectory = metadata?.isDirectory ?? type.conforms(to: .directory)
        let isPackage = metadata?.isPackage ?? type.conforms(to: .package)
        let state = folderState ?? (isDirectory && !isPackage ? .collapsed : nil)
        return switch (rules.icon(for: type, folderState: state, filename: url.lastPathComponent), metadata) {
        case (let override?, _): override
        case (nil, let metadata?): await resolve(.file(url, contentType: type), revision: metadata.revision)
        case (nil, nil): await resolve(.contentType(type))
        }
    }

    private func resolveSymbol(_ source: SymbolSource, visited: [SymbolSource], depth: Int) async -> SymbolSource {
        switch source {
        case .system, .resource, .image, .drawing: return source
        case .file(let url, let rules, let state):
            switch depth >= Self.maximumResolutionDepth || visited.contains(source) ? nil as URL? : url {
            case nil: return Self.fallbackSymbol(for: state)
            case let target?:
                let candidate = await icon(for: target, folderState: state, rules: rules)
                return await continueResolution(candidate, state: state, visited: visited + [source], depth: depth + 1)
            }
        case .contentType(let type, let rules, let state):
            switch depth >= Self.maximumResolutionDepth || visited.contains(source) ? nil as UTType? : type {
            case nil: return Self.fallbackSymbol(for: state)
            case let target?:
                let candidate = await icon(for: target, folderState: state, rules: rules)
                return await continueResolution(candidate, state: state, visited: visited + [source], depth: depth + 1)
            }
        }
    }

    private func continueResolution(_ candidate: SymbolSource, state: FileIconRules.FolderState?, visited: [SymbolSource], depth: Int) async -> SymbolSource {
        switch Task.isCancelled ? nil as SymbolSource? : candidate {
        case nil: return Self.fallbackSymbol(for: state)
        case let resolved?: return await resolveSymbol(resolved, visited: visited, depth: depth)
        }
    }

    private static func fallbackSymbol(for folderState: FileIconRules.FolderState?) -> SymbolSource {
        let name =
            switch folderState {
            case .collapsed: "folder"
            case .expanded: "folder.fill"
            case nil: "doc"
            }
        return .system(SystemSymbol(name))
    }

    private func resolve(_ request: FileIconRequest, revision: FileRevision? = nil) async -> SymbolSource {
        let key = CacheKey(request: request, revision: revision)
        switch (entries.touch(key), pending[key]) {
        case (let cached?, _): return cached.source
        case (nil, let load?): return await load.value.source
        case (nil, nil):
            let resolver = self.resolver
            let load = Task<CachedIcon, Never> {
                switch resolver {
                case .native: return await Self.resolveNativeIcon(request)
                case .custom(let resolveCustom):
                    let source = resolveCustom(request)
                    return CachedIcon(source: source, cost: Self.estimatedCost(of: source))
                }
            }
            pending[key] = load
            let cached = await load.value
            switch pending[key] {
            case .some(let current) where current == load:
                pending[key] = nil
                let cacheableRequest = load.isCancelled ? nil : request
                switch cacheableRequest {
                case .file? where revision == nil, nil: break
                case .file?, .contentType?: entries[key] = cached
                }
            default: break
            }
            return cached.source
        }
    }

    // --- [METADATA]

    @concurrent private static func readMetadata(for url: URL) async -> (type: UTType?, isDirectory: Bool?, isPackage: Bool?, revision: FileRevision?)? {
        switch url {
        case var file where file.isFileURL:
            file.removeAllCachedResourceValues()
            let keys: Set<URLResourceKey> = [
                .contentTypeKey, .isDirectoryKey, .isPackageKey, .fileIdentifierKey, .volumeUUIDStringKey, .generationIdentifierKey, .creationDateKey, .contentModificationDateKey,
                .attributeModificationDateKey
            ]
            return switch Result(catching: { try file.resourceValues(forKeys: keys) }) {
            case .success(let values):
                {
                    let type = values.contentType ?? (values.isDirectory == true ? .folder : nil)
                    let generation: Data? = values.generationIdentifier.flatMap { identifier in
                        switch Result(catching: { try NSKeyedArchiver.archivedData(withRootObject: identifier, requiringSecureCoding: true) }) {
                        case .success(let data): data
                        case .failure: nil
                        }
                    }
                    let revision: FileRevision? =
                        switch (values.fileIdentifier, values.attributeModificationDate) {
                        case (let inode?, let modified?):
                            FileRevision(
                                inode: inode, volume: values.volumeUUIDString, generation: generation, created: values.creationDate, contentChanged: values.contentModificationDate,
                                attributesChanged: modified)
                        default: nil
                        }
                    return (type, values.isDirectory, values.isPackage, revision)
                }()
            case .failure: nil
            }
        default: return nil
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fileIconCache = FileIconCache.shared }

extension View { public func fileIconCache(_ cache: FileIconCache) -> some View { environment(\.fileIconCache, cache) } }
