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
    package private(set) var boundedExitTimeout: Duration?
    private var payload: (plist: Data, executable: FilePath)?

    package var status: SMAppService.Status { kind.service.status }

    // --- [DECLARATIONS]

    package static let mainApp = Self(kind: .mainApp, label: AppIdentity.current.identifier)

    package static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier) }

    package static func declared() throws(DomainError<ApplicationReason>) -> [Self] {
        let bundle = Bundle.main.bundleURL
        let folders: [(name: String, kind: (String) -> Kind)] = [("LaunchAgents", Kind.agent(plistName:)), ("LaunchDaemons", Kind.daemon(plistName:))]
        return try folders.map { folder throws(DomainError<ApplicationReason>) -> [Self] in
            let directory = bundle.appending(components: "Contents", "Library", folder.name, directoryHint: .isDirectory)
            let files: [URL] = try DomainError<ApplicationReason>.catching(subject: directory.path(percentEncoded: false)) {
                try directory.ifPresent { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) } ?? []
            }
            let plists: [URL] = files.filter { file in UTType(filenameExtension: file.pathExtension) == .propertyList }.sorted { first, second in first.lastPathComponent < second.lastPathComponent }
            return try plists.map { file throws(DomainError<ApplicationReason>) -> Self in
                let path = file.path(percentEncoded: false)
                let data = try DomainError<ApplicationReason>.catching(subject: path) { try Data(contentsOf: file) }
                let plist = try LaunchdPlist(data: data, subject: path)
                let executable: FilePath =
                    switch plist.resolveExecutable(in: bundle) {
                    case let executable?: executable
                    case nil: throw .init(subject: path, reason: .noExecutable)
                    }
                let timeout: Duration? =
                    switch plist.exitTimeOut {
                    case .bounded(let duration): duration
                    case .systemDefined, .infinite, nil: nil
                    }
                return Self(kind: folder.kind(file.lastPathComponent), label: plist.label, boundedExitTimeout: timeout, payload: (data, executable))
            }
        }.flatMap(\.self)
    }

    // --- [REGISTRATION]

    private static let logger = Logger(label: String(reflecting: Self.self))

    package func register() async throws(DomainError<ApplicationReason>) {
        let (service, identity, key) = (kind.service, AppIdentity.current, ConfigKey("launchd.registered.\(label)"))
        let fingerprint: Data? = try payload.map { payload throws(DomainError<ApplicationReason>) in
            try DomainError<ApplicationReason>.catching(subject: payload.executable.string) {
                try payload.plist + (CodeSignature.of(payload.executable.url.canonical().filePath)?.uniqueHash ?? Data())
            }
        }
        let (replaced, installed): (Self?, SMAppService?) =
            switch service.status {
            case .enabled where fingerprint == identity.settings.bytes(forKey: key).map({ bytes in Data(bytes) }), .requiresApproval: (nil, nil)
            case .enabled: (self, service)
            case .notRegistered, .notFound: (nil, service)
            @unknown default: throw .init(subject: label, reason: Self.refusal(service.status))
            }
        try await replaced?.unregister()
        try DomainError<ApplicationReason>.catching(subject: label, as: { failure in Self.refusal(service.status, failure) }) { () throws -> Void in try installed?.register() }
        let recorded: Data? =
            switch installed?.status {
            case nil: nil
            case .enabled: fingerprint
            case let status?: throw .init(subject: label, reason: Self.refusal(status))
            }
        _ = recorded.map { recorded in identity.store(recorded, forKey: key) }
    }

    package func unregister() async throws(DomainError<ApplicationReason>) {
        let service = kind.service
        Self.logger.info("Unregistering launchd service", metadata: ["label": .string(label)])
        try await DomainError<ApplicationReason>.catching(subject: label, as: { failure in Self.refusal(service.status, failure) }) { try await service.unregister() }
    }

    private static func refusal(_ status: SMAppService.Status, _ failure: (any Error)? = nil) -> ApplicationReason {
        let underlying = failure.map { failure in failure as NSError }
        return status == .requiresApproval ? .requiresApproval(underlying) : .registrationStatus(status, underlying: underlying)
    }
}
