internal import AppKit
internal import Caching
public import Foundation
internal import SwiftUI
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

    package func icon(for contentType: UTType, folderState: FolderState? = nil, filename: String? = nil) -> SymbolSource? {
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

package enum FileIconRequest: Hashable, Sendable {
    case contentType(UTType)
    case file(URL, contentType: UTType)
}

// --- [SERVICES] ------------------------------------------------------------------------

package actor FileIconCache {
    // --- [IDENTITY]

    private struct FileRevision: Hashable, Sendable {
        let inode: UInt64
        let volume: String?
        let created: Date?
        let contentChanged: Date?
        let attributesChanged: Date
    }

    private struct CacheKey: Hashable, Sendable {
        let request: FileIconRequest
        let revision: FileRevision?
    }

    // --- [STATE]

    static let shared = FileIconCache()

    private var entries: BoundedCache<CacheKey, SymbolSource>
    private var pending: [CacheKey: Task<SymbolSource, Never>] = [:]
    private let nativeResolver: @Sendable (FileIconRequest) -> SymbolSource

    package init(capacity: Int = 256, nativeResolver: @escaping @Sendable (FileIconRequest) -> SymbolSource = FileIconCache.defaultNativeResolver) {
        entries = BoundedCache(capacity: capacity)
        self.nativeResolver = nativeResolver
    }

    package nonisolated static func defaultNativeResolver(_ request: FileIconRequest) -> SymbolSource {
        let image: NSImage =
            switch request {
            case .contentType(let type): NSWorkspace.shared.icon(for: type)
            case .file(let url, _): NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
            }
        return .image(Image(nsImage: image))
    }

    // --- [LOOKUP]

    package var capacity: Int { entries.capacity }

    package var count: Int { entries.count }

    package func clear() {
        entries.removeAll()
        pending.removeAll()
    }

    package func cachedIcon(for contentType: UTType) -> SymbolSource? { entries.touch(CacheKey(request: .contentType(contentType), revision: nil)) }

    package func icon(for contentType: UTType, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) async -> SymbolSource {
        let type = folderState != nil && !contentType.conforms(to: .directory) ? .folder : contentType
        return switch rules.icon(for: type, folderState: folderState) {
        case let override?: override
        case nil: await resolve(.contentType(type))
        }
    }

    package func icon(for url: URL, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) async -> SymbolSource {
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

    private func resolve(_ request: FileIconRequest, revision: FileRevision? = nil) async -> SymbolSource {
        let key = CacheKey(request: request, revision: revision)
        switch (entries.touch(key), pending[key]) {
        case (let icon?, _): return icon
        case (nil, let load?): return await load.value
        case (nil, nil):
            let load = Task.detached { [nativeResolver] in nativeResolver(request) }
            pending[key] = load
            let icon = await load.value
            switch pending[key] {
            case .some(let current) where current == load:
                pending[key] = nil
                switch request {
                case .file where revision == nil: break
                case .file, .contentType: entries[key] = icon
                }
            default: break
            }
            return icon
        }
    }

    // --- [METADATA]

    @concurrent private static func readMetadata(for url: URL) async -> (type: UTType?, isDirectory: Bool?, isPackage: Bool?, revision: FileRevision?)? {
        switch url {
        case var file where file.isFileURL:
            file.removeAllCachedResourceValues()
            let keys: Set<URLResourceKey> = [
                .contentTypeKey, .isDirectoryKey, .isPackageKey, .fileIdentifierKey, .volumeUUIDStringKey, .creationDateKey, .contentModificationDateKey, .attributeModificationDateKey
            ]
            return switch Result(catching: { try file.resourceValues(forKeys: keys) }) {
            case .success(let values):
                {
                    let type = values.contentType ?? (values.isDirectory == true ? .folder : nil)
                    let revision: FileRevision? =
                        switch (values.fileIdentifier, values.attributeModificationDate) {
                        case (let inode?, let modified?):
                            FileRevision(inode: inode, volume: values.volumeUUIDString, created: values.creationDate, contentChanged: values.contentModificationDate, attributesChanged: modified)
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
