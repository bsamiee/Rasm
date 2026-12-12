internal import CasePathsCore
internal import Configuration
package import Errors
internal import Files
package import Foundation
internal import Logging
package import ServiceManagement
package import System
internal import Trust
internal import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

package struct LaunchdService: Sendable {
    // --- [IDENTITY]

    package enum Kind: Hashable, Sendable {
        case mainApp
        case loginItem(identifier: String)
        case agent(plistName: String)
        case daemon(plistName: String)

        fileprivate var service: SMAppService {
            switch self {
            case .mainApp: .mainApp
            case .loginItem(let identifier): .loginItem(identifier: identifier)
            case .agent(let plistName): .agent(plistName: plistName)
            case .daemon(let plistName): .daemon(plistName: plistName)
            }
        }
    }

    package let kind: Kind
    package let label: String
    package let declaration: (file: URL, plist: LaunchdPlist, executable: FilePath)?

    package var status: SMAppService.Status { kind.service.status }
    package var boundedExitTimeout: Duration? { declaration?.plist.exitTimeOut?.bounded }

    // --- [DECLARATIONS]

    package static let mainApp = Self(kind: .mainApp, label: AppIdentity.current.identifier, declaration: nil)

    package static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier, declaration: nil) }

    package static func declared(in bundle: Bundle = .main) throws(DomainError<ApplicationReason>) -> [Self] {
        let root = bundle.bundleURL
        let folders: [(name: String, kind: (String) -> Kind)] = [("LaunchAgents", Kind.agent(plistName:)), ("LaunchDaemons", Kind.daemon(plistName:))]
        return try folders.map { folder throws(DomainError<ApplicationReason>) -> [Self] in
            try root.appending(components: "Contents", "Library", folder.name, directoryHint: .isDirectory).entries(conformingTo: .propertyList).map {
                file throws(DomainError<ApplicationReason>) -> Self in
                let plist = try LaunchdPlist(contentsOf: file)
                return switch plist.resolveExecutable(in: root) {
                case let executable?: Self(kind: folder.kind(file.lastPathComponent), label: plist.label, declaration: (file, plist, executable))
                case nil: throw .init(file: file, reason: .noExecutable)
                }
            }
        }.flatMap(\.self)
    }

    // --- [REGISTRATION]

    private static let logger = Logger(label: String(reflecting: Self.self))

    package func register() async throws(DomainError<ApplicationReason>) {
        let (service, identity, key) = (kind.service, AppIdentity.current, ConfigKey("launchd.registered.\(label)"))
        let initial = service.status
        let fingerprint: Data? = try DomainError<ApplicationReason>.catching(subject: label) {
            try declaration.map { declared in try Data(contentsOf: declared.file) + (CodeSignature.of(declared.executable.url.canonical().filePath)?.uniqueHash ?? Data()) }
        }
        let installing: (service: SMAppService, replacing: Self?)? =
            switch initial {
            case .enabled where fingerprint == identity.settings.bytes(forKey: key).map({ bytes in Data(bytes) }), .requiresApproval: nil
            case .enabled: (service, self)
            case .notRegistered, .notFound: (service, nil)
            @unknown default: throw .init(subject: label, reason: Self.refusal(initial))
            }
        try await installing?.replacing?.unregister()
        try DomainError<ApplicationReason>.catching(subject: label, as: { failure in Self.refusal(service.status, failure) }) { () throws -> Void in try installing?.service.register() }
        let settled = installing?.service.status
        let (recorded, refused): (Data?, SMAppService.Status?) =
            switch settled {
            case nil: (nil, nil)
            case .enabled: (fingerprint, nil)
            case .requiresApproval: (fingerprint, settled)
            case .notRegistered, .notFound: (nil, settled)
            @unknown default: (nil, settled)
            }
        _ = recorded.map { recorded in identity.store(recorded, forKey: key) }
        _ = try refused.map { status throws(DomainError<ApplicationReason>) in throw .init(subject: label, reason: Self.refusal(status)) }
    }

    package func unregister() async throws(DomainError<ApplicationReason>) {
        let service = kind.service
        Self.logger.info("Unregistering launchd service", metadata: ["label": .string(label)])
        try await DomainError<ApplicationReason>.catching(subject: label, as: { failure in Self.refusal(service.status, failure) }) { try await service.unregister() }
    }

    private static func refusal(_ status: SMAppService.Status, _ failure: (any Error)? = nil) -> ApplicationReason {
        let underlying = failure.map { failure in failure as NSError }
        return switch status {
        case .requiresApproval: .requiresApproval(underlying)
        case .notRegistered, .enabled, .notFound: .registrationStatus(status, underlying: underlying)
        @unknown default: .registrationStatus(status, underlying: underlying)
        }
    }
}
