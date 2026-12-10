import Applications
import Configuration
import Files
package import Foundation
import Logging
import ServiceManagement
import System
import Trust
import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

package struct LaunchdService: Sendable {
    private enum Kind: CaseIterable, Sendable {
        case agent
        case daemon

        var folder: String {
            switch self {
                case .agent: "LaunchAgents"
                case .daemon: "LaunchDaemons"
            }
        }

        func appService(plistName: String) -> SMAppService {
            switch self {
                case .agent: SMAppService.agent(plistName: plistName)
                case .daemon: SMAppService.daemon(plistName: plistName)
            }
        }
    }

    private static let logger = Logger(label: String(reflecting: Self.self))

    package let boundedExitTimeout: Duration?
    private let kind: Kind
    private let plistURL: URL
    private let plistData: Data
    private let label: String
    private let executable: FilePath

    private init(_ plistURL: URL, in bundle: URL, kind: Kind) throws(LaunchdError) {
        let path = plistURL.path(percentEncoded: false)
        let data = try Result { try Data(contentsOf: plistURL) }
            .mapError { error in LaunchdError(subject: path, reason: .foundation(error as NSError)) }
            .get()
        let parsed = try LaunchdPlist(data: data, subject: path)
        guard let executable = parsed.resolveExecutable(in: bundle) else {
            throw LaunchdError(subject: path, reason: .noExecutable)
        }
        self.kind = kind
        self.plistURL = plistURL
        plistData = data
        label = parsed.label
        self.executable = executable
        boundedExitTimeout =
            switch parsed.exitTimeOut {
                case .bounded(let duration): duration
                case .systemDefined, .infinite, nil: nil
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchdService {
    package static func declared() throws(LaunchdError) -> [Self] {
        let bundle = Bundle.main.bundleURL
        let perKind: [[Self]] = try Kind.allCases.map { kind throws(LaunchdError) -> [Self] in
            let folder = bundle.appending(components: "Contents", "Library", kind.folder, directoryHint: .isDirectory)
            let files: [URL] = try Result {
                try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? []
            }
            .mapError { error in LaunchdError(subject: folder.path(percentEncoded: false), reason: .foundation(error as NSError)) }
            .get()
            let plists: [URL] =
                files
                .filter { file in UTType(filenameExtension: file.pathExtension) == .propertyList }
                .sorted { first, second in first.lastPathComponent < second.lastPathComponent }
            return try plists.map { file throws(LaunchdError) in try Self(file, in: bundle, kind: kind) }
        }
        return perKind.flatMap(\.self)
    }

    package func register() async throws(LaunchdError) {
        let service = kind.appService(plistName: plistURL.lastPathComponent)
        guard service.status != .requiresApproval else { throw registrationError(status: .requiresApproval) }
        let installed = try Result { () throws(Errno) in try executable.url.canonical().filePath }
            .mapError { error in LaunchdError(subject: executable.string, reason: .system(error)) }
            .get()
        let cdHash = try Result { () throws(TrustError) in try CodeSignature(at: installed)?.uniqueHash }
            .mapError { error in LaunchdError(subject: label, reason: .trust(error)) }
            .get()
        let defaults = UserDefaults.standard
        let keys = (plist: ConfigKey("agents.registered.\(label).plist"), program: ConfigKey("agents.registered.\(label).program"))
        let rewritten = defaults.data(forKey: keys.plist.description) != plistData
        let replaced = defaults.data(forKey: keys.program.description) != cdHash
        let initial = service.status
        switch initial {
            case .enabled where !rewritten && !replaced: return
            case .notRegistered, .notFound, .enabled: break
            case .requiresApproval: throw registrationError(status: initial)
            @unknown default: throw registrationError(status: initial)
        }
        do {
            if initial == .enabled {
                Self.logger.info("Re-registering launchd service", metadata: ["label": .string(label)])
                try await service.unregister()
            }
            try service.register()
        } catch {
            throw registrationError(status: service.status, underlying: error as NSError)
        }
        let current = service.status
        if current == .enabled || current == .requiresApproval {
            let identity = AppIdentity.current
            identity.store(plistData, forKey: keys.plist)
            identity.store(cdHash, forKey: keys.program)
        }
        guard current == .enabled else { throw registrationError(status: current) }
    }

    package static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func registrationError(status: SMAppService.Status, underlying: NSError? = nil) -> LaunchdError {
        LaunchdError(subject: label, reason: status == .requiresApproval ? .requiresApproval(underlying) : .registrationStatus(status, underlying: underlying))
    }
}
