public import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import CryptoKit
internal import Encoding
internal import Files
public import Foundation
internal import Logging
public import ServiceManagement
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct LaunchdService: Sendable {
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

    public enum Registration: Equatable, Sendable {
        case unchanged
        case registered
        case awaitingApproval
        case requestedApproval
    }

    public static let mainApp = Self(kind: .mainApp, label: AppIdentity.current.identifier, declaration: nil)

    private static let logger = Logger(label: String(reflecting: Self.self))
    private static let locks = AsyncLock(keyedBy: Kind.self)
    private static let fingerprintKeyPrefix = "launchd.registered."

    public let kind: Kind
    public let label: String
    let declaration: (file: URL, plist: LaunchdPlist, executable: FilePath)?

    public static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier, declaration: nil) }

    public static func declared() throws(HostingError) -> [Self] {
        let root = Bundle.main.bundleURL
        let folders: [(name: String, kind: (String) -> Kind)] = [("LaunchAgents", Kind.agent(plistName:)), ("LaunchDaemons", Kind.daemon(plistName:))]
        let found = try folders.map { folder throws(HostingError) in
            let directory = root.appending(components: "Contents", "Library", folder.name, directoryHint: .isDirectory)
            let files = try HostingError.catching(at: directory) {
                try directory.ifPresent {
                    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentTypeKey]).filter { file in
                        try file.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .propertyList) == true
                    }.sorted { first, second in first.lastPathComponent < second.lastPathComponent }
                } ?? []
            }
            return try files.map { file throws(HostingError) -> Self in
                let plist = try LaunchdPlist(contentsOf: file)
                return switch plist.resolveExecutable(in: root) {
                case let executable?: Self(kind: folder.kind(file.lastPathComponent), label: plist.label, declaration: (file, plist, executable))
                case nil: throw HostingError(.noExecutable(file))
                }
            }
        }
        return found.flatMap(\.self)
    }

    public var status: SMAppService.Status { kind.service.status }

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

    @MainActor public static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    @discardableResult public func register() async throws(HostingError) -> Registration {
        try await Self.locks.withLock(for: kind, cancelled: HostingError(.cancelled)) { () async throws(HostingError) in
            try await withTaskCancellationShield { () async throws(HostingError) in try await register(kind.service) }
        }
    }

    public func unregister() async throws(HostingError) {
        try await Self.locks.withLock(for: kind, cancelled: HostingError(.cancelled)) { () async throws(HostingError) in
            try await withTaskCancellationShield { () async throws(HostingError) in try await unregister(kind.service) }
        }
    }

    private func register(_ service: SMAppService) async throws(HostingError) -> Registration {
        let initial = service.status
        let key = "\(Self.fingerprintKeyPrefix)\(label)"
        let defaults = UserDefaults.standard
        let fingerprint: Data? =
            switch initial {
            case .requiresApproval: nil
            case .enabled, .notRegistered, .notFound:
                try declaration.map { declared throws(HostingError) in
                    try HostingError.catching(at: declared.file) {
                        let executable = try declared.executable.url.canonical()
                        let code = try CodeSignature.of(executable.filePath)?.uniqueHash ?? Data(SHA256.hash(data: Data(contentsOf: executable, options: .mappedIfSafe)))
                        return try PropertyListEncoder().encode([Data(contentsOf: declared.file), code])
                    }
                }
            @unknown default: throw HostingError(refusal(initial))
            }
        let stored = defaults.data(forKey: key)
        let result: Registration =
            switch initial {
            case .requiresApproval: .awaitingApproval
            case .enabled where fingerprint == nil || fingerprint == stored: .unchanged
            case .enabled, .notRegistered, .notFound: try await reconcileRegistration(of: service, replacing: initial == .enabled)
            @unknown default: throw HostingError(refusal(initial))
            }
        let persist: (() -> Void)? = ([.registered, .requestedApproval].contains(result) ? fingerprint : nil).map { fingerprint in { defaults.set(fingerprint, forKey: key) } }
        persist?()
        return result
    }

    private func unregister(_ service: SMAppService) async throws(HostingError) {
        Self.logger.info("Unregistering launchd service", metadata: ["label": .string(label)])
        try await HostingError.catching(as: { failure in refusal(service.status, failure) }, { try await service.unregister() })
    }

    private func reconcileRegistration(of service: SMAppService, replacing: Bool) async throws(HostingError) -> Registration {
        let removePrevious: (() async throws(HostingError) -> Void)? = replacing ? { () async throws(HostingError) in try await unregister(service) } : nil
        try await removePrevious?()
        let attempted = Result(catching: service.register)
        return switch (attempted, service.status) {
        case (.success, .enabled): .registered
        case (_, .requiresApproval): .requestedApproval
        case (.failure(let error), let status): throw HostingError(refusal(status, error))
        case (.success, let status): throw HostingError(refusal(status))
        }
    }

    private func refusal(_ status: SMAppService.Status, _ failure: (any Error)? = nil) -> HostingError.Reason {
        switch status {
        case .requiresApproval: .requiresApproval(kind, failure)
        case .notRegistered, .enabled, .notFound: .registrationStatus(kind, status, underlying: failure)
        @unknown default: .registrationStatus(kind, status, underlying: failure)
        }
    }
}
