import AppKit
import CoreServices
import Files
package import Foundation
import Processes
import System

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ApplicationLaunch {
    package struct Options: Equatable, Hashable, Sendable {
        package var activates: Bool
        package var hides: Bool
        package var addsToRecentItems: Bool
        package var promptsUserIfNeeded: Bool
        package var allowsSubstitution: Bool
        package var createsNewInstance: Bool
        package var restoresState: Bool
        package var arguments: [String]
        package var environment: [String: String]

        package init(
            activates: Bool = false,
            hides: Bool = false,
            addsToRecentItems: Bool = false,
            promptsUserIfNeeded: Bool = false,
            allowsSubstitution: Bool = false,
            createsNewInstance: Bool = false,
            restoresState: Bool = false,
            arguments: [String] = [],
            environment: [String: String] = [:],
        ) {
            self.activates = activates
            self.hides = hides
            self.addsToRecentItems = addsToRecentItems
            self.promptsUserIfNeeded = promptsUserIfNeeded
            self.allowsSubstitution = allowsSubstitution
            self.createsNewInstance = createsNewInstance
            self.restoresState = restoresState
            self.arguments = arguments
            self.environment = environment
        }
    }

    package static func open(
        _ installation: Installation,
        documents: [URL] = [],
        options: Options = Options(),
    ) async throws(ApplicationsFailure) -> RunningApplication {
        for document in documents where document.isFileURL {
            do { _ = try document.checkResourceIsReachable() } catch {
                throw ApplicationsFailure(subject: document.path(percentEncoded: false), reason: .foundation(error as NSError))
            }
        }
        let running = try RunningApplication.all(matching: installation.runs)
        if !options.createsNewInstance, !running.isEmpty, !options.arguments.isEmpty || !options.environment.isEmpty {
            throw ApplicationsFailure(subject: installation.name, reason: .alreadyRunning)
        }
        let creates = options.createsNewInstance || running.isEmpty
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = options.activates
        configuration.hides = options.hides
        configuration.addsToRecentItems = options.addsToRecentItems
        configuration.promptsUserIfNeeded = options.promptsUserIfNeeded
        configuration.allowsRunningApplicationSubstitution = options.allowsSubstitution
        configuration.createsNewApplicationInstance = options.createsNewInstance
        configuration.arguments = options.arguments
        configuration.environment = options.environment
        if creates, documents.isEmpty, !options.restoresState {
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
        let opened: NSRunningApplication
        do {
            opened =
                if documents.isEmpty {
                    try await NSWorkspace.shared.openApplication(at: installation.url, configuration: configuration)
                } else {
                    try await NSWorkspace.shared.open(documents, withApplicationAt: installation.url, configuration: configuration)
                }
        } catch {
            throw ApplicationsFailure(subject: installation.url.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
        guard opened.processIdentifier == -1 else { return try RunningApplication(opened) }
        guard let executable = installation.executable else {
            throw ApplicationsFailure(subject: installation.url.path(percentEncoded: false), reason: .system(.noSuchProcess))
        }
        let executing: [ProcessInstance]
        do throws(Errno) {
            let canonical = try executable.canonical().filePath
            executing = try ProcessInstance.all { path in path == canonical }
        } catch {
            throw ApplicationsFailure(subject: executable.path(percentEncoded: false), reason: .system(error))
        }
        guard let process = executing.max(by: { first, second in first.started < second.started }),
            let application = NSRunningApplication(processIdentifier: process.pid)
        else {
            throw ApplicationsFailure(subject: installation.url.path(percentEncoded: false), reason: .system(.noSuchProcess))
        }
        return RunningApplication(application: application, process: process)
    }
}
