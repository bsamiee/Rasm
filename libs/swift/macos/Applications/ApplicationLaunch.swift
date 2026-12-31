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

    public var runningInstances: [RunningApplication] {
        get async throws(ApplicationError) {
            let listed = await RunningApplication.listed
            return try await blocking { () throws(ApplicationError) in
                try Self.applications(
                    listed: listed, starting: { () throws(ApplicationError) in try Self.startingApplications(at: Set([try executablePath].compactMap(\.self))).filter { runs($0.application) } },
                    resolving: resolve)
            }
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

    private static func startingApplications(at paths: Set<FilePath>) throws(ApplicationError) -> [RunningApplication] {
        let processes = try paths.isEmpty ? [] : ApplicationError.catching(ProcessInstance.all(in: .user(), executing: paths.contains), as: ApplicationError.system)
        let instances = try processes.map { process throws(ApplicationError) in try RunningApplication.present { () throws(ApplicationError) in try RunningApplication(process) } }
        return instances.compactMap(\.self)
    }

    static func replacements(for copies: [Installation], including known: [RunningApplication]) async throws(ApplicationError) -> [URL: Result<[RunningApplication], ApplicationError>] {
        let listed = await RunningApplication.listed
        return try await blocking { () throws(ApplicationError) in
            let groups = Dictionary(grouping: copies, by: \.url)
            let selected = groups.mapValues { group in
                Result { () throws(ApplicationError) in
                    let copy = group[0]
                    let observed = try listed.map(copy.resolve).compactMap(\.self)
                    let retained = try known.filter { copy.runs($0.application) }.map { instance throws(ApplicationError) in try instance.living() }.compactMap(\.self)
                    let existing = Array((observed + retained).uniqued(on: \.process))
                    return (copy: copy, existing: existing, path: try existing.count < group.count ? copy.executablePath : nil)
                }
            }
            let paths = Set(selected.values.compactMap { $0.success?.path })
            let starting = Result { () throws(ApplicationError) in try startingApplications(at: paths) }
            return selected.mapValues { selection in
                switch selection {
                case .failure(let error): .failure(error)
                case .success((_, let existing, nil)): .success(existing)
                case .success((let copy, let existing, .some)): starting.map { found in Array((existing + found.filter { copy.runs($0.application) }).uniqued(on: \.process)) }
                }
            }
        }
    }

    // --- [SUBMISSION]

    public func open(
        documents: [URL] = [], within limit: Duration? = nil, stateRestoration: StateRestoration = .discard, configure: @MainActor (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        let deadline = limit.map { duration in ContinuousClock.now.advanced(by: duration) }
        try ApplicationError.checkDeadline(deadline)
        return try await open(documents: documents, existing: runningInstances, by: deadline, stateRestoration: stateRestoration, configure: configure)
    }

    @MainActor package func open(
        documents: [URL], existing: [RunningApplication], by deadline: ContinuousClock.Instant?, stateRestoration: StateRestoration = .discard,
        configure: @MainActor (NSWorkspace.OpenConfiguration) -> Void
    ) async throws(ApplicationError) -> RunningApplication {
        let candidates = try await blocking { () throws(ApplicationError) in
            try Self.requireReachable(documents, by: deadline)
            let living = try existing.map { instance throws(ApplicationError) in try instance.living() }.compactMap(\.self)
            try ApplicationError.require(living.allSatisfy { runs($0.application) || !$0.isAlive }, .absent)
            return living
        }
        try ApplicationError.checkDeadline(deadline)
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        try ApplicationError.checkDeadline(deadline)
        let running = try candidates.map { instance throws(ApplicationError) in try instance.living() }.compactMap(\.self)
        let configured = !configuration.arguments.isEmpty || !configuration.environment.isEmpty || configuration.architecture != CPU_TYPE_ANY
        let reuses = try reusesInstance(of: running.map(\.process), creating: configuration.createsNewApplicationInstance, configured: configured)
        let creates = configuration.createsNewApplicationInstance || configured
        let restoration = reuses || !documents.isEmpty ? nil : stateRestoration.answer
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = creates
        configuration.appleEvent =
            configuration.appleEvent
            ?? restoration.map { answer in
                .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenApplication), target: nil, parameters: [(AEKeyword(keyAERestoreAppState), NSAppleEventDescriptor(enumCode: answer))])
            }
        let activates = configuration.activates && !configuration.hides
        let current = NSRunningApplication.current
        let yields = activates && current.isActive
        let recipient = yields && reuses && running.count == 1 && !running[0].application.isEqual(current) ? running[0].application : nil
        let successor = yields && !reuses && current.bundleIdentifier != identifier ? identifier : nil
        try ApplicationError.checkDeadline(deadline)
        switch (recipient, successor) {
        case (let application?, _): NSApp?.yieldActivation(to: application)
        case (nil, let bundle?): NSApp?.yieldActivation(toApplicationWithBundleIdentifier: bundle)
        case (nil, nil): ()
        }
        let opened: NSRunningApplication = try await Self.opened(until: deadline) { answer throws(ApplicationError) in
            try ApplicationError.checkDeadline(deadline)
            documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: answer)
                : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration, completionHandler: answer)
        }
        let launched = try await blocking { () throws(ApplicationError) in
            let instance = try RunningApplication(opened)
            let matches = runs(opened)
            try instance.requireLive()
            try ApplicationError.require(matches, .absent)
            try ApplicationError.require(!creates || !candidates.contains { $0.process == instance.process }, .alreadyRunning)
            return instance
        }
        let isTimely = !Task.isCancelled && deadline.map { ContinuousClock.now < $0 } != false
        _ = activates && isTimely && launched.isAlive && launched.isHidden && launched.application.unhide()
        return launched
    }

    static func opened<Application: Sendable, C: Clock<Duration>>(
        until deadline: ContinuousClock.Instant? = nil, clock: C = ContinuousClock(), by open: (@escaping @Sendable (Application?, (any Error)?) -> Void) throws(ApplicationError) -> Void
    ) async throws(ApplicationError) -> Application where C.Instant == ContinuousClock.Instant {
        try ApplicationError.checkDeadline(deadline, clock: clock)
        let opened = Deferred<Application, ApplicationError>()
        try open { application, error in opened.resolve(with: application.map(Result.success) ?? .failure(error.map { failure in ApplicationError(failure) } ?? .refused)) }
        let application: Application? = if let deadline { try await Task.withDeadline(at: deadline, clock: clock, opened.value) } else { try await opened.value() }
        return try ApplicationError.require(application, or: .launchTimedOut)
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
            try documents.filter(\.isFileURL).uniqued().forEach { file in
                try ApplicationError.checkDeadline(deadline, clock: clock)
                try ApplicationError.require(file.checkResourceIsReachable(), .absent)
            }
        }
    }
}
