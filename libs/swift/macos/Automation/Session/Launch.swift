package import AppKit
package import AppleEvents
package import Applications
import AsyncAlgorithms
import CasePathsCore
import CodeSigning
import Concurrency
import Encoding
import Files
package import Processes
import System

// --- [MODELS] --------------------------------------------------------------------------

package enum LaunchEvent: Encodable, Sendable {
    private enum CodingKeys: CodingKey {
        case instance, identifier, created, replacedOnDisk, state, reply, failure
    }

    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: AutomationError)

    package func encode(to encoder: any Encoder) throws {
        switch self {
            case .launched(let instance, let identifier, let created, let replacedOnDisk):
                var fields = try encoder.encodeTag("launched", keyedBy: CodingKeys.self)
                try fields.encode(instance, forKey: .instance)
                try fields.encode(identifier, forKey: .identifier)
                try fields.encode(created, forKey: .created)
                try fields.encode(replacedOnDisk, forKey: .replacedOnDisk)
            case .state(let state):
                var fields = try encoder.encodeTag("state", keyedBy: CodingKeys.self)
                try fields.encode(state, forKey: .state)
            case .opened(let reply):
                var fields = try encoder.encodeTag("opened", keyedBy: CodingKeys.self)
                try fields.encode(reply, forKey: .reply)
            case .failed(let failure):
                var fields = try encoder.encodeTag("failed", keyedBy: CodingKeys.self)
                try fields.encode(failure, forKey: .failure)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSWorkspace {
    func launch(
        _ installation: Installation,
        opening documents: [URL],
        arguments: [String],
        environment: [String: String],
        newInstance: Bool,
        sessions: SessionRegistry,
        reporting output: AsyncStream<LaunchEvent>.Continuation,
    ) async throws(AutomationError) -> (session: ApplicationSession, settled: InstanceState?) {
        for document in documents where document.isFileURL {
            do { _ = try document.checkResourceIsReachable() } catch { throw AutomationError(subject: document.path(percentEncoded: false), reason: .foundation(error as NSError)) }
        }
        let executing = { () throws(AutomationError) -> [ProcessInstance] in
            do throws(Errno) {
                let canonical: FilePath? = try installation.executable.map { executable throws(Errno) in FilePath(try executable.canonical().path(percentEncoded: false)) }
                return try canonical.map { canonical throws(Errno) in try ProcessInstance.all { path in path == canonical } } ?? []
            } catch {
                throw AutomationError(subject: installation.executable?.path(percentEncoded: false) ?? installation.name, reason: .system(error))
            }
        }
        let listed = try instances(of: installation.runs)
        let registering: [Instance] = try executing().filter { process in !listed.contains { instance in instance.process == process } }.compactMap { process in
            NSRunningApplication(processIdentifier: process.pid).flatMap { application in installation.runs(application) ? Instance(application: application, process: process) : nil }
        }
        let running: [Instance] = listed + registering
        if !newInstance, !running.isEmpty, !arguments.isEmpty || !environment.isEmpty { throw AutomationError(subject: installation.name, reason: .alreadyRunning) }
        let before: Set<pid_t> = Set(running.map(\.process.pid))
        let creates: Bool = newInstance || running.isEmpty
        let configuration = OpenConfiguration()
        configuration.activates = false
        configuration.hides = creates
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = newInstance
        configuration.arguments = arguments
        configuration.environment = environment
        if creates, documents.isEmpty {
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
        let hold = try await ForegroundGrant.shared.holding(
            excluding: { application in installation.runs(application) && !(creates && before.contains(application.processIdentifier)) },
            { () async throws(AutomationError) -> (session: ApplicationSession, settled: InstanceState?) in
                let opened: NSRunningApplication
                do {
                    opened =
                        try await documents.isEmpty
                        ? openApplication(at: installation.url, configuration: configuration) : open(documents, withApplicationAt: installation.url, configuration: configuration)
                } catch {
                    throw AutomationError(subject: installation.url.path(percentEncoded: false), reason: .foundation(error as NSError))
                }
                let opening: [ProcessInstance] = try opened.processIdentifier == -1 ? executing() : []
                let freshProcesses: [ProcessInstance] = opening.filter { process in !before.contains(process.pid) }
                let candidates: [ProcessInstance] = freshProcesses.isEmpty ? opening : freshProcesses
                let found: Instance? = candidates.max { first, second in first.started < second.started }.flatMap { process in
                    NSRunningApplication(processIdentifier: process.pid).map { application in Instance(application: application, process: process) }
                }
                let instance: Instance =
                    switch (found, opened.processIdentifier) {
                        case (.some(let found), _): found
                        case (.none, -1): throw AutomationError(subject: installation.url.path(percentEncoded: false), reason: .system(.noSuchProcess))
                        case (.none, _): try Instance(opened)
                    }
                let created: Bool = !before.contains(instance.process.pid)
                let session = await sessions.session(for: instance)
                let replacedOnDisk = !created && Result(catching: { () throws(CodeSigningFailure) in try CodeSignature.runsInstalledCode(instance.process) }) == .success(false)
                output.yield(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: replacedOnDisk))
                let (launches, launched) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let finishing = instance.application.observe(\.isFinishedLaunching, options: [.initial, .new]) { _, change in if change.newValue == true { launched.yield() } }
                defer { finishing.invalidate() }
                let states = chain(
                    await session.states().removeDuplicates().map { (state: InstanceState) -> (state: InstanceState, ready: Bool)? in (state, false) },
                    [(state: InstanceState, ready: Bool)?.none].async,
                )
                let ready = launches.map { () async -> (state: InstanceState, ready: Bool)? in (await session.update(), true) }
                var settled: InstanceState?
                for await element in merge(states, ready) {
                    guard case (let state, let finished)? = element else { break }
                    if state != settled { output.yield(.state(state: state)) }
                    settled = state
                    let reported: Bool = state[case: \.exited].map { (ended: InstanceState.Termination) -> Bool in ended.report != nil || ended.exit.producesReport == false } == true
                    if finished || reported || state.is(\.failed) || state[case: \.running]?.prompting.isEmpty == false { break }
                }
                if creates, let requested = await session.reveal() {
                    let unhidden: Bool = await RunningApplication(application: instance.application, process: instance.process).wait(for: \.isHidden, equals: false)
                    if !unhidden { output.yield(.failed(failure: AutomationError(subject: "Unhiding \(installation.name)", reason: requested ? .readBack(.bool(true)) : .refused))) }
                }
                return (session, settled)
            },
        )
        if let released = hold.released { output.yield(.failed(failure: released)) }
        return try hold.value.get()
    }

    package func launchEvents(
        _ installation: Installation,
        in dictionaries: ScriptingDictionaries,
        sessions: SessionRegistry,
        within deadline: Duration = .seconds(120),
        opening documents: [URL] = [],
        with parameters: [String: AppleEventValue] = [:],
        arguments: [String] = [],
        environment: [String: String] = [:],
        newInstance: Bool = false,
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let launching = Task {
            defer { output.finish() }
            let launched = await Result { () async throws(AutomationError) in
                try await Self.shared.launch(
                    installation,
                    opening: parameters.isEmpty ? documents : [],
                    arguments: arguments,
                    environment: environment,
                    newInstance: newInstance,
                    sessions: sessions,
                    reporting: output,
                )
            }
            if case .failure(let error) = launched { output.yield(.failed(failure: error)) }
            guard case .success(let (session, settled)) = launched else { return }
            await session.addOpenCommandDocuments(documents)
            let opening: Bool = !parameters.isEmpty && settled?[case: \.running]?.prompting.isEmpty == true
            let files = AppleEventValue.list(documents.map { document in document.isFileURL ? .file(document) : .text(document.absoluteString) })
            let replies: [LaunchEvent] =
                await opening
                ? Task.race {
                    let dictionary: ScriptingDictionary
                    switch await Result(catching: { () async throws(AutomationError) -> ScriptingDictionary in try await dictionaries.dictionary(of: installation) }) {
                        case .success(let read): dictionary = read
                        case .failure(let failure): return [.failed(failure: failure)]
                    }
                    let reply = await Result { () async throws(AggregateError<AppleEventFailure>) in
                        try await dictionary.send(
                            .code(UInt64(kCoreEventClass) << 32 | UInt64(kAEOpenDocuments)),
                            arguments: parameters.merging(["direct": files]) { _, documents in documents },
                            target: NSAppleEventDescriptor(processIdentifier: session.instance.process.pid),
                            within: deadline,
                        )
                    }
                    return switch reply {
                        case .success(let value): [.opened(reply: value)]
                        case .failure(let failures): failures.errors.map { failure -> LaunchEvent in .failed(failure: AutomationError(subject: installation.name, reason: .event(failure))) }
                    }
                } against: {
                    let interrupting = await session.states().first { state in state.is(\.exited) || state[case: \.running]?.prompting.isEmpty == false }
                    return [interrupting.map(LaunchEvent.state(state:))].compactMap(\.self)
                } : []
            for reply in replies { output.yield(reply) }
        }
        output.onTermination = { _ in launching.cancel() }
        return events
    }
}
