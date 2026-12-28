public import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import CryptoKit
internal import Encoding
internal import Files
public import Foundation
public import ServiceManagement
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct LaunchdService: Sendable {
    @CaseDescription public enum Kind: Hashable, Sendable {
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

    private static let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
    private static let locks = AsyncLock(keyedBy: Kind.self)

    public let kind: Kind
    public let label: String
    private let declaration: (file: URL, plist: LaunchdPlist, executable: FilePath)?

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
                case nil: throw HostingError.noExecutable(file)
                }
            }
        }
        return found.flatMap(\.self)
    }

    public var status: SMAppService.Status { kind.service.status }

    private var fingerprintKey: String { "launchd.registered.\(label)" }

    var shutdownLimit: Duration? { declaration?.plist.exitTimeout.flatMap { limit in startsCurrentProcess ? limit : nil } }

    var startsCurrentProcess: Bool {
        switch (kind, declaration) {
        case (.mainApp, _): true
        case (_, let declared?): declared.executable.url.resolvingSymlinksInPath().standardizedFileURL == Self.executable
        case (_, nil): false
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
        try await Self.locks.withLock(for: kind) { () async throws(HostingError) in try await withTaskCancellationShield { () async throws(HostingError) in try await register(kind.service) } }
    }

    public func unregister() async throws(HostingError) {
        try await Self.locks.withLock(for: kind) { () async throws(HostingError) in try await withTaskCancellationShield { () async throws(HostingError) in try await unregister(kind.service) } }
    }

    private func register(_ service: SMAppService) async throws(HostingError) -> Registration {
        let initial = service.status
        let defaults = UserDefaults.standard
        let fingerprint: Data? =
            switch initial {
            case .requiresApproval: nil
            case .enabled, .notRegistered, .notFound:
                switch declaration {
                case let declared?:
                    try await HostingError.catching(at: declared.file) {
                        let executable = try declared.executable.url.canonical()
                        let code = try await CodeSignature(of: executable.filePath)?.uniqueHash ?? Data(SHA256.hash(data: Data(contentsOf: executable, options: .mappedIfSafe)))
                        return try PropertyListEncoder().encode([Data(contentsOf: declared.file), code])
                    }
                case nil: nil
                }
            @unknown default: throw refusal(initial)
            }
        let result: Registration =
            switch initial {
            case .requiresApproval: .awaitingApproval
            case .enabled where fingerprint == nil || fingerprint == defaults.data(forKey: fingerprintKey): .unchanged
            case .enabled, .notRegistered, .notFound: try await reconcileRegistration(of: service, replacing: initial == .enabled)
            @unknown default: throw refusal(initial)
            }
        switch (result, fingerprint) {
        case (.registered, let data?), (.requestedApproval, let data?): defaults.set(data, forKey: fingerprintKey)
        default: break
        }
        return result
    }

    private func unregister(_ service: SMAppService) async throws(HostingError) {
        do { try await service.unregister() } catch {
            let status = service.status
            switch (error as NSError).code {
            case kSMErrorJobNotFound where (error as NSError).domain == SMAppServiceErrorDomain && (status == .notRegistered || status == .notFound): break
            default: throw refusal(status, error)
            }
        }
        UserDefaults.standard.removeObject(forKey: fingerprintKey)
    }

    static func requirePermanentPlace(of bundle: URL) throws(HostingError) {
        let isTemporary: Bool =
            try bundle.pathComponents.contains("AppTranslocation") ? true : HostingError.catching(at: bundle) { try bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true }
        switch isTemporary {
        case true: throw .temporaryPlace(bundle)
        case false: ()
        }
    }

    private func reconcileRegistration(of service: SMAppService, replacing: Bool) async throws(HostingError) -> Registration {
        try Self.requirePermanentPlace(of: Bundle.main.bundleURL)
        switch replacing {
        case true: try await unregister(service)
        case false: break
        }
        let attempted = Result(catching: service.register)
        return switch (attempted, service.status) {
        case (.success, .enabled): .registered
        case (.success, .requiresApproval): .requestedApproval
        case (.failure(let error), .requiresApproval) where (error as NSError).domain == SMAppServiceErrorDomain && (error as NSError).code == kSMErrorLaunchDeniedByUser: .requestedApproval
        case (.failure(let error), let status): throw refusal(status, error)
        case (.success, let status): throw refusal(status)
        }
    }

    private func refusal(_ status: SMAppService.Status, _ failure: (any Error)? = nil) -> HostingError {
        switch status {
        case .requiresApproval: .requiresApproval(kind, failure)
        case .notRegistered, .enabled, .notFound: .registrationStatus(kind, status, underlying: failure)
        @unknown default: .registrationStatus(kind, status, underlying: failure)
        }
    }
}
