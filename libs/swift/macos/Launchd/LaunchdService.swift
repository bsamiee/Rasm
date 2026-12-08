import Applications
import CodeSigning
import Configuration
import Files
package import Foundation
import Logging
import ServiceManagement
import System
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

    private init(_ plistURL: URL, in bundle: URL, kind: Kind) throws(LaunchdFailure) {
        let path = plistURL.path(percentEncoded: false)
        let data: Data
        do { data = try Data(contentsOf: plistURL) } catch { throw LaunchdFailure(subject: path, reason: .foundation(error as NSError)) }
        let parsed = try LaunchdPlist(data: data, subject: path)
        guard let executable = parsed.resolveExecutable(in: bundle) else {
            throw LaunchdFailure(subject: path, reason: .noExecutable)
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
    package static func declared() throws(LaunchdFailure) -> [Self] {
        let bundle = Bundle.main.bundleURL
        var services: [Self] = []
        for kind in Kind.allCases {
            let folder = bundle.appending(components: "Contents", "Library", kind.folder, directoryHint: .isDirectory)
            let files: [URL]
            do { files = try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? [] } catch {
                throw LaunchdFailure(subject: folder.path(percentEncoded: false), reason: .foundation(error as NSError))
            }
            let plists: [URL] =
                files
                .filter { file in UTType(filenameExtension: file.pathExtension) == .propertyList }
                .sorted { first, second in first.lastPathComponent < second.lastPathComponent }
            for file in plists {
                services.append(try Self(file, in: bundle, kind: kind))
            }
        }
        return services
    }

    package func register() async throws(LaunchdFailure) {
        let service = kind.appService(plistName: plistURL.lastPathComponent)
        guard service.status != .requiresApproval else { throw registrationFailure(status: .requiresApproval) }
        let installed: FilePath
        do throws(Errno) { installed = try executable.url.canonical().filePath } catch {
            throw LaunchdFailure(subject: executable.string, reason: .system(error))
        }
        let cdHash: Data?
        do throws(CodeSigningFailure) {
            cdHash = try CodeSignature(at: installed)?.uniqueHash
        } catch {
            throw LaunchdFailure(subject: label, reason: .codeSigning(error))
        }
        let defaults = UserDefaults.standard
        let keys = (plist: ConfigKey("agents.registered.\(label).plist"), program: ConfigKey("agents.registered.\(label).program"))
        let rewritten = defaults.data(forKey: keys.plist.description) != plistData
        let replaced = defaults.data(forKey: keys.program.description) != cdHash
        let initial = service.status
        switch initial {
            case .enabled where !rewritten && !replaced: return
            case .notRegistered, .notFound, .enabled: break
            case .requiresApproval: throw registrationFailure(status: initial)
            @unknown default: throw registrationFailure(status: initial)
        }
        do {
            if initial == .enabled {
                Self.logger.info("Re-registering launchd service", metadata: ["label": .string(label)])
                try await service.unregister()
            }
            try service.register()
        } catch {
            throw registrationFailure(status: service.status, underlying: error as NSError)
        }
        let current = service.status
        if current == .enabled || current == .requiresApproval {
            let identity = AppIdentity.current
            identity.store(plistData, forKey: keys.plist)
            identity.store(cdHash, forKey: keys.program)
        }
        guard current == .enabled else { throw registrationFailure(status: current) }
    }

    package static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func registrationFailure(status: SMAppService.Status, underlying: NSError? = nil) -> LaunchdFailure {
        LaunchdFailure(subject: label, reason: status == .requiresApproval ? .requiresApproval(underlying) : .registrationStatus(status, underlying: underlying))
    }
}
