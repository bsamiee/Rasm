package import AppKit
internal import CoreServices.AE
package import Encoding
internal import Files
package import Foundation
internal import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

extension Installation { package enum StateRestoration: Sendable { case system, discard, restore } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    package func open(
        documents: [URL] = [], stateRestoration: StateRestoration = .discard, configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(DomainError<ApplicationReason>) -> RunningApplication {
        _ = try documents.filter(\.isFileURL).map { document throws(DomainError<ApplicationReason>) in
            try DomainError<ApplicationReason>.catching(subject: document.path(percentEncoded: false)) { try document.checkResourceIsReachable() }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configure(configuration)
        configuration.allowsRunningApplicationSubstitution = false
        let reusesInstance = !configuration.createsNewApplicationInstance && NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: runs)
        let restoration: OSType? =
            switch (reusesInstance, documents.isEmpty, stateRestoration, configuration.appleEvent) {
            case (true, _, _, _) where !configuration.arguments.isEmpty || !configuration.environment.isEmpty: throw .init(subject: name, reason: .alreadyRunning)
            case (false, true, .discard, nil): OSType(kAENo)
            case (false, true, .restore, nil): OSType(kAEYes)
            default: nil
            }
        configuration.appleEvent =
            configuration.appleEvent
            ?? restoration.map { option in
                .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenApplication), target: nil, parameters: [(AEKeyword(keyAERestoreAppState), NSAppleEventDescriptor(enumCode: option))])
            }
        let opened = try await DomainError<ApplicationReason>.catching(subject: url.path(percentEncoded: false)) {
            try await documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration) : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration)
        }
        return switch opened.processIdentifier {
        case 1...: try RunningApplication(opened)
        default:
            try RunningApplication(
                DomainError<ApplicationReason>.catching(subject: url.path(percentEncoded: false)) { () throws -> ProcessInstance in
                    let newest: ProcessInstance? = try executable.flatMap { (executable: URL) throws(Errno) -> ProcessInstance? in
                        let canonical = try executable.canonical().filePath
                        return try ProcessInstance.all { path in path == canonical }.max { first, second in first.started < second.started }
                    }
                    return switch newest {
                    case let process?: process
                    case nil: throw Errno.noSuchProcess
                    }
                })
        }
    }
}
