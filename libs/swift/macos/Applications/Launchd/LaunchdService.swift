internal import Configuration
package import Errors
internal import Files
package import Foundation
internal import Logging
package import ServiceManagement
internal import System
internal import Trust
internal import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

package struct LaunchdService: Sendable {
    package enum Kind: Equatable, Hashable, Sendable {
        case mainApp
        case loginItem(identifier: String)
        case agent(plistName: String)
        case daemon(plistName: String)

        fileprivate func appService() -> SMAppService {
            switch self {
            case .mainApp: SMAppService.mainApp
            case .loginItem(let identifier): SMAppService.loginItem(identifier: identifier)
            case .agent(let plistName): SMAppService.agent(plistName: plistName)
            case .daemon(let plistName): SMAppService.daemon(plistName: plistName)
            }
        }
    }

    private enum PropertyListKind: CaseIterable, Sendable {
        case agent
        case daemon

        var folder: String {
            switch self {
            case .agent: "LaunchAgents"
            case .daemon: "LaunchDaemons"
            }
        }

        func serviceKind(plistName: String) -> Kind {
            switch self {
            case .agent: .agent(plistName: plistName)
            case .daemon: .daemon(plistName: plistName)
            }
        }
    }

    private struct PlistPayload: Sendable {
        let data: Data
        let executable: FilePath
    }

    private static let logger = Logger(label: String(reflecting: Self.self))

    package let kind: Kind
    package let label: String
    package let boundedExitTimeout: Duration?
    private let payload: PlistPayload?

    package var status: SMAppService.Status { kind.appService().status }

    private init(kind: Kind, label: String, boundedExitTimeout: Duration? = nil, payload: PlistPayload? = nil) {
        self.kind = kind
        self.label = label
        self.boundedExitTimeout = boundedExitTimeout
        self.payload = payload
    }

    private init(_ plistURL: URL, in bundle: URL, kind: PropertyListKind) throws(DomainError<ApplicationReason>) {
        let path = plistURL.path(percentEncoded: false)
        let data = try DomainError<ApplicationReason>.catching(subject: path) { try Data(contentsOf: plistURL) }
        let parsed = try LaunchdPlist(data: data, subject: path)
        guard let executable = parsed.resolveExecutable(in: bundle) else { throw .init(subject: path, reason: .noExecutable) }
        let timeout: Duration? =
            switch parsed.exitTimeOut {
            case .bounded(let duration): duration
            case .systemDefined, .infinite, nil: nil
            }
        self.init(kind: kind.serviceKind(plistName: plistURL.lastPathComponent), label: parsed.label, boundedExitTimeout: timeout, payload: PlistPayload(data: data, executable: executable))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchdService {
    package static func mainApp(in bundle: Bundle = .main) -> Self { Self(kind: .mainApp, label: bundle.bundleIdentifier ?? bundle.bundleURL.lastPathComponent) }

    package static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier) }

    package static func declared(in bundle: Bundle = .main) throws(DomainError<ApplicationReason>) -> [Self] {
        let bundleURL = bundle.bundleURL
        let perKind: [[Self]] = try PropertyListKind.allCases.map { kind throws(DomainError<ApplicationReason>) -> [Self] in
            let folder = bundleURL.appending(components: "Contents", "Library", kind.folder, directoryHint: .isDirectory)
            let files: [URL] = try DomainError<ApplicationReason>.catching(subject: folder.path(percentEncoded: false)) {
                try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? []
            }
            let plists: [URL] = files.filter { file in UTType(filenameExtension: file.pathExtension) == .propertyList }.sorted { first, second in first.lastPathComponent < second.lastPathComponent }
            return try plists.map { file throws(DomainError<ApplicationReason>) in try Self(file, in: bundleURL, kind: kind) }
        }
        return perKind.flatMap(\.self)
    }

    package func register() async throws(DomainError<ApplicationReason>) {
        let service = kind.appService()
        let initial = service.status
        switch initial {
        case .requiresApproval: throw registrationError(status: initial)
        case .notRegistered, .notFound, .enabled: break
        @unknown default: throw registrationError(status: initial)
        }
        let fingerprint: (plistKey: ConfigKey, programKey: ConfigKey, plistData: Data, cdHash: Data?)? = try payload.map { payload throws(DomainError<ApplicationReason>) in
            let installed = try DomainError<ApplicationReason>.catching(subject: payload.executable.string) { try payload.executable.url.canonical().filePath }
            let cdHash = try DomainError<ApplicationReason>.catching(subject: label) { try CodeSignature(at: installed)?.uniqueHash }
            return (plistKey: ConfigKey("agents.registered.\(label).plist"), programKey: ConfigKey("agents.registered.\(label).program"), plistData: payload.data, cdHash: cdHash)
        }
        let identity = AppIdentity.current
        if initial == .enabled {
            let needsReload: Bool =
                fingerprint.map { fingerprint in
                    let storedPlist: Data? = identity.settings.bytes(forKey: fingerprint.plistKey).map { Data($0) }
                    let storedProgram: Data? = identity.settings.bytes(forKey: fingerprint.programKey).map { Data($0) }
                    let rewritten = storedPlist != fingerprint.plistData
                    let replaced = fingerprint.cdHash.map { hash in storedProgram != hash } ?? true
                    return rewritten || replaced
                } ?? false
            guard needsReload else { return }
        }
        do {
            if initial == .enabled {
                Self.logger.info("Re-registering launchd service", metadata: ["label": .string(label)])
                try await service.unregister()
            }
            try service.register()
        } catch { throw registrationError(status: service.status, underlying: error as NSError) }
        let current = service.status
        if let fingerprint, current == .enabled || current == .requiresApproval {
            identity.store(fingerprint.plistData, forKey: fingerprint.plistKey)
            identity.store(fingerprint.cdHash, forKey: fingerprint.programKey)
        }
        guard current == .enabled else { throw registrationError(status: current) }
    }

    package func unregister() async throws(DomainError<ApplicationReason>) {
        let service = kind.appService()
        do { try await service.unregister() } catch { throw registrationError(status: service.status, underlying: error as NSError) }
    }

    package static func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    private func registrationError(status: SMAppService.Status, underlying: NSError? = nil) -> DomainError<ApplicationReason> {
        DomainError<ApplicationReason>(subject: label, reason: status == .requiresApproval ? .requiresApproval(underlying) : .registrationStatus(status, underlying: underlying))
    }
}
