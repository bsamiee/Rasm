package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package enum CrashReportFixture {
    private struct Metadata: Encodable {
        enum CodingKeys: String, CodingKey {
            case bugType = "bug_type"
            case name, timestamp, bundleID
        }

        let bugType = "309"
        let name: String?
        let timestamp: String?
        let bundleID: String?
    }

    private struct Payload: Encodable {
        let pid: pid_t
        let captureTime: String
        let procLaunch: String?
        let procName: String?
        let procPath: String?
        let bundleInfo: [String: String]?
        let isSimulated: Int?
    }

    package static func write(
        to file: URL, pid: pid_t, captured: String, launched: String? = nil, executable: String? = nil, bundleIdentifier: String? = nil, isSimulated: Bool = false,
        generated: String? = nil, modifiedAt: Date? = nil
    ) throws {
        let name = executable.map { path in URL(filePath: path).lastPathComponent }
        let metadata = Metadata(name: name, timestamp: generated, bundleID: bundleIdentifier)
        let payload = Payload(
            pid: pid, captureTime: captured, procLaunch: launched, procName: name, procPath: executable,
            bundleInfo: bundleIdentifier.map { identifier in [kCFBundleIdentifierKey as String: identifier] }, isSimulated: isSimulated ? 1 : nil)
        let encoder = JSONEncoder()
        try (encoder.encode(metadata) + Data([UInt8(ascii: "\n")]) + encoder.encode(payload)).write(to: file, options: .atomic)
        switch modifiedAt {
        case let date?: try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path(percentEncoded: false))
        case nil: ()
        }
    }
}
