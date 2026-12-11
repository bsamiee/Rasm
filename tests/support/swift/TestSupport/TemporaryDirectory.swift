public import Foundation
internal import IssueReporting

// --- [SERVICES] ------------------------------------------------------------------------

public enum TemporaryDirectory: Sendable {
    @TaskLocal
    public static var current: URL?
}

public enum TestHost: Sendable {
    public static var hasBundleIdentifier: Bool { Bundle.main.bundleIdentifier != nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func withTemporaryDirectory<T, E: Error>(_ body: (URL) async throws(E) -> T) async throws -> T {
    let url: URL = FileManager.default.temporaryDirectory
        .appending(component: UUID().uuidString, directoryHint: .isDirectory)
        .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    defer {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            reportIssue(error)
        }
    }
    return try await TemporaryDirectory.$current.withValue(url) {
        try await body(url)
    }
}
