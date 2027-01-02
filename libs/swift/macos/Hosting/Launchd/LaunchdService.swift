public import AppKit
internal import Applications
internal import AsyncAlgorithms
public import CasePaths
internal import Concurrency
internal import CryptoKit
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import Host
public import Observation
public import Privacy
internal import Processes
public import ServiceManagement
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct LaunchdService: Sendable {
    @CasePathable @CaseDescription public enum Kind: Hashable, Codable, Sendable {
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

    public enum Intent: Sendable {
        case request
        case enable
        case refresh
    }

    public enum Registration: Encodable, Equatable, Sendable {
        case unchanged
        case registered
        case awaitingApproval
    }

    public enum Refusal: Hashable, Sendable {
        case overridden
        case unauthorized
        case damaged
        case missing
        case invalidDeclaration
        case incomplete

        private static let refusals: [Int: Self] = [
            kSMErrorLaunchDeniedByUser: .overridden, kSMErrorJobMustBeEnabled: .overridden, kSMErrorAuthorizationFailure: .unauthorized, kSMErrorJobPlistNotFound: .missing,
            kSMErrorJobNotFound: .missing, kSMErrorInvalidPlist: .invalidDeclaration, kSMErrorInvalidSignature: .damaged, kSMErrorToolNotValid: .damaged
        ]

        init(code: Int?) { self = code.flatMap { Self.refusals[$0] } ?? .incomplete }
    }

    struct Operations: Sendable {
        private static let recordsKey = "launchd.records"

        var bundle = Bundle.main.bundleURL
        var isApplication = AppIdentity.isApplication
        var isPermanent: @Sendable (URL) throws(any Error) -> Bool = { try Installation.location(of: $0).isPermanent }
        var status: @Sendable (Kind) -> SMAppService.Status = { $0.service.status }
        var register: @Sendable (Kind) throws(any Error) -> Void = { try $0.service.register() }
        var unregister: @Sendable (Kind) async throws(any Error) -> Void = { try await $0.service.unregister() }

        var codeIdentity: @Sendable (URL) async throws(any Error) -> Data = { executable in
            let installed = try executable.canonical()
            return try await CodeSignature(of: installed.localPath)?.uniqueHash ?? Data(SHA256.hash(data: Data(contentsOf: installed, options: .mappedIfSafe)))
        }

        var runsInstalledCode: @Sendable (URL) async throws(any Error) -> Bool = { executable in
            let installed = try executable.canonical().localPath
            let running = try ProcessInstance.all { program in program == installed }
            let matches = try await running.concurrentMap { process in try await RunningCode.process(process).matchesStaticCode() }
            return !matches.isEmpty && matches.allSatisfy(\.self)
        }

        var records: @Sendable () throws(HostingError) -> [Kind: Data] = { () throws(HostingError) in try AppIdentity.current.read([Kind: Data].self, from: Self.recordsKey) ?? [:] }
        var save: @Sendable ([Kind: Data]) throws(HostingError) -> Void = { records throws(HostingError) in try AppIdentity.current.save(records, to: Self.recordsKey) }

        var openSettings: @MainActor @Sendable () -> Void = { SMAppService.openSystemSettingsLoginItems() }
        var disableRelaunch: @MainActor @Sendable () -> Void = { LaunchdService.relaunchDisabled }

        func requirePermanentPlace() throws(HostingError) { try HostingError.require(HostingError.catching(at: bundle) { try isPermanent(bundle) }, .temporaryPlace(bundle)) }

    }

    private struct Declaration: Sendable {
        private static let recordsLock = Mutex(())
        let program: URL
        let fingerprint: Data
        let machServices: Set<String>
        let startsCurrentProcess: Bool
        let shutdownLimit: Duration?

        func record(_ fingerprint: Data?, for kind: Kind, using operations: Operations) throws(HostingError) {
            try Self.recordsLock.withLock { _ throws(HostingError) in
                var records = try operations.records()
                records[kind] = fingerprint
                try operations.save(records)
            }
        }

        func installed(using operations: Operations) async throws(HostingError) -> (program: URL, fingerprint: Data) {
            let code = try await HostingError.catching(at: program) { try await operations.codeIdentity(program) }
            return (program, fingerprint + code)
        }
    }

    public static let mainApp = Self(kind: .mainApp, label: AppIdentity.bundle.identifier, declaration: nil)

    private static let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL
    private static let locks = AsyncLock(keyedBy: Kind.self)
    private static let changes = Broadcast<Void>()
    @MainActor private static let relaunchDisabled: Void = NSApplication.shared.disableRelaunchOnLogin()
    static let daemonDirectory = "LaunchDaemons"
    static let folders: [(name: String, domains: FileManager.SearchPathDomainMask, kind: @Sendable (String) -> Kind)] = [
        ("LaunchAgents", [.userDomainMask, .localDomainMask], Kind.agent(plistName:)), (daemonDirectory, .localDomainMask, Kind.daemon(plistName:))
    ]
    static let calls: any TaskExecutor = DispatchConcurrentQueue(label: String(reflecting: LaunchdService.self))

    public let kind: Kind
    public let label: String
    public var program: URL? { declaration?.program }
    public var machServices: Set<String> { declaration?.machServices ?? [] }
    private let declaration: Declaration?

    public static func loginItem(identifier: String) -> Self { Self(kind: .loginItem(identifier: identifier), label: identifier, declaration: nil) }

    private static let packaged = Result { () throws(HostingError) in try declared(in: Bundle.main.bundleURL) }

    public static func declared() throws(HostingError) -> [Self] { try packaged.get() }

    @concurrent public static func daemon(
        in root: URL = Bundle.main.bundleURL, matching accepts: @Sendable (Self, String) -> Bool = { _, _ in true }
    ) async throws(HostingError) -> (service: Self, name: String) {
        let services = try root == Bundle.main.bundleURL ? declared() : declared(in: root)
        let endpoints = services.filter { $0.kind.is(\.daemon) }.flatMap { service in service.machServices.filter { accepts(service, $0) }.map { (service, $0) } }
        try HostingError.require(endpoints.count <= 1, .ambiguousDaemon(root))
        return try HostingError.require(endpoints.first, or: .missingDaemon(root))
    }

    static func declared(in root: URL, isPropertyList: (URL) throws(any Error) -> Bool = LaunchdPlist.isPropertyList) throws(HostingError) -> [Self] {
        let jobs = try folders.map { folder throws(HostingError) in
            let directory = root.appending(components: "Contents", "Library", folder.name, directoryHint: .isDirectory)
            return try LaunchdPlist.files(in: directory).map { file throws(HostingError) -> Self? in
                let plist = try HostingError.catching(at: file) { () throws(any Error) -> Data? in
                    try FileError.ifPresent(file) { try isPropertyList(file) ? Data(contentsOf: file) : nil }.flatMap(\.self)
                }
                return try plist.map { data throws(HostingError) in
                    let (job, executable) = try LaunchdPlist.read(data, from: file, in: root)
                    let current = executable.url.resolvingSymlinksInPath().standardizedFileURL == Self.executable
                    let kind = folder.kind(file.lastPathComponent)
                    let limit = current ? job.exitTimeout[case: \.after] : nil
                    let fingerprint = Data(SHA256.hash(data: file.absoluteURL.dataRepresentation)) + Data(SHA256.hash(data: data))
                    let declaration = Declaration(program: executable.url, fingerprint: fingerprint, machServices: job.machServices, startsCurrentProcess: current, shutdownLimit: limit)
                    return Self(kind: kind, label: job.label, declaration: declaration)
                }
            }.compactMap(\.self)
        }
        return jobs.flatMap(\.self)
    }

    // --- [OBSERVATION]

    public var status: SMAppService.Status { kind.service.status }

    var startsCurrentProcess: Bool { kind == .mainApp || declaration?.startsCurrentProcess == true }
    var shutdownLimit: Duration? { declaration?.shutdownLimit }

    @MainActor public func statuses<Events: AsyncSequence<Void, Never> & Sendable>(
        whenActivating application: NSApplication = .shared, refreshingOn events: Events = AsyncStream<Void> { $0.finish() }
    ) -> some AsyncSequence<SMAppService.Status, Never> & Sendable {
        merge(NotificationCenter.default.signals(of: application, for: .didBecomeActive), Self.registrations, events).readings { await currentStatus() }
    }

    private static var registrations: AsyncStream<Void> { changes.stream(bufferingPolicy: .bufferingNewest(1)) }

    private func currentStatus(using operations: Operations = Operations()) async -> SMAppService.Status { await withTaskExecutorPreference(Self.calls, isolation: nil) { operations.status(kind) } }

    // --- [APPROVAL]

    public func permission(title: LocalizedStringResource) -> Permission { permission(title: title, using: Operations()) }

    func permission(title: LocalizedStringResource, using operations: Operations) -> Permission {
        Permission(
            .launchdJob(label), title: title, settings: .loginItems, requiresAdministrator: kind.is(\.daemon), changes: { Self.registrations },
            reading: .awaited { Permission.Status(await currentStatus(using: operations), as: [.enabled: .granted, .requiresApproval: .awaitingApproval, .notRegistered: .notDetermined]) },
            request: { () async throws(PrivacyError) in
                do throws(HostingError) { try await register(.request, using: operations) } catch .cancelled { throw .cancelled } catch {
                    throw .registration(error.message ?? Refusal.incomplete.text.message, recovery: error.recovery)
                }
            })
    }

    // --- [REGISTRATION]

    @discardableResult public func register(_ intent: Intent = .refresh, beforeReplacing: @escaping @Sendable () async throws(HostingError) -> Void = {}) async throws(HostingError) -> Registration {
        try await register(intent, using: Operations(), beforeReplacing: beforeReplacing)
    }
    public func unregister() async throws(HostingError) { try await unregister(using: Operations()) }

    func follow(_ requests: some AsyncSequence<Bool, Never> & Sendable, using operations: Operations = Operations(), report: @MainActor (Bool, HostingError?) -> Void) async {
        @Sendable func enable() async throws(HostingError) { _ = try await register(.request, using: operations) }
        @Sendable func disable() async throws(HostingError) { try await unregister(using: operations) }
        await requests.prefix { _ in !Task.isCancelled }.forEach { isEnabled in
            let failure = await HostingError.failure(of: isEnabled ? enable : disable)
            await report(isEnabled, failure?.isCancellation == true ? nil : failure)
        }
    }

    @discardableResult func register(
        _ intent: Intent, using operations: Operations, beforeReplacing: @escaping @Sendable () async throws(HostingError) -> Void = {}
    ) async throws(HostingError) -> Registration {
        let registration = try await changing { () async throws(HostingError) in
            try HostingError.require(operations.isApplication, .invalidBundle(operations.bundle))
            let initial = operations.status(kind)
            switch initial {
            case .requiresApproval: return Registration.awaitingApproval
            case .enabled:
                let installed = try await declaration?.installed(using: operations)
                let recorded = try installed.flatMap { _ throws(HostingError) in try operations.records()[kind] }
                let isCurrent =
                    switch (installed, recorded) {
                    case (let installed?, let recorded?): recorded == installed.fingerprint
                    case (let installed?, nil): try await HostingError.catching(at: installed.program) { try await operations.runsInstalledCode(installed.program) }
                    case (nil, _): true
                    }
                switch (isCurrent, recorded) {
                case (true, nil):
                    try declaration?.record(installed?.fingerprint, for: kind, using: operations)
                    return .unchanged
                case (true, .some): return .unchanged
                case (false, _):
                    try operations.requirePermanentPlace()
                    try await beforeReplacing()
                    switch operations.status(kind) {
                    case .enabled:
                        try await remove(using: operations)
                        return try install(installed?.fingerprint, using: operations)
                    case .requiresApproval: return .awaitingApproval
                    case .notRegistered: throw .registration(kind, .overridden, cause: nil)
                    case .notFound: throw .registration(kind, .missing, cause: nil)
                    @unknown default: throw .registration(kind, .incomplete, cause: nil)
                    }
                }
            case .notFound: throw .registration(kind, .missing, cause: nil)
            case .notRegistered where intent == .refresh: return .unchanged
            case .notRegistered:
                try operations.requirePermanentPlace()
                return try await install(declaration?.installed(using: operations).fingerprint, using: operations)
            @unknown default: throw .registration(kind, .incomplete, cause: nil)
            }
        }
        let consequence: (@MainActor @Sendable () -> Void)? =
            switch registration {
            case .registered where startsCurrentProcess: operations.disableRelaunch
            case .awaitingApproval where intent == .request: operations.openSettings
            case .registered, .unchanged, .awaitingApproval: nil
            }
        await consequence?()
        return registration
    }

    func unregister(using operations: Operations) async throws(HostingError) {
        try await changing { () async throws(HostingError) in
            switch operations.status(kind) {
            case .enabled, .requiresApproval: try await remove(using: operations)
            case .notRegistered, .notFound: try declaration?.record(nil, for: kind, using: operations)
            @unknown default: throw .registration(kind, .incomplete, cause: nil)
            }
        }
    }

    func disableRelaunch(using operations: Operations = Operations()) async {
        let action: (@MainActor @Sendable () -> Void)? =
            switch await currentStatus(using: operations) {
            case .enabled where startsCurrentProcess: operations.disableRelaunch
            case .enabled, .requiresApproval, .notFound, .notRegistered: nil
            @unknown default: nil
            }
        await action?()
    }

    @concurrent private func changing<Value: Sendable>(_ mutation: @Sendable () async throws(HostingError) -> Value) async throws(HostingError) -> Value {
        try await Self.locks.withLock(for: kind) { () async throws(HostingError) in
            defer { Self.changes.yield(()) }
            return try await withTaskExecutorPreference(Self.calls) { () async throws(HostingError) in try await withTaskCancellationShield(operation: mutation) }
        }
    }

    private func install(_ fingerprint: Data?, using operations: Operations) throws(HostingError) -> Registration {
        let failure = Result(catching: { try operations.register(kind) }).failure.map { error in error as NSError }
        let (registration, recorded): (Registration, Data?) =
            switch (failure, failure?.serviceCode, operations.status(kind)) {
            case (nil, _, .enabled): (.registered, fingerprint)
            case (nil, _, .requiresApproval): (.awaitingApproval, fingerprint)
            case (_, kSMErrorLaunchDeniedByUser, .requiresApproval): (.awaitingApproval, nil)
            case (_, kSMErrorAlreadyRegistered, .enabled) where fingerprint == nil: (.unchanged, nil)
            default: throw refusal(failure)
            }
        try declaration?.record(recorded, for: kind, using: operations)
        return registration
    }

    private func remove(using operations: Operations) async throws(HostingError) {
        try HostingError.require(operations.isApplication, .invalidBundle(operations.bundle))
        do { try await operations.unregister(kind) } catch {
            let (failure, status) = (error as NSError, operations.status(kind))
            try HostingError.require(failure.serviceCode == kSMErrorJobNotFound && (status == .notRegistered || status == .notFound), refusal(failure))
        }
        try declaration?.record(nil, for: kind, using: operations)
    }

    private func refusal(_ failure: NSError?) -> HostingError {
        switch (failure, failure?.serviceCode) {
        case (let failure?, nil): HostingError(failure)
        case (_, let code): .registration(kind, Refusal(code: code), cause: failure)
        }
    }
}

@MainActor @Observable public final class LoginItem {
    public private(set) var status: SMAppService.Status?
    public private(set) var failure: (isEnabled: Bool, error: HostingError)?
    private let service: LaunchdService
    private let requests = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))

    public init(_ service: LaunchdService = .mainApp) { self.service = service }

    public var requiresApproval: Bool { status == .requiresApproval }
    public var isEnabled: Bool { status == .enabled || requiresApproval }
    public var canChange: Bool { status != nil && status != .notFound }

    public func request(_ isEnabled: Bool) { requests.continuation.yield(isEnabled) }

    public func run(refreshingOn changes: some AsyncSequence<Void, Never> & Sendable) async {
        let statuses = service.statuses(refreshingOn: changes)
        async let writing: Void = service.follow(requests.stream) { isEnabled, refusal in self.failure = refusal.map { error in (isEnabled, error) } }
        await statuses.forEach { status in
            self.status = status
            self.failure =
                switch (self.failure?.isEnabled, status) {
                case (true?, .enabled), (false?, .notRegistered): nil
                case (true?, _), (false?, _), (nil, _): self.failure
                }
        }
        await writing
    }
}

