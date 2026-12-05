import CoreFoundation
import CryptoKit
import Encoding
import Files
import Foundation
import System

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct AntigravityObservation: Sendable {
    private struct CaptureTime: Decodable {
        enum CodingKeys: String, CodingKey { case capturedAt = "captured_at" }
        let capturedAt: Date
    }

    let directory: URL
    private let settings: URL
    private let helper: URL

    init(locations: FileLocations) {
        directory = locations.stateDirectory.appending(path: "Antigravity", directoryHint: .isDirectory)
        settings = locations.home.appending(path: ".gemini/antigravity-cli/settings.json")
        helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/relay-antigravity-capture")
    }

    // --- [TRACKING]

    @concurrent func track(_ identity: AccountIdentity) async throws(AccountFailure) {
        try withTrackingLock { () throws(AccountFailure) in
            try createPrivateDirectory(registration(for: identity))
            try statusLine.install(helper: helper, directory: directory)
        }
    }

    @concurrent func forget(_ identity: AccountIdentity) async throws(AccountFailure) {
        try withTrackingLock { () throws(AccountFailure) in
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
        let key = SHA256.hash(data: Data(email.utf8)).hexEncoded()
        return directory.appending(path: key, directoryHint: .isDirectory)
    }

    private func registrations() throws(AccountFailure) -> [URL] {
        do {
            let entries = try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) }
            return entries?.filter { entry in
                let name = entry.lastPathComponent.utf8
                return name.count == SHA256.byteCount * 2 && name.allSatisfy { byte in (48...57).contains(byte) || (97...102).contains(byte) }
            } ?? []
        } catch { throw AccountFailure(subject: directory.lastPathComponent, reason: .filesystem(error)) }
    }

    private func withTrackingLock(_ operation: () throws(AccountFailure) -> Void) throws(AccountFailure) {
        try createPrivateDirectory(directory)
        let path = FilePath(directory.appending(path: ".tracking.lock").path(percentEncoded: false))
        do {
            try FileDescriptor.open(path, .writeOnly, options: [.create, .exclusiveLock, .closeOnExec, .noFollow], permissions: .ownerReadWrite).closeAfter(operation)
        } catch let failure as AccountFailure {
            throw failure
        } catch {
            throw AccountFailure(subject: directory.lastPathComponent, reason: .filesystem(error))
        }
    }

    // --- [READINGS]

    func snapshotFiles() throws(AccountFailure) -> [URL] { try registrations().map { account in account.appending(path: "status.json") } }

    func reading(for identity: AccountIdentity) throws(AccountFailure) -> AntigravityReading? {
        try reading(at: registration(for: identity).appending(path: "status.json"))
    }

    func reading(at url: URL) throws(AccountFailure) -> AntigravityReading? {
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

    let file: URL
    let receipt: URL

    // --- [INSTALLATION]

    func install(helper: URL, directory: URL) throws(AccountFailure) {
        let before = try file.contents()
        var settings = try fields(in: before)
        let raw = settings["statusLine"]
        let object = raw as? [String: Any]
        let flag = (raw as? NSNumber).flatMap { number in CFGetTypeID(number) == CFBooleanGetTypeID() ? number.boolValue : nil }
        guard raw == nil || object != nil || flag != nil || raw is NSNull else { throw refused(.invalidStatusLine) }
        var line = object ?? [:]
        guard line["command"] == nil || line["command"] is String || line["command"] is NSNull else { throw refused(.invalidStatusLine) }
        let enabled = line["enabled"] as? Bool ?? flag
        guard enabled != false else { throw refused(.disabled) }
        guard FileManager.default.isExecutableFile(atPath: helper.path(percentEncoded: false)) else { throw refused(.helperMissing) }
        let current = line["command"] as? String
        let prior = try savedReceipt().flatMap { saved in saved.owns(current) ? saved : nil }
        let original: Any? =
            if let prior {
                try prior.original.map { bytes throws(AccountFailure) in try decode(bytes) }
            } else if let object {
                object.filter { name, _ in name == "command" || name == "stack_with_default" }
            } else {
                raw
            }
        let oldCommand = (original as? [String: Any])?["command"] as? String
        let program = shellWord(helper.path(percentEncoded: false))
        let target = shellWord(directory.path(percentEncoded: false))
        let source = "RELAY_ANTIGRAVITY_PID=\"$PPID\""
        let command: String
        if let configured = oldCommand, !configured.isEmpty {
            command = "if [ -x \(program) ]; then \(source) \(program) --pass-through \(target); else /bin/cat; fi | /bin/sh -c \(shellWord(configured))"
        } else {
            command = "if [ -x \(program) ]; then \(source) exec \(program) \(target); else exec /bin/cat >/dev/null; fi"
            if prior == nil { line["stack_with_default"] = true }
        }
        guard current != command else { return }
        line["command"] = command
        settings["statusLine"] = line
        let next = try encode(settings)
        let originalData = try original.map { value throws(AccountFailure) in try encode(value) }
        let saved = try JSONEncoder().encode(Receipt(command: command, previousCommand: prior == nil ? nil : current, original: originalData), subject: receipt.lastPathComponent)
        try saved.writeAtomically(to: receipt, permissions: .ownerReadWrite)
        try replace(before, with: next)
    }

    func restore() throws(AccountFailure) {
        guard let old = try savedReceipt() else { return }
        let before = try file.contents()
        var settings = try fields(in: before)
        if var line = settings["statusLine"] as? [String: Any], old.owns(line["command"] as? String) {
            let original = try old.original.map { bytes throws(AccountFailure) in try decode(bytes) }
            let options = original as? [String: Any] ?? [:]
            line["command"] = options["command"]
            if (options["command"] as? String)?.isEmpty != false, line["stack_with_default"] as? Bool == true {
                line["stack_with_default"] = options["stack_with_default"]
            }
            settings["statusLine"] = line.isEmpty ? original : line
            try replace(before, with: encode(settings))
        }
        try receipt.remove()
    }

    private func savedReceipt() throws(AccountFailure) -> Receipt? {
        try receipt.contents().map { data throws(AccountFailure) in try JSONDecoder().decode(Receipt.self, from: data, subject: receipt.lastPathComponent) }
    }

    // --- [TRANSFER]

    private func replace(_ expected: Data?, with replacement: Data) throws(AccountFailure) {
        try createPrivateDirectory(file.deletingLastPathComponent())
        guard try file.contents() == expected else { throw refused(.changed(nil)) }
        let target = FilePath(file.path(percentEncoded: false))
        let temporary = file.deletingLastPathComponent().appending(path: ".relay-settings-\(UUID().uuidString).json")
        let staged = FilePath(temporary.path(percentEncoded: false))
        let mode = try permissions(of: target, present: expected != nil)
        try replacement.writeAtomically(to: temporary, permissions: mode)
        var preserve = false
        defer { if !preserve { try? temporary.remove() } }

        do throws(Errno) {
            try staged.rename(to: target, options: expected == nil ? .exclusive : .swap)
        } catch {
            if error == .fileExists || error == .noSuchFileOrDirectory { throw refused(.changed(nil)) }
            throw AccountFailure(subject: file.lastPathComponent, reason: .filesystem(error))
        }
        guard expected != nil else { return }
        preserve = true
        if case .success(let previous) = Result(catching: { try temporary.contents() }), previous == expected, (try? permissions(of: staged, present: true)) == mode {
            preserve = false
            return
        }
        if (try? file.contents()) == replacement, (try? staged.rename(to: target, options: .swap)) != nil, (try? temporary.contents()) == replacement {
            preserve = false
        }
        throw refused(.changed(preserve ? temporary : nil))
    }

    private func permissions(of path: FilePath, present: Bool) throws(AccountFailure) -> FilePermissions {
        guard present else { return .ownerReadWrite }
        do { return try path.stat().permissions } catch { throw AccountFailure(subject: file.lastPathComponent, reason: .filesystem(error)) }
    }

    // --- [SETTINGS_FIELDS]

    private func fields(in data: Data?) throws(AccountFailure) -> [String: Any] {
        guard let data else { return [:] }
        guard let object = try decode(data) as? [String: Any] else { throw refused(.invalidDocument) }
        return object
    }

    private func decode(_ data: Data) throws(AccountFailure) -> Any {
        do { return try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) } catch {
            throw AccountFailure(subject: file.lastPathComponent, reason: .unreadable(error))
        }
    }

    private func encode(_ value: Any) throws(AccountFailure) -> Data {
        do { return try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) } catch {
            throw AccountFailure(subject: file.lastPathComponent, reason: .unreadable(error))
        }
    }

    private func refused(_ reason: AntigravitySettingsFailure) -> AccountFailure {
        AccountFailure(subject: file.lastPathComponent, reason: .antigravitySettings(reason))
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

nonisolated enum AntigravitySettingsFailure: LocalizedError {
    case disabled
    case changed(URL?)
    case helperMissing
    case invalidDocument
    case invalidStatusLine

    var errorDescription: String? {
        switch self {
            case .disabled: "The Antigravity CLI status line is disabled in its settings."
            case .changed(nil): "Antigravity CLI settings changed during setup. Try again."
            case .changed(let backup?): "Antigravity CLI settings changed during setup. The displaced settings are saved at \(backup.path(percentEncoded: false))."
            case .helperMissing: "Relay’s Antigravity capture helper is missing."
            case .invalidDocument: "Antigravity CLI settings must be a JSON object."
            case .invalidStatusLine: "Antigravity CLI status line settings are unreadable."
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private nonisolated func createPrivateDirectory(_ url: URL) throws(AccountFailure) {
    do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: Int(FilePermissions.ownerReadWriteExecute.rawValue)]) } catch {
        throw AccountFailure(subject: url.lastPathComponent, reason: .filesystem(error))
    }
}

private nonisolated func shellWord(_ value: String) -> String { "'\(value.replacing("'", with: "'\\''"))'" }
