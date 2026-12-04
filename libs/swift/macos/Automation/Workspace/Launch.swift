package import AppKit
package import AppleEvents
import AsyncAlgorithms
import CasePathsCore
import Concurrency
package import Encoding
import Files
package import Processes
import System

// --- [MODELS] --------------------------------------------------------------------------

package enum LaunchEvent: CaseTagged, Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: ApplicationFailure)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSWorkspace {
    func launch(
        _ installation: Installation,
        opening documents: [URL],
        arguments: [String],
        environment: [String: String],
        newInstance: Bool,
        within deadline: Duration,
        sessions: SessionRegistry,
        reporting output: AsyncStream<LaunchEvent>.Continuation,
        clock: some Clock<Duration> & Sendable,
    ) async throws(ApplicationFailure) -> (session: ApplicationSession, settled: InstanceState?) {
        for document in documents where document.isFileURL {
            do { _ = try document.checkResourceIsReachable() } catch { throw ApplicationFailure(subject: document.path(percentEncoded: false), reason: .foundation(error as NSError)) }
        }
        let running = try instances(of: installation.runs)
        if !newInstance, !running.isEmpty, !arguments.isEmpty || !environment.isEmpty { throw ApplicationFailure(subject: installation.name, reason: .alreadyRunning) }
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
        let fresh = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID),
        )
        fresh.setParam(NSAppleEventDescriptor(enumCode: OSType(kAENo)), forKeyword: AEKeyword(keyAERestoreAppState))
        configuration.appleEvent = creates ? fresh : nil
        let ends = clock.now.advanced(by: deadline)
        let hold = try await ForegroundGrant.shared.holding(
            excluding: { application in installation.runs(application) && !(creates && before.contains(application.processIdentifier)) },
            { () async throws(ApplicationFailure) -> (session: ApplicationSession, settled: InstanceState?) in
                let opened: NSRunningApplication
                do {
                    opened =
                        try await documents.isEmpty
                        ? openApplication(at: installation.url, configuration: configuration) : open(documents, withApplicationAt: installation.url, configuration: configuration)
                } catch {
                    let quarantine: Result<Quarantine?, ApplicationFailure> = Result { () throws(ApplicationFailure) in try installation.quarantine }
                    if case .failure(let unread) = quarantine { output.yield(.failed(failure: unread)) }
                    throw ApplicationFailure(
                        subject: installation.url.path(percentEncoded: false),
                        reason: quarantine[case: \.success].flatMap(\.self).map { quarantine in ApplicationFailure.Reason.quarantined(quarantine, error as NSError) } ?? .foundation(error as NSError),
                    )
                }
                let executable: URL? = opened.processIdentifier == -1 ? installation.executable : nil
                let executing: [ProcessInstance]
                do throws(Errno) {
                    let canonical: FilePath? = try executable.map { executable throws(Errno) in FilePath(try executable.canonical().path(percentEncoded: false)) }
                    executing = try canonical.map { canonical throws(Errno) in try ProcessInstance.all { path in path == canonical } } ?? []
                } catch {
                    throw ApplicationFailure(subject: installation.executable?.path(percentEncoded: false) ?? installation.name, reason: .system(error))
                }
                let found: Instance? = executing.max { first, second in first.started < second.started }.flatMap { process in
                    NSRunningApplication(processIdentifier: process.pid).map { application in Instance(application: application, process: process) }
                }
                let instance: Instance =
                    switch (found, opened.processIdentifier) {
                        case (.some(let found), _): found
                        case (.none, -1): throw ApplicationFailure(subject: installation.url.path(percentEncoded: false), reason: .system(.noSuchProcess))
                        case (.none, _): try Instance(opened)
                    }
                let created: Bool = !before.contains(instance.process.pid)
                let session = await sessions.session(for: instance)
                let replacedOnDisk = !created && Result(catching: { () throws(ProcessFailure) in try instance.process.runsInstalledCode() }) == .success(false)
                output.yield(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: replacedOnDisk))
                let (launches, launched) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let finishing = instance.application.observe(\.isFinishedLaunching, options: [.initial, .new]) { _, change in if change.newValue == true { launched.yield() } }
                let states = await session.states().removeDuplicates().map { (state: InstanceState) -> (state: InstanceState, ready: Bool)? in (state, false) }
                let ready = launches.map { () async -> (state: InstanceState, ready: Bool)? in (await session.update(), true) }
                let expiry = AsyncTimerSequence(interval: clock.now.duration(to: ends), clock: clock).prefix(1).map { _ in (state: InstanceState, ready: Bool)?.none }
                var settled: InstanceState?
                for await element in merge(states, ready, expiry) {
                    guard case (let state, let finished)? = element else { break }
                    if state != settled { output.yield(.state(state: state)) }
                    settled = state
                    let reported: Bool = state[case: \.exited].map { (ended: InstanceState.Termination) -> Bool in ended.report != nil || ended.exit.producesReport == false } == true
                    if finished || reported || state.is(\.failed) || state[case: \.running]?.prompting.isEmpty == false { break }
                }
                finishing.invalidate()
                if creates, let requested = await session.reveal() {
                    let unhidden: Bool = await instance.application.wait(for: \.isHidden, equals: false, until: ends, clock: clock)
                    if !unhidden { output.yield(.failed(failure: ApplicationFailure(subject: "Unhiding \(installation.name)", reason: requested ? .readBack(.bool(true)) : .refused))) }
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
        within deadline: Duration = NSAppleEventDescriptor.replyDeadline,
        opening documents: [URL] = [],
        with parameters: [String: AppleEventValue] = [:],
        arguments: [String] = [],
        environment: [String: String] = [:],
        newInstance: Bool = false,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let launching = Task {
            defer { output.finish() }
            let launched = await Result { () async throws(ApplicationFailure) in
                try await Self.shared.launch(
                    installation,
                    opening: parameters.isEmpty ? documents : [],
                    arguments: arguments,
                    environment: environment,
                    newInstance: newInstance,
                    within: deadline,
                    sessions: sessions,
                    reporting: output,
                    clock: clock,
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
                    switch await Result(catching: { () async throws(ApplicationFailure) -> ScriptingDictionary in try await dictionaries.dictionary(of: installation) }) {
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
                        case .failure(let failures): failures.errors.map { failure -> LaunchEvent in .failed(failure: ApplicationFailure(subject: installation.name, reason: .event(failure))) }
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

extension NSRunningApplication {
    func wait<Value: Equatable & Sendable, C: Clock<Duration> & Sendable>(
        for property: KeyPath<NSRunningApplication, Value>,
        equals target: Value,
        until deadline: C.Instant,
        clock: C,
    ) async -> Bool {
        let (matched, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = observe(property, options: [.initial, .new]) { _, change in
            if change.newValue == target { continuation.yield(true) }
        }
        defer { observation.invalidate() }
        let expired = AsyncTimerSequence(interval: clock.now.duration(to: deadline), clock: clock).prefix(1).map { _ in false }
        return await merge(matched, expired).first { _ in true } ?? false
    }
}
