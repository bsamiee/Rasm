public import AppKit
internal import CoreServices.AE
internal import Encoding
public import Foundation
internal import Processes

// --- [MODELS] --------------------------------------------------------------------------

extension Installation {
    public enum StateRestoration: Sendable {
        case system
        case discard
        case restore
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    public func open(
        documents: [URL] = [], stateRestoration: StateRestoration = .discard, configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        _ = try documents.filter(\.isFileURL).map { document throws(ApplicationError) in try ApplicationError.catching { try document.checkResourceIsReachable() } }
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        configuration.allowsRunningApplicationSubstitution = false
        let existing = try RunningApplication.all(matching: runs)
        let reusesInstance = !configuration.createsNewApplicationInstance && !existing.isEmpty
        let conflict: (() throws(ApplicationError) -> Void)? =
            reusesInstance && (!configuration.arguments.isEmpty || !configuration.environment.isEmpty) ? { () throws(ApplicationError) in throw .init(.alreadyRunning) } : nil
        try conflict?()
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
        let yieldActivation: (@MainActor @Sendable () -> Void)? = (configuration.activates && !configuration.hides && NSRunningApplication.current.isActive ? NSRunningApplication.current : nil)
            .flatMap { current -> (@MainActor @Sendable () -> Void)? in
                switch existing.first(where: { running in !running.application.isEqual(current) }) {
                case let running?: { _ = NSApp?.yieldActivation(to: running.application) }
                case nil where current.bundleIdentifier != identifier: { _ = NSApp?.yieldActivation(toApplicationWithBundleIdentifier: identifier) }
                case nil: nil
                }
            }
        await yieldActivation?()
        let opened = try await ApplicationError.catching {
            try await documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration) : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration)
        }
        let launched: RunningApplication =
            switch Result(catching: { () throws(ApplicationError) in try RunningApplication(opened) }) {
            case .success(let launched): launched
            case .failure(let failure) where failure.reason == .notRunning:
                switch try RunningApplication.all(matching: runs).filter({ candidate in
                    !configuration.createsNewApplicationInstance || !existing.contains { prior in prior.process == candidate.process }
                }).max(by: { first, second in first.process.started < second.process.started }) {
                case let successor?: successor
                case nil: throw failure
                }
            case .failure(let failure): throw failure
            }
        _ = configuration.activates && !configuration.hides && launched.isHidden ? launched.application.unhide() : nil
        return launched
    }
}
