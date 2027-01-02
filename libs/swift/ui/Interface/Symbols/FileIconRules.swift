internal import AppKit
internal import Concurrency
public import DeveloperToolsSupport
internal import Files
public import Foundation
internal import QuickLookThumbnailing
public import SwiftUI
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct FileIconRules: Equatable, Sendable {
    public struct Folder: Equatable, Sendable {
        public var collapsed: Artwork
        public var expanded: Artwork

        public init(_ collapsed: Artwork, expanded: Artwork? = nil) {
            self.collapsed = collapsed
            self.expanded = expanded ?? collapsed
        }
    }

    private let types: [UTType: Artwork]
    private let filenames: [String: Artwork]
    private let folders: [String: Folder]
    private let defaultFolder: Folder?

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

        @MainActor fileprivate func request(for file: URL, type: UTType?, size: CGSize, scale: CGFloat) -> QLThumbnailGenerator.Request {
            let icon = self == .icon
            let request = QLThumbnailGenerator.Request(fileAt: file, size: size, scale: scale, representationTypes: icon ? .icon : .all)
            request.iconMode = icon
            request.contentType = type
            return request
        }
    }

    case artwork(Artwork)
    case file(URL, as: Representation = .icon, isExpanded: Bool = false)
    case contentType(UTType, isExpanded: Bool = false)

    var placeholder: Artwork {
        switch self {
        case .artwork(let artwork): artwork
        case .file(let url, _, let expanded): .symbol(Self.placeholder(directory: url.hasDirectoryPath, expanded: expanded))
        case .contentType(let type, let expanded): .symbol(Self.placeholder(directory: type.conforms(to: .directory), expanded: expanded))
        }
    }

    private static func placeholder(directory: Bool, expanded: Bool) -> SystemSymbol { SystemSymbol(directory ? expanded ? "folder.fill" : "folder" : "doc") }

    public static func system(_ name: String, variableValue: Double? = nil, fallback: ImageResource? = nil) -> Self {
        .artwork(.symbol(SystemSymbol(name, variableValue: variableValue, fallback: fallback)))
    }

    public static func image(_ image: Image) -> Self { .artwork(.image(image)) }

    @concurrent func artwork(by rules: FileIconRules, size: CGFloat, scale: CGFloat) async -> Artwork? {
        switch self {
        case .artwork(let artwork): artwork
        case .contentType(let type, let isExpanded): rules.artwork(for: type, isExpanded: isExpanded) ?? .image(Image(nsImage: NSWorkspace.shared.icon(for: type)))
        case .file(let url, let representation, let isExpanded):
            await [url].withSecurityScope {
                let type = url.currentContentType()
                let fallback = type ?? Self.namedType(of: url)
                let named = representation == .icon ? rules.artwork(for: fallback, named: url.lastPathComponent, isExpanded: isExpanded) : nil
                let drawn = named == nil && !Task.isCancelled ? await Self.thumbnail(of: url, type: type, as: representation, size: size, scale: scale) : nil
                let thumbnail = drawn.map { image in Artwork.image(Image(decorative: image, scale: scale)) }
                return Task.isCancelled ? nil : named ?? thumbnail ?? .image(Image(nsImage: NSWorkspace.shared.icon(for: fallback)))
            }
        }
    }

    private static func namedType(of url: URL) -> UTType { url.hasDirectoryPath ? .folder : UTType(filenameExtension: url.pathExtension) ?? .item }

    @MainActor private static func thumbnail(of url: URL, type: UTType?, as representation: Representation, size: CGFloat, scale: CGFloat) async -> CGImage? {
        let request = representation.request(for: url, type: type, size: CGSize(width: size, height: size), scale: scale)
        let drawn = request.image()
        do { return try await drawn.value() } catch {
            QLThumbnailGenerator.shared.cancel(request)
            _ = await drawn.wait()
            return nil
        }
    }
}

extension QLThumbnailGenerator.Request {
    @MainActor fileprivate func image() -> Deferred<CGImage?, Never> {
        let drawn = Deferred<CGImage?, Never>()
        QLThumbnailGenerator.shared.generateBestRepresentation(for: self) { representation, _ in drawn.resolve(representation?.cgImage) }
        return drawn
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fileIconRules = FileIconRules() }
