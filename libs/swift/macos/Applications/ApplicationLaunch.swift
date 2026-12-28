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
        documents: [URL] = [], stateRestoration: StateRestoration = .discard, configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        try ApplicationError.checkCancellation()
        try ApplicationError.catching { try documents.lazy.filter(\.isFileURL).forEach { _ = try $0.checkResourceIsReachable() } }
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        configuration.allowsRunningApplicationSubstitution = false
        let existing = try await runningInstances
        let reusesInstance = try reusesInstance(
            of: existing.map(\.process), creating: configuration.createsNewApplicationInstance, configured: !configuration.arguments.isEmpty || !configuration.environment.isEmpty)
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
            let canYield = activates && current.isActive && !Task.isCancelled
            switch existing.first(where: { reusesInstance && !$0.application.isEqual(current) }) {
            case let running? where canYield: NSApp?.yieldActivation(to: running.application)
            case nil where canYield && current.bundleIdentifier != identifier: NSApp?.yieldActivation(toApplicationWithBundleIdentifier: identifier)
            default: ()
            }
        }
        let opened = try await Self.opened { answer in
            documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: answer)
                : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration, completionHandler: answer)
        }
        let initial = Result { () throws(ApplicationError) in try RunningApplication(opened) }
        lazy var prior = Set(existing.lazy.map(\.process))
        let selected =
            switch initial {
            case .failure(.notRunning):
                try await runningInstances.filter { candidate in !configuration.createsNewApplicationInstance || !prior.contains(candidate.process) }.max { first, second in
                    first.process.started < second.process.started
                }.map(Result.success) ?? initial
            default: initial
            }
        let launched = try selected.get()
        _ = activates && !Task.isCancelled && launched.isHidden && launched.application.unhide()
        return launched
    }

    static func opened<Application: Sendable>(by open: (@escaping @Sendable (Application?, (any Error)?) -> Void) -> Void) async throws(ApplicationError) -> Application {
        try ApplicationError.checkCancellation()
        let opened = Deferred<Application, ApplicationError>()
        open { application, error in opened.resolve(with: application.map(Result.success) ?? .failure(error.map { failure in ApplicationError(failure) } ?? .refused)) }
        return try await opened.value()
    }
}
