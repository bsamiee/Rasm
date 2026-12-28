internal import AppKit
public import DeveloperToolsSupport
public import Foundation
internal import QuickLookThumbnailing
public import SwiftUI
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct FileIconRules: Equatable, Sendable {
    private let types: [UTType: Artwork]
    private let filenames: [String: Artwork]
    private let folders: [String: Folder]
    private let defaultFolder: Folder?

    public struct Folder: Equatable, Sendable {
        public var collapsed: Artwork
        public var expanded: Artwork

        public init(_ collapsed: Artwork, expanded: Artwork? = nil) {
            self.collapsed = collapsed
            self.expanded = expanded ?? collapsed
        }
    }

    public init(types: [UTType: Artwork] = [:], filenames: [String: Artwork] = [:], folders: [String: Folder] = [:], defaultFolder: Folder? = nil) {
        func folded<Value>(_ rules: [String: Value]) -> [String: Value] {
            Dictionary(rules.sorted { first, second in first.key < second.key }.map { ($0.key.lowercased(), $0.value) }) { _, last in last }
        }
        self.types = types
        self.filenames = folded(filenames)
        self.folders = folded(folders)
        self.defaultFolder = defaultFolder
    }

    public func artwork(for type: UTType, named name: String? = nil, isExpanded: Bool = false) -> Artwork? {
        let state: KeyPath<Folder, Artwork> = isExpanded ? \.expanded : \.collapsed
        let name = name?.lowercased() ?? ""
        let isFolder = type.conforms(to: .directory) && !type.conforms(to: .package)
        let (named, general) = isFolder ? (folders[name]?[keyPath: state], defaultFolder?[keyPath: state]) : (filenames[name], nil)
        var inherited: Artwork? {
            let matching = types.keys.filter(type.isSubtype(of:))
            let nearest = matching.lazy.filter { candidate in !matching.contains(where: candidate.isSupertype(of:)) }.min { first, second in first.identifier < second.identifier }
            return nearest.flatMap { types[$0] }
        }
        return named ?? types[type] ?? inherited ?? general
    }
}

public enum SymbolSource: Equatable, Sendable {
    public enum Representation: Hashable, Sendable {
        case icon
        case preview
    }

    case artwork(Artwork)
    case file(URL, as: Representation = .icon, isExpanded: Bool = false)
    case contentType(UTType, isExpanded: Bool = false)

    public static func system(_ name: String, variableValue: Double? = nil, fallback: ImageResource? = nil) -> Self {
        .artwork(.symbol(SystemSymbol(name, variableValue: variableValue, fallback: fallback)))
    }

    public static func image(_ image: Image) -> Self { .artwork(.image(image)) }

    private static func namedType(of url: URL) -> UTType { url.hasDirectoryPath ? .folder : UTType(filenameExtension: url.pathExtension) ?? .item }

    var placeholder: Artwork {
        func standard(isFolder: Bool, isExpanded: Bool) -> Artwork {
            let name =
                switch (isFolder, isExpanded) {
                case (false, _): "doc"
                case (true, false): "folder"
                case (true, true): "folder.fill"
                }
            return .symbol(SystemSymbol(name))
        }
        return switch self {
        case .artwork(let artwork): artwork
        case .file(let url, _, let isExpanded): standard(isFolder: url.hasDirectoryPath, isExpanded: isExpanded)
        case .contentType(let type, let isExpanded): standard(isFolder: type.conforms(to: .directory), isExpanded: isExpanded)
        }
    }

    @concurrent func artwork(by rules: FileIconRules, size: CGFloat, scale: CGFloat) async -> Artwork {
        func thumbnail(of url: URL, _ types: QLThumbnailGenerator.Request.RepresentationTypes) async -> Artwork {
            let thumbnail = await Result { () async throws(any Error) in
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: scale, representationTypes: types)
                request.iconMode = types == .icon
                return try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
            }
            return switch thumbnail {
            case .success(let image): .image(Image(nsImage: image))
            case .failure: .image(Image(nsImage: NSWorkspace.shared.icon(for: Self.namedType(of: url))))
            }
        }
        switch self {
        case .artwork(let artwork): return artwork
        case .contentType(let type, let isExpanded): return rules.artwork(for: type, isExpanded: isExpanded) ?? .image(Image(nsImage: NSWorkspace.shared.icon(for: type)))
        case .file(let url, .preview, _): return await thumbnail(of: url, .all)
        case .file(let url, .icon, let isExpanded):
            let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
            switch rules.artwork(for: type ?? Self.namedType(of: url), named: url.lastPathComponent, isExpanded: isExpanded) {
            case let ruled?: return ruled
            case nil: return await thumbnail(of: url, .icon)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fileIconRules = FileIconRules() }
