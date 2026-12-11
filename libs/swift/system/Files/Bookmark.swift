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
        do {
            return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw DomainError<FileReason>(file: url, error)
        }
    }

    package static func resolve(_ data: Data, options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]) throws(DomainError<FileReason>) -> Self {
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale)
            return Self(url: url, isStale: isStale)
        } catch {
            throw DomainError<FileReason>(subject: "bookmark", reason: .filesystem(error as NSError))
        }
    }

    package func withAccess<Value, Failure: Error>(_ body: (URL) throws(Failure) -> Value) throws(Failure) -> Value {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
}
