public import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import Concurrency
internal import CryptoKit
internal import Encoding
internal import Files
public import Foundation
internal import Host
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

        fileprivate var service: SMAppService {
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

    struct Operations: Sendable {
        var bundle = Bundle.main.bundleURL
        var isReadOnly: @Sendable (URL) throws(any Error) -> Bool = { try $0.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true }
        var status: @Sendable (Kind) -> SMAppService.Status = { $0.service.status }
        var register: @Sendable (Kind) throws(any Error) -> Void = { try $0.service.register() }
        var unregister: @Sendable (Kind) async throws(any Error) -> Void = { try await $0.service.unregister() }

        var codeIdentity: @Sendable (URL) async throws(any Error) -> Data = { executable in
            let installed = try executable.canonical()
            return try await CodeSignature(of: installed.localPath)?.uniqueHash ?? Data(SHA256.hash(data: Data(contentsOf: installed, options: .mappedIfSafe)))
        }

        var stored: @Sendable (String) -> Data? = { key in UserDefaults.standard.data(forKey: key) }
        var save: @Sendable (Data?, String) -> Void = { fingerprint, key in UserDefaults.standard.set(fingerprint, forKey: key) }
    }

    private struct Declaration: Sendable {
        let file: URL
        let plist: LaunchdPlist
        let executable: FilePath

        func fingerprint(using operations: Operations) async throws(HostingError) -> Data {
            try await HostingError.catching(at: file) { try await PropertyListEncoder().encode([Data(contentsOf: file), operations.codeIdentity(executable.url)]) }
        }
    }

    public static let mainApp = Self(kind: .mainApp, label: AppIdentity.Configuration.bundle().identifier, declaration: nil)

    private static let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
    private static let locks = AsyncLock(keyedBy: Kind.self)

    public let kind: Kind
    public let label: String
    private let declaration: Declaration?

    public static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier, declaration: nil) }

    public static func declared() throws(HostingError) -> [Self] { try declared(in: Bundle.main.bundleURL) }

    static func declared(
        in root: URL, isPropertyList: (URL) throws(any Error) -> Bool = { try $0.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .propertyList) == true }
    ) throws(HostingError) -> [Self] {
        let folders: [(name: String, kind: (String) -> Kind)] = [("LaunchAgents", Kind.agent(plistName:)), ("LaunchDaemons", Kind.daemon(plistName:))]
        let jobs = try folders.map { folder throws(HostingError) in
            let directory = root.appending(components: "Contents", "Library", folder.name, directoryHint: .isDirectory)
            let files = try HostingError.catching(at: directory) {
                try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
            }
            return try files.sorted(using: KeyPathComparator(\URL.lastPathComponent, comparator: String.StandardComparator.lexical)).map { file throws(HostingError) -> Self? in
                let plist = try HostingError.catching(at: file) { () throws(any Error) -> Data? in
                    try FileError.ifPresent(file) { try isPropertyList(file) ? Data(contentsOf: file) : nil }.flatMap(\.self)
                }
                return try plist.map { data throws(HostingError) in
                    let job = try HostingError.catching(at: file) { try PropertyListDecoder().decode(LaunchdPlist.self, from: data) }
                    let executable = try HostingError.require(job.resolveExecutable(in: root), or: .noExecutable(file))
                    return Self(kind: folder.kind(file.lastPathComponent), label: job.label, declaration: Declaration(file: file, plist: job, executable: executable))
                }
            }.compactMap(\.self)
        }
        return jobs.flatMap(\.self)
    }

    // --- [OBSERVATION]

    public var status: SMAppService.Status { kind.service.status }

    var startsCurrentProcess: Bool { kind == .mainApp || declaration.map { declared in declared.executable.url.resolvingSymlinksInPath().standardizedFileURL == Self.executable } ?? false }
    var shutdownLimit: Duration? { startsCurrentProcess ? declaration?.plist.exitTimeout : nil }

    @MainActor public func statuses<Events: AsyncSequence<Void, Never> & Sendable>(
        whenActivating application: NSApplication = .shared, refreshingOn events: Events = AsyncStream<Void> { $0.finish() }
    ) -> some AsyncSequence<SMAppService.Status, Never> & Sendable {
        let activations = AsyncStream<Void>(
            { _ in }, bufferingPolicy: .bufferingNewest(1), observing: { observer in NotificationCenter.default.addObserver(of: application, for: .didBecomeActive, using: observer) })
        return merge(activations, events).readings { status }
    }

    // --- [REGISTRATION]

    private var fingerprintKey: String { "launchd.registered.\(label)" }

    @discardableResult public func register() async throws(HostingError) -> Registration { try await register(using: Operations()) }
    public func unregister() async throws(HostingError) { try await unregister(using: Operations()) }

    @MainActor public static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    func register(using operations: Operations) async throws(HostingError) -> Registration {
        try await changing { () async throws(HostingError) in
            let initial = operations.status(kind)
            switch initial {
            case .requiresApproval: return .awaitingApproval
            case .enabled:
                let current = try await declaration?.fingerprint(using: operations)
                let isCurrent = current == nil || current == operations.stored(fingerprintKey)
                return isCurrent ? .unchanged : try await replace(with: current, using: operations)
            case .notRegistered, .notFound:
                try Self.requirePermanentPlace(of: operations.bundle, isReadOnly: operations.isReadOnly)
                return try await install(declaration?.fingerprint(using: operations), using: operations)
            @unknown default: throw refusal(initial)
            }
        }
    }

    func unregister(using operations: Operations) async throws(HostingError) { try await changing { () async throws(HostingError) in try await remove(using: operations) } }

    static func requirePermanentPlace(of bundle: URL, isReadOnly: (URL) throws(any Error) -> Bool) throws(HostingError) {
        try HostingError.require(!bundle.pathComponents.contains("AppTranslocation"), .temporaryPlace(bundle))
        try HostingError.require(!HostingError.catching(at: bundle) { try isReadOnly(bundle) }, .temporaryPlace(bundle))
    }

    private func changing<Value>(_ mutation: () async throws(HostingError) -> Value) async throws(HostingError) -> Value {
        try await Self.locks.withLock(for: kind) { () async throws(HostingError) in try await withTaskCancellationShield(operation: mutation) }
    }

    private func replace(with fingerprint: Data?, using operations: Operations) async throws(HostingError) -> Registration {
        try Self.requirePermanentPlace(of: operations.bundle, isReadOnly: operations.isReadOnly)
        try await remove(using: operations)
        return try install(fingerprint, using: operations)
    }

    private func install(_ fingerprint: Data?, using operations: Operations) throws(HostingError) -> Registration {
        let attempt = Result(catching: { try operations.register(kind) })
        let result: Registration =
            switch (attempt, operations.status(kind)) {
            case (.success, .enabled): .registered
            case (.success, .requiresApproval): .requestedApproval
            case (.failure(let cause), .requiresApproval) where Self.matches(cause, kSMErrorLaunchDeniedByUser): .requestedApproval
            case (.failure(let cause), let status): throw refusal(status, cause)
            case (.success, let status): throw refusal(status)
            }
        operations.save(fingerprint, fingerprintKey)
        return result
    }

    private func remove(using operations: Operations) async throws(HostingError) {
        do { try await operations.unregister(kind) } catch {
            let status = operations.status(kind)
            try HostingError.require(Self.matches(error, kSMErrorJobNotFound) && (status == .notRegistered || status == .notFound), refusal(status, error))
        }
        operations.save(nil, fingerprintKey)
    }

    private func refusal(_ status: SMAppService.Status, _ failure: (any Error)? = nil) -> HostingError {
        status == .requiresApproval ? .requiresApproval(kind, failure) : .registrationStatus(kind, status, underlying: failure)
    }

    private static func matches(_ failure: any Error, _ code: Int) -> Bool {
        let error = failure as NSError
        return error.domain == SMAppServiceErrorDomain && error.code == code
    }
}
