public import AppKit
internal import Concurrency
internal import CoreServices.AE
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    public enum StateRestoration: Sendable {
        case system
        case discard
        case restore
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    public var runningInstances: [RunningApplication] {
        get async throws(ApplicationError) {
            try await Self.applications(listed: RunningApplication.listed, starting: startingApplications, matching: runs).map(RunningApplication.live).compactMap(\.self)
        }
    }

    static func applications<Application>(
        listed: [Application], starting: () throws(ApplicationError) -> [Application], matching isInstance: (Application) -> Bool
    ) throws(ApplicationError) -> [Application] {
        let instances = listed.filter(isInstance)
        return instances.isEmpty ? try starting().filter(isInstance) : instances
    }

    private func startingApplications() throws(ApplicationError) -> [NSRunningApplication] {
        let path = try executable.flatMap { executable throws(ApplicationError) in try ApplicationError.catching { try executable.ifPresent { try executable.canonical().filePath } } }
        let processes = try path.map { path throws(ApplicationError) in try ApplicationError.catching { try ProcessInstance.all(in: .user(geteuid())) { executable in executable == path } } } ?? []
        return processes.compactMap { process in NSRunningApplication(processIdentifier: process.pid) }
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

    public func open(
        documents: [URL] = [], within limit: Duration? = nil, stateRestoration: StateRestoration = .discard, configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        try ApplicationError.checkCancellation()
        let deadline = limit.map { duration in ContinuousClock.now.advanced(by: duration) }
        try ApplicationError.catching { try documents.lazy.filter(\.isFileURL).forEach { _ = try $0.checkResourceIsReachable() } }
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        configuration.allowsRunningApplicationSubstitution = false
        let existing = try await runningInstances
        let configured = !configuration.arguments.isEmpty || !configuration.environment.isEmpty || configuration.architecture != CPU_TYPE_ANY
        let reusesInstance = try reusesInstance(
            of: existing.map(\.process), creating: configuration.createsNewApplicationInstance, configured: configured)
        configuration.createsNewApplicationInstance = configuration.createsNewApplicationInstance || configured
        let restoration: OSType? =
            switch !reusesInstance && documents.isEmpty && configuration.appleEvent == nil ? stateRestoration : .system {
            case .system: nil
            case .discard: OSType(kAENo)
            case .restore: OSType(kAEYes)
            }
        configuration.appleEvent =
            configuration.appleEvent
            ?? restoration.map { option in
                .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenApplication), target: nil, parameters: [(AEKeyword(keyAERestoreAppState), NSAppleEventDescriptor(enumCode: option))])
            }
        let activates = configuration.activates && !configuration.hides
        await MainActor.run { [identifier] in
            let current = NSRunningApplication.current
            let canYield = activates && current.isActive && !Task.isCancelled && (deadline.map { ContinuousClock.now < $0 } ?? true)
            switch existing.count == 1 && reusesInstance ? existing.first : nil {
            case let running? where canYield && !running.application.isEqual(current): NSApp?.yieldActivation(to: running.application)
            case nil where canYield && !reusesInstance && current.bundleIdentifier != identifier: NSApp?.yieldActivation(toApplicationWithBundleIdentifier: identifier)
            default: ()
            }
        }
        let opened = try await Self.opened(until: deadline) { answer in
            documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: answer)
                : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration, completionHandler: answer)
        }
        let launched = try RunningApplication(opened)
        _ = activates && !Task.isCancelled && launched.isHidden && launched.application.unhide()
        return launched
    }

    static func opened<Application: Sendable>(
        until deadline: ContinuousClock.Instant? = nil, by open: (@escaping @Sendable (Application?, (any Error)?) -> Void) -> Void
    ) async throws(ApplicationError) -> Application {
        try ApplicationError.checkCancellation()
        guard deadline.map({ ContinuousClock.now < $0 }) ?? true else { throw .deadlineExpired }
        let opened = Deferred<Application, ApplicationError>()
        open { application, error in opened.resolve(with: application.map(Result.success) ?? .failure(error.map { failure in ApplicationError(failure) } ?? .refused)) }
        return switch deadline {
        case nil: try await opened.value()
        case let deadline?:
            switch try await Task.withDeadline(in: ContinuousClock.now.duration(to: deadline), clock: ContinuousClock(), opened.value) {
            case let application?: application
            case nil: throw .launchTimedOut
            }
        }
    }
}
