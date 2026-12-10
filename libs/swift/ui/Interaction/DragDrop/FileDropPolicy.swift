public import Foundation
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public struct FileCandidateMetadata: Equatable, Sendable {
    public let isRegularFile: Bool
    public let isDirectory: Bool
    public let isPackage: Bool
    public let contentType: UTType?

    public init(
        isRegularFile: Bool,
        isDirectory: Bool,
        isPackage: Bool,
        contentType: UTType?,
    ) {
        self.isRegularFile = isRegularFile
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.contentType = contentType
    }

    public init?(url: URL) {
        guard url.isFileURL else { return nil }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .contentTypeKey]
        do {
            let info = try url.resourceValues(forKeys: keys)
            let contentType = info.contentType
            let isPackage = info.isPackage == true || contentType?.conforms(to: .package) == true
            self.init(
                isRegularFile: info.isRegularFile == true,
                isDirectory: info.isDirectory == true,
                isPackage: isPackage,
                contentType: contentType,
            )
        } catch {
            return nil
        }
    }
}

public struct FileDropPolicy: Equatable, Hashable, Sendable {
    public let allowedContentTypes: [UTType]
    public let allowsDirectories: Bool
    public let allowsMultiple: Bool

    public init(
        allowedContentTypes: [UTType] = [],
        allowsDirectories: Bool = false,
        allowsMultiple: Bool = true,
    ) {
        self.allowedContentTypes = allowedContentTypes
        self.allowsDirectories = allowsDirectories
        self.allowsMultiple = allowsMultiple
    }

    public var selectableTypes: [UTType] {
        let files = allowedContentTypes.isEmpty ? [.data, .package] : allowedContentTypes
        return allowsDirectories ? files + [.directory] : files
    }

    public func accepts(contentType: UTType?) -> Bool {
        guard !allowedContentTypes.isEmpty else { return true }
        guard let contentType else { return false }
        return allowedContentTypes.contains { allowed in contentType.conforms(to: allowed) }
    }

    public func accepts(_ metadata: FileCandidateMetadata) -> Bool {
        switch (metadata.isRegularFile, metadata.isDirectory, metadata.isPackage) {
            case (_, true, false): allowsDirectories
            case (true, _, _), (_, true, true): accepts(contentType: metadata.contentType)
            case (false, false, _): false
        }
    }

    public func accepted(_ urls: [URL]) -> [URL] {
        acceptedItems(urls) { url in url }
    }

    public func acceptedItems<Item>(_ items: [Item], url: (Item) -> URL) -> [Item] {
        func matches(_ item: Item) -> Bool {
            guard let metadata = FileCandidateMetadata(url: url(item)) else { return false }
            return accepts(metadata)
        }
        if allowsMultiple { return items.filter(matches) }
        return items.first(where: matches).map { first in [first] } ?? []
    }

    public func withAcceptedFiles<Item, Value, Failure: Error>(
        _ items: [Item],
        url: (Item) -> URL,
        _ apply: ([Item]) throws(Failure) -> Value,
    ) throws(Failure) -> Value {
        let accessed = items.compactMap { item -> URL? in
            let file = url(item)
            return file.isFileURL && file.startAccessingSecurityScopedResource() ? file : nil
        }
        defer {
            for file in accessed { file.stopAccessingSecurityScopedResource() }
        }
        return try apply(acceptedItems(items, url: url))
    }
}
