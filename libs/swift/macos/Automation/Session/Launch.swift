internal import AppKit
package import AppleEvents
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
package import Errors
internal import Foundation
package import Processes
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable package enum LaunchEvent: Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: DomainError<AutomationReason>)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SessionRegistry {
    package nonisolated func launch(
        _ installation: Installation, within deadline: Duration? = nil, opening documents: [URL] = [], with parameters: [String: AppleEventValue] = [:], arguments: [String] = [],
        environment: [String: String] = [:], newInstance: Bool = false
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let opening: [String: AppleEventValue]? =
            parameters.isEmpty ? nil : parameters.merging(["direct": .list(documents.map { document in document.isFileURL ? .file(document) : .text(document.absoluteString) })]) { _, files in files }
        let launching = Task {
            let launched = await Result { () async throws(DomainError<AutomationReason>) -> (session: ApplicationSession, settled: InstanceState?) in
                let running = try DomainError<AutomationReason>.catching { try RunningApplication.all(matching: installation.runs) }
                let before: Set<pid_t> = Set(running.map(\.process.pid))
                let creates: Bool = newInstance || running.isEmpty
                let hold = try await foregroundGrant.holding(excluding: { application in installation.runs(application) && !(creates && before.contains(application.processIdentifier)) }) {
                    () async throws(DomainError<AutomationReason>) -> (session: ApplicationSession, settled: InstanceState?) in
                    let instance = try await DomainError<AutomationReason>.catching {
                        try await installation.open(documents: opening == nil ? documents : []) { configuration in
                            configuration.hides = creates
                            configuration.createsNewApplicationInstance = newInstance
                            configuration.arguments = arguments
                            configuration.environment = environment
                        }
                    }
                    let created: Bool = !before.contains(instance.process.pid)
                    let session = try await self.session(for: instance)
                    await session.addOpenCommandDocuments(documents)
                    let replacedOnDisk: Bool = !created && Result { () throws(DomainError<TrustReason>) in try CodeSignature.runsInstalledCode(instance.process) } == .success(false)
                    output.yield(.launched(instance: instance.process, identifier: installation.identifier, created: created, replacedOnDisk: replacedOnDisk))
                    let states = chain(
                        await session.states().removeDuplicates().map { state -> (state: InstanceState, done: Bool)? in
                            switch state {
                            case .running(let activity): (state, activity.prompting)
                            case .failed: (state, true)
                            case .exited(let termination): (state, termination.report != nil || termination.exit.producesReport == false)
                            }
                        }, [(state: InstanceState, done: Bool)?.none].async)
                    let ready = [()].async.filter { _ in await instance.wait(for: \.isFinishedLaunching, equals: true) }.map { _ -> (state: InstanceState, done: Bool)? in
                        (await session.update(), true)
                    }
                    let settled: InstanceState? = await merge(states, ready).reductions(into: (state: InstanceState?.none, done: false)) { step, element in
                        _ = element.flatMap { element in element.state == step.state ? nil : element.state }.map { state in output.yield(.state(state: state)) }
                        step = element.map { element in (element.state, element.done) } ?? (step.state, true)
                    }.first(where: \.done)?.state
                    let requested: Bool? = await creates ? session.reveal() : nil
                    let refusal: DomainError<AutomationReason>? =
                        switch requested {
                        case let requested?:
                            await instance.wait(for: \.isHidden, equals: false)
                                ? nil : DomainError<AutomationReason>(subject: "Unhiding \(installation.name)", reason: requested ? .readBack(.bool(true)) : .refused)
                        case nil: nil
                        }
                    _ = refusal.map { refusal in output.yield(.failed(failure: refusal)) }
                    return (session, settled)
                }
                _ = hold.released.map { released in output.yield(.failed(failure: released)) }
                return try hold.value.get()
            }
            let replies: [LaunchEvent] =
                switch (launched, opening) {
                case (.failure(let failure), _): [.failed(failure: failure)]
                case (.success(let (session, settled)), let arguments?) where settled?.running?.prompting == false:
                    await Task.race { () async -> [LaunchEvent] in
                        switch await Result(catching: { () async throws(DomainError<AutomationReason>) in try await self.dictionaries.dictionary(of: installation) }) {
                        case .failure(let failure): [.failed(failure: failure)]
                        case .success(let dictionary):
                            switch await Result(catching: { () async throws(AggregateError<DomainError<AppleEventReason>>) in
                                try await dictionary.send(
                                    .code(UInt64(kCoreEventClass) << 32 | UInt64(kAEOpenDocuments)), arguments: arguments,
                                    target: NSAppleEventDescriptor(processIdentifier: session.instance.process.pid), within: deadline)
                            }) {
                            case .success(let reply): [.opened(reply: reply)]
                            case .failure(let failures): failures.errors.map { failure in .failed(failure: DomainError<AutomationReason>(subject: installation.name, reason: .event(failure))) }
                            }
                        }
                    } against: { () async -> [LaunchEvent] in
                        await session.states().first { state in state.is(\.exited) || state.running?.prompting == true }.map { state in [LaunchEvent.state(state: state)] } ?? []
                    }
                case (.success, _): []
                }
            replies.forEach { reply in _ = output.yield(reply) }
            output.finish()
        }
        output.onTermination = { _ in launching.cancel() }
        return events
    }
}
