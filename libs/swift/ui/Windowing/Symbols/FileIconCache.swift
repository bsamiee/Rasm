internal import AppKit
internal import Errors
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

    public func icon(for contentType: UTType, folderState: FolderState? = nil, filename: String? = nil) -> SymbolSource? {
        if let folderState, let icons = filename.flatMap({ name in folders[name] }) ?? defaultFolder { return icons.icon(for: folderState) }
        guard folderState == nil else { return nil }
        if let filename, let named = filenames[filename] { return named }
        if let exact = types[contentType] { return exact }
        return bestSupertypeMatch(for: contentType)
    }

    private func bestSupertypeMatch(for contentType: UTType) -> SymbolSource? {
        let matching = types.keys.filter { candidate in contentType.conforms(to: candidate) }
        let mostSpecific = matching.filter { candidate in !matching.contains { other in other != candidate && other.conforms(to: candidate) } }
        return mostSpecific.min { lhs, rhs in lhs.identifier < rhs.identifier }.flatMap { winner in types[winner] }
    }
}

public enum FileIconRequest: Hashable, Sendable {
    case contentType(UTType, folderState: FileIconRules.FolderState? = nil)
    case file(URL, contentType: UTType, isDirectory: Bool)
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor FileIconCache {
    // --- [KEYS]

    private enum CacheKey: Hashable, Sendable {
        case contentType(rules: FileIconRules, type: UTType, folderState: FileIconRules.FolderState?)
        case directory(rules: FileIconRules, url: URL)
    }

    // --- [STATE]

    private var entries: BoundedCache<CacheKey, SymbolSource>
    private let nativeResolver: @Sendable (FileIconRequest) -> SymbolSource

    public init(capacity: Int = 256, nativeResolver: @escaping @Sendable (FileIconRequest) -> SymbolSource = FileIconCache.defaultNativeResolver) {
        entries = BoundedCache(capacity: capacity)
        self.nativeResolver = nativeResolver
    }

    public nonisolated static func defaultNativeResolver(_ request: FileIconRequest) -> SymbolSource {
        let image: NSImage =
            switch request {
            case .contentType(let type, let folderState): NSWorkspace.shared.icon(for: folderState == nil ? type : .folder)
            case .file(let url, let type, let isDirectory): isDirectory ? NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)) : NSWorkspace.shared.icon(for: type)
            }
        return .image(Image(nsImage: image))
    }

    // --- [LOOKUP]

    public var capacity: Int { entries.capacity }

    public var count: Int { entries.count }

    public func clear() { entries.removeAll() }

    public func cachedIcon(for contentType: UTType, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) -> SymbolSource? {
        entries.touch(.contentType(rules: rules, type: contentType, folderState: folderState))
    }

    public func icon(for contentType: UTType, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) -> SymbolSource {
        let key = CacheKey.contentType(rules: rules, type: contentType, folderState: folderState)
        if let existing = entries.touch(key) { return existing }
        let resolved = rules.icon(for: contentType, folderState: folderState) ?? nativeResolver(.contentType(contentType, folderState: folderState))
        entries[key] = resolved
        return resolved
    }

    public func icon(for url: URL, folderState: FileIconRules.FolderState? = nil, rules: FileIconRules = FileIconRules()) async -> SymbolSource {
        let metadata = await Self.readMetadata(for: url)
        let type = metadata.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .item
        let isPackage = metadata.isPackage ?? type.conforms(to: .package)
        let isDirectory = metadata.isDirectory ?? (url.hasDirectoryPath || type.conforms(to: .directory))
        let resolvedFolderState = folderState ?? (isDirectory && !isPackage ? .collapsed : nil)
        let filename = url.lastPathComponent

        if let overridden = rules.icon(for: type, folderState: resolvedFolderState, filename: filename) { return overridden }

        if metadata.isDirectory == true, folderState == nil {
            let dirKey = CacheKey.directory(rules: rules, url: url.standardizedFileURL)
            if let existing = entries.touch(dirKey) { return existing }
            let resolved = nativeResolver(.file(url, contentType: type, isDirectory: true))
            entries[dirKey] = resolved
            return resolved
        }

        let key = CacheKey.contentType(rules: rules, type: type, folderState: resolvedFolderState)
        if let existing = entries.touch(key) { return existing }
        let resolved = nativeResolver(.contentType(type, folderState: resolvedFolderState))
        entries[key] = resolved
        return resolved
    }

    // --- [METADATA]

    @concurrent private static func readMetadata(for url: URL) async -> (contentType: UTType?, isDirectory: Bool?, isPackage: Bool?) {
        guard url.isFileURL else { return (nil, nil, nil) }
        return switch Result(catching: { try url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey]) }) {
        case .success(let values): (values.contentType, values.isDirectory, values.isPackage)
        case .failure: (nil, nil, nil)
        }
    }
}
