package import AppKit
internal import CoreServices.AE
package import Errors
internal import Files
package import Foundation
internal import Processes
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ApplicationLaunch {
    package enum StateRestoration: Sendable {
        case discard
        case restore
    }

    package static func open(
        _ installation: Installation,
        documents: [URL] = [],
        stateRestoration: StateRestoration = .discard,
        configure: (NSWorkspace.OpenConfiguration) -> Void = { _ in },
    ) async throws(DomainError<ApplicationReason>) -> RunningApplication {
        for document in documents where document.isFileURL {
            try verifyReachable(document)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = false
        configure(configuration)
        let running = try RunningApplication.all(matching: installation.runs)
        guard configuration.createsNewApplicationInstance || running.isEmpty || (configuration.arguments.isEmpty && configuration.environment.isEmpty) else {
            throw DomainError<ApplicationReason>(subject: installation.name, reason: .alreadyRunning)
        }
        let creates = configuration.createsNewApplicationInstance || running.isEmpty
        if creates, documents.isEmpty, stateRestoration == .discard {
            let fresh = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEOpenApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID),
            )
            fresh.setParam(NSAppleEventDescriptor(enumCode: OSType(kAENo)), forKeyword: AEKeyword(keyAERestoreAppState))
            configuration.appleEvent = fresh
        }
        let opened = try await openApplication(installation.url, documents: documents, configuration: configuration)
        guard opened.processIdentifier <= 0 else { return try RunningApplication(opened) }
        guard let executable = installation.executable else {
            throw DomainError<ApplicationReason>(subject: installation.url.path(percentEncoded: false), reason: .system(.noSuchProcess))
        }
        let executing = try matchingProcesses(for: executable)
        guard let process = executing.max(by: { first, second in first.started < second.started }),
            let application = NSRunningApplication(processIdentifier: process.pid)
        else {
            throw DomainError<ApplicationReason>(subject: installation.url.path(percentEncoded: false), reason: .system(.noSuchProcess))
        }
        return RunningApplication(application: application, process: process)
    }

    private static func verifyReachable(_ document: URL) throws(DomainError<ApplicationReason>) {
        do {
            _ = try document.checkResourceIsReachable()
        } catch {
            throw DomainError<ApplicationReason>(subject: document.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private static func openApplication(
        _ url: URL,
        documents: [URL],
        configuration: NSWorkspace.OpenConfiguration,
    ) async throws(DomainError<ApplicationReason>) -> NSRunningApplication {
        do {
            return documents.isEmpty
                ? try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                : try await NSWorkspace.shared.open(documents, withApplicationAt: url, configuration: configuration)
        } catch {
            throw DomainError<ApplicationReason>(subject: url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }

    private static func matchingProcesses(for executable: URL) throws(DomainError<ApplicationReason>) -> [ProcessInstance] {
        do throws(Errno) {
            let canonical = try executable.canonical().filePath
            return try ProcessInstance.all { path in path == canonical }
        } catch {
            throw DomainError<ApplicationReason>(subject: executable.path(percentEncoded: false), reason: .system(error))
        }
    }
}
