package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct ResolvedBookmark: Equatable, Sendable {
    package let url: URL
    package let isStale: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    package func securityScopedBookmark(readOnly: Bool = false) throws(FileFailure) -> Data {
        var options: BookmarkCreationOptions = [.withSecurityScope]
        if readOnly { options.insert(.securityScopeAllowOnlyReadAccess) }
        do {
            return try bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw FileFailure(file: self, reason: .filesystem(error as NSError))
        }
    }

    package static func resolveSecurityScopedBookmark(_ data: Data, options: BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]) throws(FileFailure) -> ResolvedBookmark {
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale)
            return ResolvedBookmark(url: url, isStale: isStale)
        } catch {
            throw FileFailure(file: URL(filePath: "/"), reason: .filesystem(error as NSError))
        }
    }

    package func withSecurityScopedAccess<Value, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        let accessed = startAccessingSecurityScopedResource()
        defer { if accessed { stopAccessingSecurityScopedResource() } }
        return try body()
    }
}
