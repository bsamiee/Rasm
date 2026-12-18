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
        switch reusesInstance && (!configuration.arguments.isEmpty || !configuration.environment.isEmpty) ? ApplicationError(.alreadyRunning) : nil {
        case let conflict?: throw conflict
        case nil: ()
        }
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
        switch (
            configuration.activates && !configuration.hides && NSRunningApplication.current.isActive,
            reusesInstance ? existing.first { running in !running.application.isEqual(NSRunningApplication.current) } : nil
        ) {
        case (true, let running?): await MainActor.run { _ = NSApp?.yieldActivation(to: running.application) }
        case (true, nil) where NSRunningApplication.current.bundleIdentifier != identifier:
            await MainActor.run { [identifier] in _ = NSApp?.yieldActivation(toApplicationWithBundleIdentifier: identifier) }
        case (true, nil), (false, _): ()
        }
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
