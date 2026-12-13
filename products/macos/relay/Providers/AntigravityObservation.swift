internal import CryptoKit
internal import Encoding
internal import Files
internal import Foundation
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

nonisolated struct AntigravityObservation: Sendable {
    // --- [STATE]

    private struct CaptureTime: Decodable {
        enum CodingKeys: String, CodingKey { case capturedAt = "captured_at" }
        let capturedAt: Date
    }

    let directory: URL
    private let settings: URL
    private let helper: URL

    init(locations: FileLocations, helper: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/relay-antigravity-capture")) {
        directory = locations.stateDirectory.appending(path: "Antigravity", directoryHint: .isDirectory)
        settings = locations.home.appending(path: ".gemini/antigravity-cli/settings.json")
        self.helper = helper
    }

    // --- [TRACKING]

    @concurrent func track(_ identity: AccountIdentity) async throws(AccountError) {
        try withTrackingLock { () throws(AccountError) in
            try registration(for: identity).createDirectory(permissions: .ownerReadWriteExecute)
            try statusLine.install(helper: helper, directory: directory)
        }
    }

    @concurrent func forget(_ identity: AccountIdentity) async throws(AccountError) {
        try withTrackingLock { () throws(AccountError) in
            let folder = registration(for: identity)
            switch try registrations().first(where: { entry in entry.lastPathComponent != folder.lastPathComponent }) {
            case nil: try statusLine.restore()
            case .some: break
            }
            try folder.remove()
        }
    }

    private var statusLine: StatusLineSettings { StatusLineSettings(file: settings.resolvingSymlinksInPath(), receipt: directory.appending(path: ".statusline.json")) }

    private func registration(for identity: AccountIdentity) -> URL {
        let key = Hex.encode(SHA256.hash(data: Data(identity.accountID.utf8)))
        return directory.appending(path: key, directoryHint: .isDirectory)
    }

    private func registrations() throws(AccountError) -> [URL] {
        try AccountError.catching {
            let entries = try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) }
            return entries?.filter { entry in
                let name = entry.lastPathComponent.utf8
                return name.count == SHA256.byteCount * 2
                    && name.allSatisfy { byte in (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) }
            } ?? []
        }
    }

    private func withTrackingLock(_ operation: () throws(AccountError) -> Void) throws(AccountError) {
        try directory.createDirectory(permissions: .ownerReadWriteExecute)
        let path = directory.appending(path: ".tracking.lock").filePath
        try AccountError.catching {
            try FileDescriptor.open(path, .writeOnly, options: [.create, .exclusiveLock, .closeOnExec, .noFollow], permissions: .ownerReadWrite).closeAfter(operation)
        }
    }

    // --- [READINGS]

    func snapshotFiles() throws(AccountError) -> [URL] { try registrations().map { account in account.appending(path: "status.json") } }

    func reading(for identity: AccountIdentity) throws(AccountError) -> AntigravityReading? { try reading(at: registration(for: identity).appending(path: "status.json")) }

    func reading(at url: URL) throws(AccountError) -> AntigravityReading? {
        let folder = url.deletingLastPathComponent()
        switch url.lastPathComponent {
        case "status.json" where folder.deletingLastPathComponent().resolvingSymlinksInPath().path() == directory.resolvingSymlinksInPath().path():
            return try url.contents().flatMap { data throws(AccountError) in
                let capture = try AccountError.catching { try JSONDecoder().decode(CaptureTime.self, from: data) }
                return try AntigravityReading.decode(data, observedAt: capture.capturedAt).flatMap { reading in
                    registration(for: reading.identity).lastPathComponent == folder.lastPathComponent ? reading : nil
                }
            }
        default: return nil
        }
    }
}

