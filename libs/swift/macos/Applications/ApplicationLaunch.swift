package import AppKit
internal import CoreServices.AE
internal import Encoding
package import Foundation
internal import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

extension Installation {
    package enum StateRestoration: Sendable {
        case system
        case discard
        case restore
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    package func open(
        documents: [URL] = [], stateRestoration: StateRestoration = .discard, configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(ApplicationError) -> RunningApplication {
        _ = try documents.filter(\.isFileURL).map { document throws(ApplicationError) in try ApplicationError.catching { try document.checkResourceIsReachable() } }
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        configuration.allowsRunningApplicationSubstitution = false
        let reusesInstance = !configuration.createsNewApplicationInstance && NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: runs)
        let launchConflict: ApplicationError? = reusesInstance && (!configuration.arguments.isEmpty || !configuration.environment.isEmpty) ? ApplicationError(.alreadyRunning) : nil
        switch launchConflict {
        case let error?: throw error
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
        let opened = try await ApplicationError.catching {
            try await documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration) : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration)
        }
        return switch Result(catching: { () throws(ApplicationError) in try RunningApplication(opened) }) {
        case .success(let launched): launched
        case .failure(let failure) where [.notRunning, .system(.noSuchProcess)].contains(failure.reason):
            switch try RunningApplication.all(matching: runs).max(by: { first, second in first.process.started < second.process.started }) {
            case let successor?: successor
            case nil: throw failure
            }
        case .failure(let failure): throw failure
        }
    }
}
