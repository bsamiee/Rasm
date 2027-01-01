internal import Algorithms
public import AppKit
internal import Concurrency
internal import CoreServices.AE
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    public enum StateRestoration: Sendable {
        case system
        case discard
        case restore

        fileprivate var answer: OSType? {
            switch self {
            case .system: nil
            case .discard: OSType(kAENo)
            case .restore: OSType(kAEYes)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {

    // --- [SELECTION]

    public var runningInstances: [RunningApplication] { get async throws(ApplicationError) { try await runningInstances(by: nil) } }

    public func runningInstances(by deadline: ContinuousClock.Instant?) async throws(ApplicationError) -> [RunningApplication] {
        try await Self.snapshot(by: deadline) { listed throws(ApplicationError) in
            try Self.applications(
                listed: listed, starting: { () throws(ApplicationError) in try Self.startingApplications(at: executablePath.map { [$0] } ?? [], by: deadline).filter { runs($0.application) } },
                resolving: resolve)
        }
    }

    private static func snapshot<Value: Sendable>(
        by deadline: ContinuousClock.Instant?, _ select: @Sendable ([NSRunningApplication]) throws(ApplicationError) -> Value
    ) async throws(ApplicationError) -> Value {
        try ApplicationError.checkDeadline(deadline)
        let listed = await RunningApplication.listed
        return try await blocking(by: deadline) { () throws(ApplicationError) in
            let selection = try select(listed)
            try ApplicationError.checkDeadline(deadline)
            return selection
        }
    }

    private func resolve(_ application: NSRunningApplication) throws(ApplicationError) -> RunningApplication? { try runs(application) ? RunningApplication.live(application) : nil }

    static func applications<Candidate, Application: Equatable>(
        listed: [Candidate], countingStarting: Bool = false, starting: () throws(ApplicationError) -> [Application], resolving: (Candidate) throws(ApplicationError) -> Application?
    ) throws(ApplicationError) -> [Application] {
        let instances = try listed.map(resolving).compactMap(\.self)
        return try countingStarting || instances.isEmpty ? instances + starting().filter { !instances.contains($0) } : instances
    }

    private var executablePath: FilePath? {
        get throws(ApplicationError) {
            try ApplicationError.catching(executable.flatMap { file throws(FileError) in try FileError.ifPresent(file) { try file.canonical().localPath } }, as: ApplicationError.file)
        }
    }

    private static func startingApplications(at paths: Set<FilePath>, by deadline: ContinuousClock.Instant?) throws(ApplicationError) -> [RunningApplication] {
        try ApplicationError.checkDeadline(deadline)
        let processes = try paths.isEmpty ? [] : ApplicationError.catching(ProcessInstance.all(in: .user(), executing: paths.contains), as: ApplicationError.system)
        return try processes.map { process throws(ApplicationError) in try RunningApplication.present { () throws(ApplicationError) in try RunningApplication(process) } }.compactMap(\.self)
    }

    static func replacements(
        for copies: [URL: [Installation]], including known: [RunningApplication], by deadline: ContinuousClock.Instant
    ) async throws(ApplicationError) -> [URL: Result<[RunningApplication], ApplicationError>] {
        try await snapshot(by: deadline) { listed throws(ApplicationError) in
            let selected = copies.mapValues { group in
                Result { () throws(ApplicationError) in
                    let copy = group[0]
                    let observed = try listed.map(copy.resolve).compactMap(\.self)
                    let retained = try known.filter { copy.runs($0.application) }.map { instance throws(ApplicationError) in try instance.living() }.compactMap(\.self)
                    let existing = chain(observed, retained).uniqued(on: \.process)
                    return (copy: copy, existing: existing, path: try existing.count < group.count ? copy.executablePath : nil)
                }
            }
            let paths = Set(selected.values.compactMap { $0.success?.path })
            let starting = Result { () throws(ApplicationError) in try startingApplications(at: paths, by: deadline) }
            return selected.mapValues { selection in
                switch selection {
                case .failure(let error): .failure(error)
                case .success((_, let existing, nil)): .success(existing)
                case .success((let copy, let existing, .some)): starting.map { found in chain(existing, found.lazy.filter { copy.runs($0.application) }).uniqued(on: \.process) }
                }
            }
        }
    }

    // --- [SUBMISSION]

    public static func open(_ url: URL, within limit: Duration? = nil, configure: @MainActor (NSWorkspace.OpenConfiguration) -> Void = { _ in }) async throws(ApplicationError) -> RunningApplication {
        let deadline = limit.map { ContinuousClock.now.advanced(by: $0) }
        try ApplicationError.checkDeadline(deadline)
        return try await launch(by: deadline) { answer throws(ApplicationError) in
            let configuration = try Self.configuration(by: deadline, configure)
            NSWorkspace.shared.open(url, configuration: configuration, completionHandler: answer)
        }
    }

    public func open(
        documents: [URL] = [], within limit: Duration? = nil, stateRestoration: StateRestoration = .discard, configure: @MainActor (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        let deadline = limit.map { ContinuousClock.now.advanced(by: $0) }
        return try await open(documents: documents, existing: runningInstances(by: deadline), by: deadline, stateRestoration: stateRestoration, configure: configure)
    }

    @MainActor public func open(
        documents: [URL] = [], existing: [RunningApplication], by deadline: ContinuousClock.Instant? = nil, stateRestoration: StateRestoration = .discard,
        configure: @MainActor (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        let candidates = try await blocking(by: deadline) { () throws(ApplicationError) in
            try Self.requireReachable(documents, by: deadline)
            return try existing.map { instance throws(ApplicationError) in
                let matches = runs(instance.application)
                let living = try instance.living()
                try ApplicationError.require(living == nil || matches, .absent)
                return living
            }.compactMap(\.self)
        }
        let configuration = try Self.configuration(by: deadline, configure)
        let running = try candidates.map { instance throws(ApplicationError) in try instance.living() }.compactMap(\.self)
        let configured = !configuration.arguments.isEmpty || !configuration.environment.isEmpty || configuration.architecture != CPU_TYPE_ANY
        let reuses = try reusesInstance(of: running.map(\.process), creating: configuration.createsNewApplicationInstance, configured: configured)
        let creates = configuration.createsNewApplicationInstance || configured
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = creates
        let restoration = reuses || !documents.isEmpty ? nil : stateRestoration.answer
        configuration.appleEvent =
            configuration.appleEvent
            ?? restoration.map { option in
                .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenApplication), target: nil, parameters: [(AEKeyword(keyAERestoreAppState), NSAppleEventDescriptor(enumCode: option))])
            }
        let activates = configuration.activates && !configuration.hides
        let current = NSRunningApplication.current
        let yields = activates && current.isActive
        let launched = try await Self.launch(by: deadline, matching: self, excluding: creates ? candidates : []) { answer throws(ApplicationError) in
            switch running.first?.application {
            case let recipient? where yields && reuses && running.count == 1 && !recipient.isEqual(current): NSApp?.yieldActivation(to: recipient)
            case _ where yields && !reuses && current.bundleIdentifier != identifier: NSApp?.yieldActivation(toApplicationWithBundleIdentifier: identifier)
            default: break
            }
            try ApplicationError.checkDeadline(deadline)
            documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: answer)
                : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration, completionHandler: answer)
        }
        _ = activates && launched.isHidden && !Task.isCancelled && deadline.map { ContinuousClock.now < $0 } != false && launched.application.unhide()
        return launched
    }

    @MainActor private static func configuration(
        by deadline: ContinuousClock.Instant?, _ configure: @MainActor (NSWorkspace.OpenConfiguration) -> Void
    ) throws(ApplicationError) -> NSWorkspace.OpenConfiguration {
        try ApplicationError.checkDeadline(deadline)
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        try ApplicationError.checkDeadline(deadline)
        return configuration
    }

    @MainActor private static func launch(
        by deadline: ContinuousClock.Instant?, matching installation: Installation? = nil, excluding existing: [RunningApplication] = [],
        _ open: @MainActor (@escaping @Sendable (NSRunningApplication?, (any Error)?) -> Void) throws(ApplicationError) -> Void
    ) async throws(ApplicationError) -> RunningApplication {
        @Sendable func confirm(_ native: NSRunningApplication) throws(ApplicationError) -> RunningApplication {
            let instance = try RunningApplication(native)
            let matches = installation?.runs(native) ?? true
            try instance.requireLive()
            try ApplicationError.require(matches, .absent)
            try ApplicationError.require(!existing.contains { $0.process == instance.process }, .alreadyRunning)
            return instance
        }
        let launched: RunningApplication = try await opened(until: deadline) { answer throws(ApplicationError) in
            try open { native, failure in do throws(ApplicationError) { answer(try native.map(confirm), failure) } catch { answer(nil, error) } }
        }
        try launched.requireLive()
        return launched
    }

    static func opened<Application: Sendable, C: Clock<Duration>>(
        until deadline: C.Instant? = nil, clock: C = ContinuousClock(), by open: (@escaping @Sendable (Application?, (any Error)?) -> Void) throws(ApplicationError) -> Void
    ) async throws(ApplicationError) -> Application {
        try await submitted(until: deadline, clock: clock, expiring: .launchTimedOut) { answer throws(ApplicationError) in
            try open { application, error in answer.resolve(with: application.map(Result.success) ?? .failure(error.map { failure in ApplicationError(failure) } ?? .refused)) }
        }
    }

    static func submitted<Value: Sendable, C: Clock<Duration>>(
        until deadline: C.Instant?, clock: C = ContinuousClock(), expiring failure: ApplicationError, _ submit: (Deferred<Value, ApplicationError>) throws(ApplicationError) -> Void
    ) async throws(ApplicationError) -> Value {
        let answer = Deferred<Value, ApplicationError>()
        try ApplicationError.checkDeadline(deadline, clock: clock)
        try submit(answer)
        return switch deadline {
        case nil: try await answer.value()
        case let deadline?: try await Task.withDeadline(at: deadline, clock: clock, or: failure, answer.value)
        }
    }

    func reusesInstance(of running: [ProcessInstance], creating: Bool, configured: Bool) throws(ApplicationError) -> Bool {
        switch (running.first, creating) {
        case (nil, _): false
        case (let process?, true) where self.multipleInstancesProhibited == true: throw .multipleInstancesProhibited(running: process)
        case (_?, true): false
        case (_?, false) where configured: throw .alreadyRunning
        case (_?, false): true
        }
    }

    static func requireReachable<C: Clock<Duration>>(_ documents: [URL], by deadline: C.Instant? = nil, clock: C = ContinuousClock()) throws(ApplicationError) {
        try ApplicationError.catching {
            let reachable = try documents.lazy.filter(\.isFileURL).uniqued().allSatisfy { file in
                try ApplicationError.checkDeadline(deadline, clock: clock)
                return try file.checkResourceIsReachable()
            }
            try ApplicationError.require(reachable, .absent)
        }
    }
}
