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
            if try registrations().allSatisfy({ entry in entry.lastPathComponent == folder.lastPathComponent }) { try statusLine.restore() }
            try folder.remove()
        }
    }

    private var statusLine: StatusLineSettings {
        StatusLineSettings(file: settings.resolvingSymlinksInPath(), receipt: directory.appending(path: ".statusline.json"))
    }

    private func registration(for identity: AccountIdentity) -> URL {
        let email = identity.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = Hex.encode(SHA256.hash(data: Data(email.utf8)))
        return directory.appending(path: key, directoryHint: .isDirectory)
    }

    private func registrations() throws(AccountError) -> [URL] {
        do {
            let entries = try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) }
            return entries?.filter { entry in
                let name = entry.lastPathComponent.utf8
                return name.count == SHA256.byteCount * 2
                    && name.allSatisfy { byte in (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) }
            } ?? []
        } catch { throw AccountError(subject: directory.lastPathComponent, reason: .filesystem(error as NSError)) }
    }

    private func withTrackingLock(_ operation: () throws(AccountError) -> Void) throws(AccountError) {
        try directory.createDirectory(permissions: .ownerReadWriteExecute)
        let path = directory.appending(path: ".tracking.lock").filePath
        do {
            try FileDescriptor.open(path, .writeOnly, options: [.create, .exclusiveLock, .closeOnExec, .noFollow], permissions: .ownerReadWrite).closeAfter(operation)
        } catch let failure as AccountError {
            throw failure
        } catch {
            throw AccountError(subject: directory.lastPathComponent, reason: .filesystem(error as NSError))
        }
    }

    // --- [READINGS]

    func snapshotFiles() throws(AccountError) -> [URL] { try registrations().map { account in account.appending(path: "status.json") } }

    func reading(for identity: AccountIdentity) throws(AccountError) -> AntigravityReading? {
        try reading(at: registration(for: identity).appending(path: "status.json"))
    }

    func reading(at url: URL) throws(AccountError) -> AntigravityReading? {
        let folder = url.deletingLastPathComponent()
        guard url.lastPathComponent == "status.json", folder.deletingLastPathComponent().resolvingSymlinksInPath().path() == directory.resolvingSymlinksInPath().path() else { return nil }
        guard let data = try url.contents() else { return nil }
        let capture = try JSONDecoder().decode(CaptureTime.self, from: data, subject: url.lastPathComponent)
        guard let reading = try AntigravityReading.decode(data, observedAt: capture.capturedAt),
            registration(for: reading.identity).lastPathComponent == folder.lastPathComponent
        else { return nil }
        return reading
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

    private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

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
                case .integer, .unsignedInteger, .number, .string, .array: throw refused(.antigravityInvalidStatusLine)
            }
        let line = object ?? [:]
        let current: String? =
            switch line["command"] {
                case nil, .null: nil
                case .string(let value): value
                case .bool, .integer, .unsignedInteger, .number, .array, .object: throw refused(.antigravityInvalidStatusLine)
            }
        let enabled: Bool? =
            switch line["enabled"] {
                case .bool(let value): value
                case nil, .null, .integer, .unsignedInteger, .number, .string, .array, .object: flag
            }
        guard enabled != false else { throw refused(.antigravitySettingsDisabled) }
        guard FileManager.default.isExecutableFile(atPath: helper.path(percentEncoded: false)) else { throw refused(.antigravityHelperMissing) }
        let prior = try savedReceipt().flatMap { saved in saved.owns(current) ? saved : nil }
        let original: JSONValue? =
            if let prior {
                try prior.original.map { bytes throws(AccountError) in try decode(bytes) }
            } else if let object {
                .object(object.filter { name, _ in name == "command" || name == "stack_with_default" })
            } else {
                originalLine
            }
        let oldCommand: String? =
            if case .object(let saved) = original, case .string(let value) = saved["command"], !value.isEmpty {
                value
            } else {
                nil
            }
        let program = shellWord(helper.path(percentEncoded: false))
        let target = shellWord(directory.path(percentEncoded: false))
        let source = "RELAY_ANTIGRAVITY_PID=\"$PPID\""
        let command =
            if let configured = oldCommand {
                "if [ -x \(program) ]; then \(source) \(program) --pass-through \(target); else /bin/cat; fi | /bin/sh -c \(shellWord(configured))"
            } else {
                "if [ -x \(program) ]; then \(source) exec \(program) \(target); else exec /bin/cat >/dev/null; fi"
            }
        guard current != command else { return }
        let updates: [String: JSONValue] = oldCommand == nil && prior == nil ? ["stack_with_default": .bool(true), "command": .string(command)] : ["command": .string(command)]
        let updated = line.merging(updates) { _, new in new }
        let next = try encode(.object(settings.merging(["statusLine": .object(updated)]) { _, new in new }))
        let originalData = try original.map { value throws(AccountError) in try encode(value) }
        let saved = try JSONEncoder().encode(Receipt(command: command, previousCommand: prior == nil ? nil : current, original: originalData), subject: receipt.lastPathComponent)
        try saved.writeAtomically(to: receipt, permissions: .ownerReadWrite)
        try replace(before, with: next)
    }

    func restore() throws(AccountError) {
        guard let old = try savedReceipt() else { return }
        let before = try file.contents()
        let settings = try fields(in: before)
        if case .object(let line) = settings["statusLine"], case .string(let command) = line["command"], old.owns(command) {
            let original = try old.original.map { bytes throws(AccountError) in try decode(bytes) }
            let options: [String: JSONValue] =
                if case .object(let saved) = original { saved } else { [:] }
            let hadCommand = if case .string(let value) = options["command"] { !value.isEmpty } else { false }
            let restoredKeys = Set(["command"] + (!hadCommand && line["stack_with_default"] == .bool(true) ? ["stack_with_default"] : []))
            let restored = line.filter { key, _ in !restoredKeys.contains(key) }.merging(options.filter { key, _ in restoredKeys.contains(key) }) { _, old in old }
            let restoredLine = restored.isEmpty ? original : .object(restored)
            let updated = settings.filter { key, _ in key != "statusLine" }.merging(restoredLine.map { ["statusLine": $0] } ?? [:]) { _, old in old }
            try replace(before, with: encode(.object(updated)))
        }
        try receipt.remove()
    }

    private func savedReceipt() throws(AccountError) -> Receipt? {
        try receipt.contents().map { data throws(AccountError) in try JSONDecoder().decode(Receipt.self, from: data, subject: receipt.lastPathComponent) }
    }

    // --- [TRANSFER]

    private func replace(_ expected: Data?, with replacement: Data) throws(AccountError) {
        try file.deletingLastPathComponent().createDirectory(permissions: .ownerReadWriteExecute)
        guard try file.contents() == expected else { throw refused(.antigravitySettingsChanged(nil)) }
        let target = file.filePath
        let temporary = file.deletingLastPathComponent().appending(path: ".relay-settings-\(UUID().uuidString).json")
        let staged = temporary.filePath
        let mode = try permissions(of: target, present: expected != nil)
        try replacement.writeAtomically(to: temporary, permissions: mode)
        var preserve = false
        defer { if !preserve { try? temporary.remove() } }

        do throws(Errno) {
            try staged.rename(to: target, options: expected == nil ? .exclusive : .swap)
        } catch {
            if error == .fileExists || error == .noSuchFileOrDirectory { throw refused(.antigravitySettingsChanged(nil)) }
            throw AccountError(subject: file.lastPathComponent, reason: .filesystem(error as NSError))
        }
        guard expected != nil else { return }
        preserve = true
        if case .success(true) = Result(catching: { () throws -> Bool in
            try temporary.contents() == expected && permissions(of: staged, present: true) == mode
        }) {
            preserve = false
            return
        }
        if case .success(true) = Result(catching: { () throws -> Bool in
            guard try file.contents() == replacement else { return false }
            try staged.rename(to: target, options: .swap)
            return try temporary.contents() == replacement
        }) {
            preserve = false
        }
        throw refused(.antigravitySettingsChanged(temporary))
    }

    private func permissions(of path: FilePath, present: Bool) throws(AccountError) -> FilePermissions {
        guard present else { return .ownerReadWrite }
        do { return try path.stat().permissions } catch { throw AccountError(subject: file.lastPathComponent, reason: .filesystem(error as NSError)) }
    }

    // --- [SETTINGS_FIELDS]

    private func fields(in data: Data?) throws(AccountError) -> [String: JSONValue] {
        guard let data else { return [:] }
        guard case .object(let object) = try decode(data) else { throw refused(.antigravityInvalidDocument) }
        return object
    }

    private func decode(_ data: Data) throws(AccountError) -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data, subject: file.lastPathComponent)
    }

    private func encode(_ value: JSONValue) throws(AccountError) -> Data {
        try Self.jsonEncoder.encode(value, subject: file.lastPathComponent)
    }

    private func refused(_ reason: AccountError.Reason) -> AccountError {
        AccountError(subject: file.lastPathComponent, reason: reason)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private nonisolated func shellWord(_ value: String) -> String { "'\(value.replacing("'", with: "'\\''"))'" }
