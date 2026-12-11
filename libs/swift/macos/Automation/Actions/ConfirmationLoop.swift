internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Errors
internal import Imaging
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    // --- [CONFIRMATION]

    struct ConfirmationLoop<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
        let session: ApplicationSession
        let target: ApplicationSession.ActionTarget
        let pictured: Int?
        let description: String
        let reading: @Sendable (NSAccessibility.Attribute) async throws(DomainError<AutomationReason>) -> AttributeValue.Scalar?
        let scrolling:
            @Sendable (Scrolling) async throws(DomainError<AutomationReason>) -> (
                window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?
            )?
        let clock: ClockType

        private var heard: @Sendable (InstanceEvent.Change) async -> StepOutcome.Evidence? {
            { change in await session.evidence(of: change, target: target) }
        }

        private func drew(_ pictured: Int, after stills: (first: CGImage, second: CGImage)) async throws(DomainError<AutomationReason>) -> Bool {
            let image = try await session.still(pictured)
            do throws(DomainError<ImagingReason>) {
                return try image.drew(after: stills.first, stills.second)
            } catch {
                throw DomainError<AutomationReason>(error)
            }
        }

        func confirm(
            _ readBack: ReadBack,
            _ events: some AsyncSequence<ApplicationSession.Message, Never> & Sendable,
            _ kind: InputRoute.Kind,
            _ values: AsyncStream<Void>?,
            _ stills: (first: CGImage, second: CGImage)?,
            _ fallback: Bool,
            _ processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)?,
            _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?,
        ) async throws(DomainError<AutomationReason>) -> (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) {
            let started = clock.now
            let delivered: Bool = try await session.delivered(proving, in: processed?.reports, clock: clock)
            let idles: AsyncStream<ApplicationSession.Processed>? = delivered && processed?.idling == true ? processed?.reports : nil
            let undrawn: StepOutcome.Proof =
                switch (kind, delivered) {
                    case (.accessibility, _): .accepted
                    case (_, true): .delivered
                    case (_, false): .posted
                }
            switch readBack {
                case .posting: return (undrawn, nil, nil)
                case .change:
                    let deadline = started.advanced(by: session.policy.messagingTimeout)
                    let found: StepOutcome.Evidence? =
                        if let pictured, let stills, let idles {
                            try await Task.race(
                                { () async throws(DomainError<AutomationReason>) -> StepOutcome.Evidence? in
                                    try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline))
                                },
                                until: { () async -> Result<StepOutcome.Evidence?, DomainError<AutomationReason>>? in
                                    let idleResult = await Result { () async throws(DomainError<AutomationReason>) in
                                        try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                                    }
                                    guard case .success(true) = idleResult else { return nil }
                                    let drawnResult = await Result { () async throws(DomainError<AutomationReason>) in
                                        try await drew(pictured, after: stills)
                                    }
                                    return if case .success(true) = drawnResult { .success(StepOutcome.Evidence(ref: pictured, change: .drawn)) } else { nil }
                                },
                            )
                        } else {
                            try await session.next(heard, in: events, clock: clock)
                        }
                    if let found { return (.change, found, nil) }
                    let drawn: Result<Bool, DomainError<AutomationReason>>? =
                        if let pictured, let stills {
                            await Result { () async throws(DomainError<AutomationReason>) in try await drew(pictured, after: stills) }
                        } else {
                            nil
                        }
                    switch (drawn, fallback) {
                        case (.success(true), _): return (.change, StepOutcome.Evidence(ref: pictured, change: .drawn), nil)
                        case (_, true): throw DomainError<AutomationReason>(subject: "\(kind)", reason: .noChangeSeen)
                        case (.failure(let failure), false): return (undrawn, nil, StepOutcome.Attempt(route: kind, failure: failure))
                        case (.success(false), false), (.none, false): return (undrawn, nil, nil)
                    }
                case .value(let attribute, let before, let after, let masked):
                    let deadline = started.advanced(by: session.policy.messagingTimeout)
                    let idled: Bool = try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                    var read = try await reading(attribute)
                    while !idled, read?.states(after, masked: masked) != true, clock.now < deadline {
                        guard try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline)) != nil else { break }
                        read = try await reading(attribute)
                    }
                    switch (read?.states(after, masked: masked) == true, read == before) {
                        case (true, _): return (.value, nil, nil)
                        case (false, true): return (undrawn, nil, nil)
                        case (false, false): throw DomainError<AutomationReason>(subject: "\(attribute.rawValue) after \(description)", reason: .readBack(read))
                    }
                case .position(let before):
                    let reached: [Double]? = try await Task.withTimeout(session.policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> [Double] in
                        let first: [Double] = try await scrolling(.reading)?.position ?? before
                        let idled: Bool = try await first == before ? session.drained(idles, clock: clock, within: session.policy.messagingTimeout) : false
                        let settled: [Double] = try await idled ? scrolling(.reading)?.position ?? before : first
                        guard settled == before, let values else { return settled }
                        let noticed: Result<[Double], DomainError<AutomationReason>>? = await values.map { _ async -> Result<[Double], DomainError<AutomationReason>> in
                            await Result { () async throws(DomainError<AutomationReason>) in try await scrolling(.reading)?.position ?? before }
                        }.first { read -> Bool in read[case: \.success] != before }
                        return try noticed?.get() ?? before
                    }
                    let after: [Double] = reached ?? before
                    let moved: Bool = after != before && after.count == before.count
                    return (moved ? .value : undrawn, nil, nil)
            }
        }
        func resolve(
            _ prepared: ReadyStep,
            in changes: some AsyncSequence<ApplicationSession.Message, Never> & Sendable,
        ) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let asked: ApplicationSession.ActivationState?? =
                switch prepared.planned.plan {
                    case .proven(.accepted):
                        try await Task.withTimeout(session.policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> ApplicationSession.ActivationState? in
                            let subject = "waiting on \(session.instance.displayName)"
                            for await message in changes {
                                switch message {
                                    case .event(let event):
                                        if await session.evidence(of: event.change, target: target) != nil {
                                            return event.change[case: \.prompting].flatMap(\.activation)
                                        }
                                    case .failure(let failure): throw failure
                                    case .state(.failed(let failure)): throw failure
                                    case .state(.exited): throw DomainError<AutomationReason>(subject: subject, reason: .system(.noSuchProcess))
                                    case .state, .observation: continue
                                }
                            }
                            return nil
                        }
                    case .proven, .answered, .opening, .posting: nil
                }
            let confirmed: (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) =
                switch prepared.planned.plan {
                    case .proven(let proof): (asked == nil ? proof : .change, nil, nil)
                    case .answered(let readBack): try await confirm(readBack, changes, .accessibility, nil, nil, false, nil, nil)
                    case .opening, .posting: (.change, nil, nil)
                }
            return StepOutcome(
                proof: confirmed.proof,
                tried: prepared.planned.tried + [confirmed.note].compactMap(\.self),
                activation: prepared.activation ?? asked.flatMap(\.self),
                scrolled: prepared.revealed,
                resolved: prepared.resolution,
                evidence: confirmed.evidence,
                openedContainer: prepared.openedContainer,
                restored: prepared.unrestored,
            )
        }
    }
}
