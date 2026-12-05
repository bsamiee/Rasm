package import Applications
import CodeSigning
import Configuration
import Files
package import Foundation
import Logging
package import ServiceManagement
package import System
import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

package struct LaunchdService: Sendable {
    package enum Kind: CaseIterable, Equatable, Sendable {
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

        var domain: LaunchdDomain? {
            switch self {
                case .agent: .currentGUI
                case .daemon: nil
            }
        }
    }

    private static let logger = Logger(label: String(reflecting: Self.self))

    package let kind: Kind
    package let plistURL: URL
    package let plistData: Data
    package let plist: LaunchdPlist
    package let executable: FilePath?

    package var label: String { plist.label }
    package var status: SMAppService.Status { kind.appService(plistName: plistURL.lastPathComponent).status }

    package init(_ plistURL: URL, in bundle: URL, kind: Kind) throws(LaunchdFailure) {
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
        plist = parsed
        self.executable = executable
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchdService {
    package static func declared(in bundle: URL) throws(LaunchdFailure) -> [Self] {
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

    package func canonicalExecutable() throws(LaunchdFailure) -> FilePath? {
        guard let executable else { return nil }
        let url = URL(filePath: executable.string)
        do throws(Errno) {
            return try url.ifPresent { () throws(Errno) -> FilePath in try url.canonical().filePath }
        } catch {
            throw LaunchdFailure(subject: executable.string, reason: .system(error))
        }
    }

    package func register(identity: AppIdentity = .current) async throws(LaunchdFailure) {
        let keys = (plist: ConfigKey("agents.registered.\(label).plist"), program: ConfigKey("agents.registered.\(label).program"))
        let installed: FilePath? = try canonicalExecutable()
        let cdHash: Data?
        do throws(CodeSigningFailure) {
            cdHash = try installed.flatMap { path throws(CodeSigningFailure) -> Data? in try CodeSignature(at: path)?.uniqueHash }
        } catch {
            throw LaunchdFailure(subject: label, reason: .codeSigning(error))
        }
        let rewritten: Bool = identity.settings.bytes(forKey: keys.plist).map(Data.init) != plistData
        let replaced: Bool = identity.settings.bytes(forKey: keys.program).map(Data.init) != cdHash
        let service: SMAppService = kind.appService(plistName: plistURL.lastPathComponent)
        let keepRunning: Bool = (plist.keepAlive?.isActive ?? false) || !plist.socketNames.isEmpty || !plist.machServices.isEmpty || !plist.launchEvents.isEmpty
        let restartDomain: LaunchdDomain? = keepRunning ? kind.domain : nil
        let metadata: Logger.Metadata = ["label": .string(label)]
        let changed = await Result { () async throws in
            switch (service.status, rewritten, replaced, restartDomain) {
                case (.notRegistered, _, _, _), (.notFound, _, _, _):
                    try service.register()
                case (.enabled, true, _, _), (.enabled, false, true, nil):
                    Self.logger.info("service.reregister", metadata: metadata)
                    try await service.unregister()
                    try service.register()
                case (.enabled, false, true, let domain?):
                    Self.logger.info("service.kickstart", metadata: metadata)
                    _ = try domain.kickstart(label: label, kill: true)
                case (.enabled, false, false, _), (.requiresApproval, _, _, _):
                    break
                @unknown default:
                    break
            }
        }
        switch (service.status, changed) {
            case (.requiresApproval, _): throw LaunchdFailure(subject: label, reason: .requiresApproval)
            case (_, .failure(let error as LaunchdFailure)): throw error
            case (_, .failure(let error)): throw LaunchdFailure(subject: label, reason: .foundation(error as NSError))
            case (_, .success):
                identity.store(plistData, forKey: keys.plist)
                identity.store(cdHash, forKey: keys.program)
        }
    }

    package func unregister() async throws(LaunchdFailure) {
        do { try await kind.appService(plistName: plistURL.lastPathComponent).unregister() } catch {
            throw LaunchdFailure(subject: label, reason: .foundation(error as NSError))
        }
    }

    package static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
