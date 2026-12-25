internal import AppKit
public import Applications
internal import AsyncAlgorithms
public import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import CoreServices.AE
internal import Encoding
public import Foundation
internal import Processes
internal import Search
internal import Synchronization
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @TaggedEncodable public enum LaunchEvent: Sendable {
    case launched(instance: ApplicationIdentity, identifier: String, created: Bool, replacedOnDisk: Bool)
    case state(state: InstanceState)
    case opened(reply: AppleEventValue)
    case failed(failure: AutomationError)
}

struct LaunchReveal: Sendable {
    let ends: ContinuousClock.Instant

    func next(hidden: Bool, active: Bool, at now: ContinuousClock.Instant) -> (unhides: Bool, watching: Self?) {
        let watches = now < ends
        return (watches && hidden, watches && !hidden && !active ? self : nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SessionRegistry {
    public nonisolated func launch(
        _ installation: Installation, within deadline: Duration? = nil, opening documents: [URL] = [], with parameters: [String: AppleEventValue] = [:], arguments: [String] = [],
        environment: [String: String] = [:], newInstance: Bool = false, activate: Bool = false
    ) -> some AsyncSequence<LaunchEvent, Never> & Sendable {
        let (events, output) = AsyncStream<LaunchEvent>.makeStream()
        let files: AppleEventValue = .list(documents.map { document in document.isFileURL ? .file(document) : .text(document.absoluteString) })
        let opening: [String: AppleEventValue]? = parameters.isEmpty ? nil : parameters.merging(["direct": files]) { _, direct in direct }
        let clock = ContinuousClock()
        let expires = deadline.map { duration in clock.now.advanced(by: duration) }
        let expired = deadline.map { duration in AutomationError.pastReplyDeadline(duration) }
        let lane = Mutex<AsyncStream<LaunchEvent>.Continuation?>(output)
        let emit = { @Sendable (event: LaunchEvent) in lane.withLock { active in _ = active?.yield(event) } }
        let finish = { @Sendable (replies: [LaunchEvent]) in
            switch lane.withLock({ active in active.take() }) {
            case let active?:
                replies.forEach { reply in _ = active.yield(reply) }
                active.finish()
            case nil: ()
            }
        }
        let work = { @Sendable () async -> [LaunchEvent] in
            let launched = await Result { () async throws(AutomationError) -> ApplicationSession? in
                try AutomationError.checkCancellation()
                let running = try AutomationError.catching { try installation.runningInstances }
                switch (newInstance, running.count) {
                case (false, 2...): throw .unmatched(SearchError(subject: "running process", reason: .ambiguous, candidates: running.map(\.process.rawValue).sorted()))
                case (_, _): ()
                }
                let before = Set(running.map(\.process))
                let pids = Set(before.map(\.pid))
                let creates: Bool = newInstance || running.isEmpty
                let start = { () async throws(AutomationError) -> ApplicationSession? in
                    try AutomationError.checkCancellation()
                    let instance = try await AutomationError.catching {
                        try await installation.open(documents: opening.map { _ in [] } ?? documents) { configuration in
                            configuration.activates = activate
                            configuration.promptsUserIfNeeded = false
                            configuration.addsToRecentItems = false
                            configuration.hides = !activate && creates
                            configuration.createsNewApplicationInstance = newInstance
                            configuration.arguments = arguments
                            configuration.environment = environment
                        }
                    }
                    let created = !before.contains(instance.process)
                    let attached = await Result { () async throws(AutomationError) -> ApplicationSession in
                        try AutomationError.checkCancellation()
                        let runsInstalledCode = created ? nil : await Result { () async throws(ApplicationError) in try await instance.process.runsInstalledCode() }[case: \.success]
                        emit(.launched(instance: ApplicationIdentity(instance.process), identifier: installation.identifier, created: created, replacedOnDisk: runsInstalledCode == false))
                        return try await self.session(for: instance)
                    }
                    switch (attached, created && instance.isHidden) {
                    case (.failure, true): _ = instance.application.unhide()
                    case (.success, _), (.failure, false): ()
                    }
                    let session = try attached.get()
                    await session.addOpenCommandDocuments(documents)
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
                        switch element.state {
                        case let state? where state != step.state: emit(.state(state: state))
                        case .some, nil: ()
                        }
                        step = (element.state ?? step.state, element.done)
                    }.first(where: \.done)?.state
                    let requested: Bool? = await !activate && created ? session.reveal() : nil
                    let refusal: AutomationError? =
                        switch requested {
                        case let requested?: await instance.wait(for: \.isHidden, equals: false) ? nil : requested ? .readBack(.bool(true)) : .refused
                        case nil: nil
                        }
                    switch (Task.isCancelled, refusal) {
                    case (true, _): throw .cancelled
                    case (false, let reason?): emit(.failed(failure: reason))
                    case (false, nil): ()
                    }
                    let activated: Result<ApplicationSession.ActivationState, AutomationError>? =
                        await (activate && settled?.running != nil ? Result(catching: { () async throws(AutomationError) in try await session.activate() }) : nil)
                    switch activated {
                    case .failure(let failure)?: emit(.failed(failure: failure))
                    case .success?, nil: ()
                    }
                    let final: InstanceState? = await created || activate ? session.update(reconciling: created) : settled
                    switch final != settled ? final : nil {
                    case let refreshed?: emit(.state(state: refreshed))
                    case nil: ()
                    }
                    return final?.running.flatMap { (activity: InstanceState.Activity) -> ApplicationSession? in activity.prompting ? nil : session }
                }
                let held =
                    try await activate
                    ? nil : self.foregroundGrant.holding(excluding: { application in installation.runs(application) && !(creates && pids.contains(application.processIdentifier)) }, start)
                switch held {
                case nil: return try await start()
                case let hold?:
                    switch hold.released {
                    case let released?: emit(.failed(failure: released))
                    case nil: ()
                    }
                    return try hold.value.get()
                }
            }
            return switch (launched, opening) {
            case (.failure(let failure), _): [.failed(failure: failure)]
            case (.success(let session?), let arguments?):
                await Task.race { () async -> [LaunchEvent] in
                    let sent = await Result { () async throws(AutomationError) -> Result<AppleEventValue, ApplicationError> in
                        let dictionary = try await self.scriptingDictionary(of: installation)
                        let left = expires.map { end in clock.now.duration(to: end) }
                        switch (left, expired) {
                        case (let left?, let expired?) where left <= .zero: throw expired
                        default: try AutomationError.checkCancellation()
                        }
                        return await Result { () async throws(ApplicationError) -> AppleEventValue in
                            try await dictionary.send(
                                .event(class: AEEventClass(kCoreEventClass), id: AEEventID(kAEOpenDocuments)), arguments: arguments,
                                target: NSAppleEventDescriptor(processIdentifier: session.instance.process.pid), within: left)
                        }
                    }
                    return switch sent {
                    case .failure(let failure): [.failed(failure: failure)]
                    case .success(.success(let reply)): [.opened(reply: reply)]
                    case .success(.failure(let failures)): failures.errors.map { failure in .failed(failure: AutomationError.event(failure)) }
                    }
                } against: { () async -> Result<[LaunchEvent], Never>? in
                    await session.states().first { state in state.is(\.exited) || state.running?.prompting == true }.map { state in .success([.state(state: state)]) } ?? .success([])
                }
            case (.success(nil), _), (.success, nil): []
            }
        }
        let launching = Task {
            let replies: [LaunchEvent] =
                switch (expires, expired) {
                case (let end?, let failure?): await Task.withDeadline(in: clock.now.duration(to: end), clock: clock, work) ?? [.failed(failure: failure)]
                case (_, _): await work()
                }
            finish(replies)
        }
        output.onTermination = { _ in launching.cancel() }
        return events
    }
}
