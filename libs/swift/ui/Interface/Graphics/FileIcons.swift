import AppKit
public import Foundation
import SwiftUI
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct FileIconRules: Sendable {
    // --- [FOLDERS]

    public enum FolderState: Sendable {
        case collapsed
        case expanded
    }

    public struct FolderIcons: Sendable {
        public let collapsed: SymbolSource
        public let expanded: SymbolSource

        public init(collapsed: SymbolSource, expanded: SymbolSource) {
            self.collapsed = collapsed
            self.expanded = expanded
        }
    }

    // --- [OVERRIDES]

    private let filenames: [String: SymbolSource]
    private let types: [UTType: SymbolSource]
    private let folders: [String: FolderIcons]
    private let defaultFolder: FolderIcons?

    public init(
        filenames: [String: SymbolSource] = [:],
        types: [UTType: SymbolSource] = [:],
        folders: [String: FolderIcons] = [:],
        defaultFolder: FolderIcons? = nil,
    ) {
        self.filenames = filenames
        self.types = types
        self.folders = folders
        self.defaultFolder = defaultFolder
    }

    // --- [RESOLUTION]

    @MainActor
    public func icon(for url: URL, folderState: FolderState? = nil) -> SymbolSource {
        let values = url.isFileURL ? try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey]) : nil
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
        let filename = url.lastPathComponent
        let directory = values?.isDirectory
        let isDirectory = directory ?? (url.hasDirectoryPath || type?.conforms(to: .directory) == true)
        let isPackage = values?.isPackage ?? (type?.conforms(to: .package) == true)
        let folder = folderState ?? (isDirectory && !isPackage ? .collapsed : nil)
        if let folder, let icons = folders[filename] ?? defaultFolder {
            return folder == .expanded ? icons.expanded : icons.collapsed
        }
        if folder == nil, let icon = filenames[filename] ?? type.flatMap({ types[$0] }) { return icon }
        let workspace = NSWorkspace.shared
        let usePathIcon = folder == nil ? directory != nil : directory == true
        let nativeIcon =
            if usePathIcon {
                workspace.icon(forFile: url.path(percentEncoded: false))
            } else {
                workspace.icon(for: folder == nil ? type ?? .item : .folder)
            }
        return .image(Image(nsImage: nativeIcon))
    }
}
