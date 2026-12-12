package import Errors
package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct Bookmark: Equatable, Sendable {
    package enum Access: Sendable {
        case readWrite
        case readOnly
    }

    package let url: URL
    package let isStale: Bool

    package static func create(for url: URL, access: Access = .readWrite) throws(DomainError<FileReason>) -> Data {
        let options: URL.BookmarkCreationOptions =
            switch access {
            case .readWrite: [.withSecurityScope]
            case .readOnly: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
            }
        return try DomainError<FileReason>.catching(subject: url.path(percentEncoded: false)) { try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) }
    }

    package static func resolve(_ data: Data, options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]) throws(DomainError<FileReason>) -> Self {
        var isStale = false
        return try DomainError<FileReason>.catching(subject: "bookmark") {
            let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale)
            return Self(url: url, isStale: isStale)
        }
    }

    package func withAccess<Value, Failure: Error>(_ body: (URL) throws(Failure) -> Value) throws(Failure) -> Value {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
}
