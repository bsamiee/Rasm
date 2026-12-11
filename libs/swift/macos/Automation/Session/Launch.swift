internal import AppKit
package import AppleEvents
package import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
package import Errors
package import Foundation
package import Processes
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable
package enum LaunchEvent: Encodable, Sendable {
    // --- [CASES]

    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: DomainError<AutomationReason>)

    // --- [ENCODING]

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case instance, identifier, created, replacedOnDisk, state, reply, failure
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
            case .launched(let instance, let identifier, let created, let replacedOnDisk):
                try fields.encode("launched", forKey: .tag)
                try fields.encode(instance, forKey: .instance)
                try fields.encode(identifier, forKey: .identifier)
                try fields.encode(created, forKey: .created)
                try fields.encode(replacedOnDisk, forKey: .replacedOnDisk)
            case .state(let state):
                try fields.encode("state", forKey: .tag)
                try fields.encode(state, forKey: .state)
            case .opened(let reply):
                try fields.encode("opened", forKey: .tag)
                try fields.encode(reply, forKey: .reply)
            case .failed(let failure):
                try fields.encode("failed", forKey: .tag)
                try fields.encode(EncodedError(error: failure, search: .nest), forKey: .failure)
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
    ) async throws(DomainError<AutomationReason>) -> (session: ApplicationSession, settled: InstanceState?) {
        let running =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in try RunningApplication.all(matching: installation.runs) }) {
                case .success(let applications): applications
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        let before: Set<pid_t> = Set(running.map(\.process.pid))
        let creates: Bool = newInstance || running.isEmpty
        let hold = try await sessions.foregroundGrant.holding(
            excluding: { application in installation.runs(application) && !(creates && before.contains(application.processIdentifier)) },
            { () async throws(DomainError<AutomationReason>) -> (session: ApplicationSession, settled: InstanceState?) in
                let instance =
                    switch await Result(catching: { () async throws(DomainError<ApplicationReason>) in
                        try await ApplicationLaunch.open(installation, documents: documents) { configuration in
                            configuration.hides = creates
                            configuration.createsNewApplicationInstance = newInstance
                            configuration.arguments = arguments
                            configuration.environment = environment
                        }
                    }) {
                        case .success(let application): application
                        case .failure(let error): throw DomainError<AutomationReason>(error)
                    }
                let created: Bool = !before.contains(instance.process.pid)
                let session = try await sessions.session(for: instance)
                let replacedOnDisk: Bool =
                    !created
                    && Result { () throws(DomainError<TrustReason>) in try instance.runsInstalledCode() } == .success(false)
                output.yield(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: replacedOnDisk))
                let launches = AsyncStream<Void> { continuation in
                    let task = Task {
                        if await instance.wait(for: \.isFinishedLaunching, equals: true) {
                            continuation.yield()
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
                let states = chain(
                    await session.states().removeDuplicates().map { state -> (state: InstanceState, ready: Bool)? in (state, false) },
                    [(state: InstanceState, ready: Bool)?.none].async,
                )
                let ready = launches.map { () async -> (state: InstanceState, ready: Bool)? in (await session.update(), true) }
                var settled: InstanceState?
                for await element in merge(states, ready) {
                    guard case (let state, let finished)? = element else { break }
                    if state != settled { output.yield(.state(state: state)) }
                    settled = state
                    let reported: Bool = state[case: \.exited].map { ended in ended.report != nil || ended.exit.producesReport == false } == true
                    if finished || reported || state.is(\.failed) || state[case: \.running]?.prompting.isEmpty == false { break }
                }
                if creates, let requested = await session.reveal() {
                    let unhidden: Bool = await instance.wait(for: \.isHidden, equals: false)
                    if !unhidden {
                        output.yield(.failed(failure: DomainError<AutomationReason>(subject: "Unhiding \(installation.name)", reason: requested ? .readBack(.bool(true)) : .refused)))
                    }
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
        within deadline: Duration? = nil,
        opening documents: [URL] = [],
        with parameters: [String: AppleEventValue] = [:],
        arguments: [String] = [],
        environment: [String: String] = [:],
        newInstance: Bool = false,
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let launching = Task {
            defer { output.finish() }
            let launched = await Result { () async throws(DomainError<AutomationReason>) in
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
                    switch await Result(catching: { () async throws(DomainError<AutomationReason>) in try await dictionaries.dictionary(of: installation) }) {
                        case .failure(let failure):
                            return [.failed(failure: failure)]
                        case .success(let dictionary):
                            let reply = await Result { () async throws(AggregateError<DomainError<AppleEventReason>>) in
                                try await dictionary.send(
                                    .code(UInt64(kCoreEventClass) << 32 | UInt64(kAEOpenDocuments)),
                                    arguments: parameters.merging(["direct": files]) { _, documents in documents },
                                    target: NSAppleEventDescriptor(processIdentifier: session.instance.process.pid),
                                    within: deadline,
                                )
                            }
                            return switch reply {
                                case .success(let value): [.opened(reply: value)]
                                case .failure(let failures): failures.errors.map { failure in .failed(failure: DomainError<AutomationReason>(subject: installation.name, reason: .event(failure))) }
                            }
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
