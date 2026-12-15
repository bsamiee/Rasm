package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct CrashReportFixture: Encodable, Sendable {
    // --- [FIELDS]

    let pid: pid_t
    let captureTime: String
    let procLaunch: String?
    let procPath: String?
    let bundleInfo: [String: String]?
    let isSimulated: Int?

    package init(pid: pid_t, executable: String? = nil, captured: String = "2026-11-30 16:55:31.5000 -0600", launched: String? = nil, bundleIdentifier: String? = nil, isSimulated: Bool = false) {
        self.pid = pid
        captureTime = captured
        procLaunch = launched
        procPath = executable
        bundleInfo = bundleIdentifier.map { identifier in [kCFBundleIdentifierKey as String: identifier] }
        self.isSimulated = isSimulated ? 1 : nil
    }

    // --- [WRITING]

    package func write(to file: URL) throws(any Error) { try Self.write(body: JSONEncoder().encode(self), to: file) }

    package static func write(body: Data, to file: URL) throws(any Error) { try (Data("{\"bug_type\":\"309\"}\n".utf8) + body).write(to: file) }
}
