public import Encoding
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct Bookmark: Equatable, Sendable {
    public enum Access: Sendable {
        case readWrite
        case readOnly
    }

    public let url: URL
    public let isStale: Bool

    public static func create(for url: URL, access: Access = .readWrite, including keys: Set<URLResourceKey>? = nil, relativeTo base: URL? = nil) throws(DomainError<FileReason>) -> Data {
        let options: URL.BookmarkCreationOptions =
            switch access {
            case .readWrite: [.withSecurityScope]
            case .readOnly: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
            }
        return try DomainError<FileReason>.catching(subject: url.path(percentEncoded: false)) { try url.bookmarkData(options: options, includingResourceValuesForKeys: keys, relativeTo: base) }
    }

    public static func resolve(_ data: Data, options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI], relativeTo base: URL? = nil) throws(DomainError<FileReason>) -> Self {
        var isStale = false
        return try DomainError<FileReason>.catching(subject: "bookmark") {
            let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: base, bookmarkDataIsStale: &isStale)
            return Self(url: url, isStale: isStale)
        }
    }

    public func withAccess<Value, Failure: Error>(_ body: (URL) throws(Failure) -> Value) throws(Failure) -> Value {
        let release: (() -> Void)? = url.startAccessingSecurityScopedResource() ? { url.stopAccessingSecurityScopedResource() } : nil
        defer { release?() }
        return try body(url)
    }

    public func withAccess<Value, Failure: Error>(_ body: (URL) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let release: (() -> Void)? = url.startAccessingSecurityScopedResource() ? { url.stopAccessingSecurityScopedResource() } : nil
        defer { release?() }
        return try await body(url)
    }
}
