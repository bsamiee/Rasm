package import AppKit
internal import AppleEvents
internal import CoreServices.AE
package import Errors
internal import Files
package import Foundation
internal import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

extension Installation { package enum StateRestoration: Sendable { case discard, restore } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation {
    package func open(
        documents: [URL] = [], stateRestoration: StateRestoration = .discard, configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in }
    ) async throws(DomainError<ApplicationReason>) -> RunningApplication {
        _ = try documents.filter(\.isFileURL).map { document throws(DomainError<ApplicationReason>) in
            try DomainError<ApplicationReason>.catching(subject: document.path(percentEncoded: false)) { try document.checkResourceIsReachable() }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false
        configure(configuration)
        let reused = try configuration.createsNewApplicationInstance ? nil : RunningApplication.all(matching: runs).first
        configuration.appleEvent =
            switch (reused, documents.first, stateRestoration) {
            case (.some, _, _) where !configuration.arguments.isEmpty || !configuration.environment.isEmpty: throw .init(subject: name, reason: .alreadyRunning)
            case (nil, nil, .discard):
                .event(
                    class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenApplication), target: nil,
                    parameters: [(AEKeyword(keyAERestoreAppState), NSAppleEventDescriptor(enumCode: OSType(kAENo)))])
            case (.some, _, _), (nil, .some, _), (nil, nil, .restore): configuration.appleEvent
            }
        let opened = try await DomainError<ApplicationReason>.catching(subject: url.path(percentEncoded: false)) {
            try await documents.isEmpty
                ? NSWorkspace.shared.openApplication(at: url, configuration: configuration) : NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration)
        }
        return switch (opened.processIdentifier, executable) {
        case (1..., _): try RunningApplication(opened)
        case (_, nil): throw .init(subject: url.path(percentEncoded: false), reason: .noExecutable)
        case (_, let executable?):
            try DomainError<ApplicationReason>.catching(subject: executable.path(percentEncoded: false)) {
                let canonical = try executable.canonical().filePath
                let newest = try ProcessInstance.all { path in path == canonical }.max { first, second in first.started < second.started }.flatMap { process in
                    NSRunningApplication(processIdentifier: process.pid).map { application in RunningApplication(application: application, process: process) }
                }
                return switch newest {
                case let running?: running
                case nil: throw Errno.noSuchProcess
                }
            }
        }
    }
}
