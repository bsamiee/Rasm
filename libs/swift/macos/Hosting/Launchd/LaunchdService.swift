public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CryptoKit
internal import Encoding
internal import Files
public import Foundation
internal import Logging
public import ServiceManagement
internal import System
internal import Applications
internal import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

public struct LaunchdService: Sendable {
    // --- [IDENTITY]

    public enum Kind: Hashable, Sendable {
        case mainApp
        case loginItem(identifier: String)
        case agent(plistName: String)
        case daemon(plistName: String)

        var service: SMAppService {
            switch self {
            case .mainApp: .mainApp
            case .loginItem(let identifier): .loginItem(identifier: identifier)
            case .agent(let plistName): .agent(plistName: plistName)
            case .daemon(let plistName): .daemon(plistName: plistName)
            }
        }
    }

    public let kind: Kind
    public let label: String
    let declaration: (file: URL, plist: LaunchdPlist, executable: FilePath)?

    public var status: SMAppService.Status { kind.service.status }

    @MainActor public static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    var boundedExitTimeout: Duration? {
        switch declaration?.plist.exitTimeOut {
        case .bounded(let duration): duration
        case .systemDefined, .infinite, nil: nil
        }
    }

    @MainActor public func statuses(whenActivating application: NSApplication = .shared) -> some AsyncSequence<SMAppService.Status, Never> {
        let (stream, updates) = AsyncStream.makeStream(of: SMAppService.Status.self, bufferingPolicy: .bufferingNewest(1))
        let center = NotificationCenter.default
        let token = center.addObserver(of: application, for: .didBecomeActive) { _ in _ = updates.yield(status) }
        updates.onTermination = { _ in center.removeObserver(token) }
        updates.yield(status)
        return stream.removeDuplicates()
    }

    // --- [DECLARATIONS]

    public static let mainApp = Self(kind: .mainApp, label: AppIdentity.current.identifier, declaration: nil)

    public static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier, declaration: nil) }

    public static func declared() throws -> [Self] {
        let root = Bundle.main.bundleURL
        let folders: [(name: String, kind: (String) -> Kind)] = [("LaunchAgents", Kind.agent(plistName:)), ("LaunchDaemons", Kind.daemon(plistName:))]
        return try folders.map { folder in
            let directory = root.appending(components: "Contents", "Library", folder.name, directoryHint: .isDirectory)
            let files =
                try directory.ifPresent {
                    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentTypeKey]).filter { file in
                        try file.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .propertyList) == true
                    }.sorted { first, second in first.lastPathComponent < second.lastPathComponent }
                } ?? []
            return try files.map { file throws(DomainError<ApplicationReason>) -> Self in
                let plist = try LaunchdPlist(contentsOf: file)
                return switch plist.resolveExecutable(in: root) {
                case let executable?: Self(kind: folder.kind(file.lastPathComponent), label: plist.label, declaration: (file, plist, executable))
                case nil: throw .init(file: file, reason: .noExecutable)
                }
            }
        }.flatMap(\.self)
    }

    // --- [REGISTRATION]

    public enum Registration: Equatable, Sendable {
        case unchanged
        case registered
        case awaitingApproval
        case requestedApproval
    }

    private static let logger = Logger(label: String(reflecting: Self.self))
    private static let turns = TurnQueue<Kind>()

    @discardableResult public func register() async throws -> Registration { try await Self.turns.perform(for: kind, cancellation: .shield) { try await register(kind.service) } }

    public func unregister() async throws { try await Self.turns.perform(for: kind, cancellation: .shield) { try await unregister(kind.service) } }

    private func register(_ service: SMAppService) async throws(DomainError<ApplicationReason>) -> Registration {
        let initial = service.status
        let key = "launchd.registered.\(label)"
        let defaults = UserDefaults.standard
        let fingerprint: Data? =
            switch initial {
            case .requiresApproval: nil
            case .enabled, .notRegistered, .notFound:
                try DomainError<ApplicationReason>.catching(subject: label) {
                    try declaration.map { declared in
                        let executable = try declared.executable.url.canonical()
                        let code = try CodeSignature.of(executable.filePath)?.uniqueHash ?? Data(SHA256.hash(data: Data(contentsOf: executable, options: .mappedIfSafe)))
                        return try PropertyListEncoder().encode([Data(contentsOf: declared.file), code])
                    }
                }
            @unknown default: throw .init(subject: label, reason: Self.refusal(initial))
            }
        let stored = defaults.data(forKey: key)
        let result: Registration =
            switch initial {
            case .requiresApproval: .awaitingApproval
            case .enabled where fingerprint == nil || fingerprint == stored: .unchanged
            case .enabled, .notRegistered, .notFound: try await reconcileRegistration(of: service, replacing: initial == .enabled)
            @unknown default: throw .init(subject: label, reason: Self.refusal(initial))
            }
        _ = [.registered, .requestedApproval].contains(result) ? fingerprint.map { defaults.set($0, forKey: key) } : nil
        return result
    }

    private func unregister(_ service: SMAppService) async throws(DomainError<ApplicationReason>) {
        Self.logger.info("Unregistering launchd service", metadata: ["label": .string(label)])
        try await DomainError<ApplicationReason>.catching(subject: label, as: { failure in Self.refusal(service.status, failure) }) { try await service.unregister() }
    }

    private func reconcileRegistration(of service: SMAppService, replacing: Bool) async throws(DomainError<ApplicationReason>) -> Registration {
        switch replacing ? service : nil {
        case let previous?: try await unregister(previous)
        case nil: break
        }
        let attempted = Result(catching: service.register)
        return switch (attempted, service.status) {
        case (.success, .enabled): .registered
        case (_, .requiresApproval): .requestedApproval
        case (.failure(let error), let status): throw .init(subject: label, reason: Self.refusal(status, error))
        case (.success, let status): throw .init(subject: label, reason: Self.refusal(status))
        }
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