private nonisolated struct StatusLineSettings {
    // --- [DOCUMENT]

    private struct Receipt: Codable {
        let command: String
        let previousCommand: String?
        let original: Data?

        func owns(_ value: String?) -> Bool { value == command || value != nil && value == previousCommand }
    }

    private static let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])

    let file: URL
    let receipt: URL

    // --- [INSTALLATION]

    func install(helper: URL, directory: URL) throws(AccountError) {
        let before = try file.contents()
        let settings = try fields(in: before)
        let originalLine = settings["statusLine"]
        let (object, flag): ([String: JSONValue]?, Bool?) =
            switch originalLine {
            case nil, .null: (nil, nil)
            case .object(let fields): (fields, nil)
            case .bool(let value): (nil, value)
            default: throw AccountError(.antigravityInvalidStatusLine)
            }
        let line = object ?? [:]
        let current: String? =
            switch line["command"] {
            case nil, .null: nil
            case .string(let value): value
            default: throw AccountError(.antigravityInvalidStatusLine)
            }
        let enabled: Bool? =
            switch line["enabled"] {
            case .bool(let value): value
            default: flag
            }
        switch enabled {
        case let flag? where !flag: throw AccountError(.antigravitySettingsDisabled)
        case _ where !FileManager.default.isExecutableFile(atPath: helper.path(percentEncoded: false)): throw AccountError(.antigravityHelperMissing)
        default: break
        }
        let prior = try savedReceipt().flatMap { saved in saved.owns(current) ? saved : nil }
        let original: JSONValue? =
            switch (prior, object) {
            case (let prior?, _): try prior.original.map(decode)
            case (nil, let object?): .object(object.filter { name, _ in name == "command" || name == "stack_with_default" })
            case (nil, nil): originalLine
            }
        let oldCommand: String? =
            switch original {
            case .object(let saved): Self.command(in: saved).flatMap { $0.isEmpty ? nil : $0 }
            default: nil
            }
        let program = shellWord(helper.path(percentEncoded: false))
        let target = shellWord(directory.path(percentEncoded: false))
        let source = "RELAY_ANTIGRAVITY_PID=\"$PPID\""
        let command =
            switch oldCommand {
            case let configured?: "if [ -x \(program) ]; then \(source) \(program) --pass-through \(target); else /bin/cat; fi | /bin/sh -c \(shellWord(configured))"
            case nil: "if [ -x \(program) ]; then \(source) exec \(program) \(target); else exec /bin/cat >/dev/null; fi"
            }
        switch current {
        case let installed? where installed == command: return
        default:
            let updates: [String: JSONValue] = oldCommand == nil && prior == nil ? ["stack_with_default": .bool(true), "command": .string(command)] : ["command": .string(command)]
            let updated = line.merging(updates) { _, new in new }
            let next = try encode(.object(settings.merging(["statusLine": .object(updated)]) { _, new in new }))
            let originalData = try original.map(encode)
            let saved = Receipt(command: command, previousCommand: prior == nil ? nil : current, original: originalData)
            try AccountError.catching { try JSONEncoder().encode(saved) }.writeAtomically(to: receipt, permissions: .ownerReadWrite)
            try replace(before, with: next)
        }
    }

    func restore() throws(AccountError) {
        switch try savedReceipt() {
        case nil: return
        case let old?:
            let before = try file.contents()
            let settings = try fields(in: before)
            switch settings["statusLine"] {
            case .object(let line) where old.owns(Self.command(in: line)):
                let original = try old.original.map(decode)
                let options: [String: JSONValue] =
                    switch original {
                    case .object(let saved): saved
                    default: [:]
                    }
                let hadCommand = Self.command(in: options)?.isEmpty == false
                let restoredKeys = Set(["command"] + (!hadCommand && line["stack_with_default"] == .bool(true) ? ["stack_with_default"] : []))
                let restored = line.filter { key, _ in !restoredKeys.contains(key) }.merging(options.filter { key, _ in restoredKeys.contains(key) }) { _, old in old }
                let restoredLine = restored.isEmpty ? original : .object(restored)
                let updated = settings.filter { key, _ in key != "statusLine" }.merging(restoredLine.map { ["statusLine": $0] } ?? [:]) { _, old in old }
                try replace(before, with: encode(.object(updated)))
            default: break
            }
            try receipt.remove()
        }
    }

    private func savedReceipt() throws(AccountError) -> Receipt? {
        try receipt.contents().map { data throws(AccountError) in try AccountError.catching { try JSONDecoder().decode(Receipt.self, from: data) } }
    }

    // --- [TRANSFER]

    private func replace(_ expected: Data?, with replacement: Data) throws(AccountError) {
        try file.deletingLastPathComponent().createDirectory(permissions: .ownerReadWriteExecute)
        switch try file.contents() {
        case expected: break
        default: throw AccountError(.antigravitySettingsChanged(nil))
        }
        let target = file.filePath
        let temporary = file.deletingLastPathComponent().appending(path: ".relay-settings-\(UUID().uuidString).json")
        let staged = temporary.filePath
        let mode: FilePermissions =
            switch expected {
            case nil: .ownerReadWrite
            case .some: try permissions(of: target)
            }
        try replacement.writeAtomically(to: temporary, permissions: mode)

        do throws(Errno) { try staged.rename(to: target, options: expected == nil ? .exclusive : .swap) } catch {
            _ = Result(catching: { try temporary.remove() })
            let failure =
                switch error {
                case .fileExists, .noSuchFileOrDirectory: AccountError(.antigravitySettingsChanged(nil))
                default: AccountError(.file(FileError(.system(error, at: target))))
                }
            throw failure
        }
        switch expected {
        case nil: return
        case .some:
            let displaced = Result { () throws(AccountError) -> FilePermissions? in
                switch try temporary.contents() {
                case expected: try permissions(of: staged)
                default: nil
                }
            }
            switch displaced {
            case .success(let displacedMode?) where displacedMode == mode: _ = Result(catching: { try temporary.remove() })
            default: try restoreDisplacedSettings(at: temporary, replacing: replacement)
            }
        }
    }

    private func restoreDisplacedSettings(at backup: URL, replacing installed: Data) throws(AccountError) -> Never {
        let restored = Result { () throws(AccountError) -> Bool in
            switch try file.contents() {
            case let current? where current == installed:
                try AccountError.catching(as: { (code: Errno) in .file(FileError(.system(code, at: backup.filePath))) }, { () throws(Errno) in
                    try backup.filePath.rename(to: file.filePath, options: .swap)
                })
                return try backup.contents() == installed
            default: return false
            }
        }
        switch restored {
        case .success(true): _ = Result(catching: { try backup.remove() })
        case .success(false), .failure: break
        }
        throw AccountError(.antigravitySettingsChanged(backup))
    }

    private func permissions(of path: FilePath) throws(AccountError) -> FilePermissions {
        try AccountError.catching(as: { (code: Errno) in .file(FileError(.system(code, at: path))) }, { () throws(Errno) in try path.stat().permissions })
    }

    // --- [SETTINGS_FIELDS]

    private func fields(in data: Data?) throws(AccountError) -> [String: JSONValue] {
        switch try data.map(decode) {
        case nil: [:]
        case .object(let object): object
        default: throw AccountError(.antigravityInvalidDocument)
        }
    }

    private static func command(in line: [String: JSONValue]) -> String? {
        switch line["command"] {
        case .string(let value): value
        default: nil
        }
    }

    private func decode(_ data: Data) throws(AccountError) -> JSONValue { try AccountError.catching { try JSONDecoder().decode(JSONValue.self, from: data) } }

    private func encode(_ value: JSONValue) throws(AccountError) -> Data { try AccountError.catching { try Self.encoder.encode(value) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private nonisolated func shellWord(_ value: String) -> String { "'\(value.replacing("'", with: "'\\''"))'" }
