internal import AppKit
internal import AppleEvents
internal import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
internal import Errors
internal import Foundation
internal import Processes
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@CasePathable @TaggedEncodable enum LaunchEvent: Sendable {
    case launched(instance: ProcessInstance, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: DomainError<AutomationReason>)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SessionRegistry {
    nonisolated func launch(
        _ installation: Installation, within deadline: Duration? = nil, opening documents: [URL] = [], with parameters: [String: AppleEventValue] = [:], arguments: [String] = [],
        environment: [String: String] = [:], newInstance: Bool = false
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let files: AppleEventValue = .list(documents.map { document in document.isFileURL ? .file(document) : .text(document.absoluteString) })
        let opening: [String: AppleEventValue]? = parameters.isEmpty ? nil : parameters.merging(["direct": files]) { _, direct in direct }
        let launching = Task {
            let launched = await Result { () async throws(DomainError<AutomationReason>) -> ApplicationSession? in
                let running = try DomainError<AutomationReason>.catching { try RunningApplication.all(matching: installation.runs) }
                let before: Set<pid_t> = Set(running.map(\.process.pid))
                let creates: Bool = newInstance || running.isEmpty
                let hold = try await foregroundGrant.holding(excluding: { application in installation.runs(application) && !(creates && before.contains(application.processIdentifier)) }) {
                    () async throws(DomainError<AutomationReason>) -> ApplicationSession? in
                    let instance = try await DomainError<AutomationReason>.catching {
                        try await installation.open(documents: opening.map { _ in [] } ?? documents) { configuration in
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
                    let unsettled: (state: InstanceState?, done: Bool) = (nil, false)
                    let states = chain(
                        await session.states().removeDuplicates().map { (state: InstanceState) -> (state: InstanceState?, done: Bool) in
                            switch state {
                            case .running(let activity): (state, activity.prompting)
                            case .failed: (state, true)
                            case .exited(let termination): (state, !termination.reportPending)
                            }
                        }, [(state: InstanceState?.none, done: true)].async)
                    let finished = [()].async.filter { _ in await instance.wait(for: \.isFinishedLaunching, equals: true) }.map { _ -> (state: InstanceState?, done: Bool) in
                        (await session.update(), true)
                    }
                    let settled: InstanceState? = await merge(states, finished).reductions(into: unsettled) {
                        (step: inout (state: InstanceState?, done: Bool), element: (state: InstanceState?, done: Bool)) in
                        _ = element.state.flatMap { (state: InstanceState) -> InstanceState? in state == step.state ? nil : state }.map { state in output.yield(.state(state: state)) }
                        step = (element.state ?? step.state, element.done)
                    }.first(where: \.done)?.state
                    let requested: Bool? = await creates ? session.reveal() : nil
                    let unhiding: AutomationReason? = requested.map { (requested: Bool) -> AutomationReason in requested ? .readBack(.bool(true)) : .refused }
                    let refusal: AutomationReason? = await [unhiding].async.compacted().first { _ in await !instance.wait(for: \.isHidden, equals: false) }
                    _ = refusal.map { reason in output.yield(.failed(failure: DomainError<AutomationReason>(subject: "Unhiding \(installation.name)", reason: reason))) }
                    return settled?.running.flatMap { (activity: InstanceState.Activity) -> ApplicationSession? in activity.prompting ? nil : session }
                }
                _ = hold.released.map { released in output.yield(.failed(failure: released)) }
                return try hold.value.get()
            }
            let replies: [LaunchEvent] =
                switch (launched, opening) {
                case (.failure(let failure), _): [.failed(failure: failure)]
                case (.success(let session?), let arguments?):
                    await Task.race { () async -> [LaunchEvent] in
                        let sent = await Result { () async throws(DomainError<AutomationReason>) -> Result<AppleEventValue, AggregateError<DomainError<AppleEventReason>>> in
                            let dictionary = try await self.dictionaries.dictionary(of: installation)
                            return await Result { () async throws(AggregateError<DomainError<AppleEventReason>>) -> AppleEventValue in
                                try await dictionary.send(
                                    .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenDocuments)), arguments: arguments,
                                    target: NSAppleEventDescriptor(processIdentifier: session.instance.process.pid), within: deadline)
                            }
                        }
                        return switch sent {
                        case .failure(let failure): [.failed(failure: failure)]
                        case .success(.success(let reply)): [.opened(reply: reply)]
                        case .success(.failure(let failures)): failures.errors.map { failure in .failed(failure: DomainError<AutomationReason>(subject: installation.name, reason: .event(failure))) }
                        }
                    } against: { () async -> [LaunchEvent] in
                        await session.states().first { state in state.is(\.exited) || state.running?.prompting == true }.map { state in [LaunchEvent.state(state: state)] } ?? []
                    }
                case (.success(nil), _), (.success, nil): []
                }
            replies.forEach { reply in _ = output.yield(reply) }
            output.finish()
        }
        output.onTermination = { _ in launching.cancel() }
        return events
    }
}