public struct LoginItemControls: View {
    private let item: LoginItem
    private let title: LocalizedStringResource

    public init(_ item: LoginItem, title: LocalizedStringResource) { (self.item, self.title) = (item, title) }

    private var guidance: LocalizedStringResource? {
        switch item.status {
        case nil: .init("Checking login status…", bundle: .module)
        case .requiresApproval?: .init("Allow this app in \(Permission.SettingsPage.loginItems.path, format: .localized).", bundle: .module)
        case .notFound?: .init("macOS cannot find this login item. Reinstall the app in Applications.", bundle: .module)
        case .enabled?, .notRegistered?: nil
        @unknown default: .init("Review this app in Login Items.", bundle: .module)
        }
    }

    public var body: some View {
        Toggle(isOn: Binding(get: { item.isEnabled }, set: item.request)) { Text(title) }.disabled(!item.canChange)
        guidance.map { guidance in Text(guidance) }
        if item.requiresApproval { Button(action: SMAppService.openSystemSettingsLoginItems) { Text("Open Login Items…", bundle: .module) } }
        item.failure.map { failure in
            Group {
                failure.error.message.map { message in Text(message) }
                failure.error.recovery.map { recovery in Text(recovery) }
                Button {
                    item.request(failure.isEnabled)
                } label: {
                    Text("Retry Login Change", bundle: .module)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSError { fileprivate var serviceCode: Int? { domain == SMAppServiceErrorDomain ? code : nil } }
