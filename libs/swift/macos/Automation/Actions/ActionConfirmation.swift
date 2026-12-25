internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Processes
internal import Rendering
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {
    struct TextState: Equatable, Sendable {
        let value: AttributeValue.Scalar?
        let characters: Int?
        let selection: Control.TextRange?
        let marked: String?
    }

    func acceptedOutcome(activation: ApplicationSession.ActivationState?, amid changes: AsyncStream<ApplicationSession.Message>) async -> ActionStep.StepOutcome {
        switch await Result(catching: { () async throws(AutomationError) in
            try await settling(
                after: { true },
                { limit async throws(AutomationError) in
                    try await session.next(
                        { change in
                            await session.evidence(of: change, target: target).map { evidence in
                                ActionStep.StepOutcome(proof: .change, activation: activation ?? change[case: \.prompting].flatMap(\.activation), evidence: evidence)
                            }
                        }, in: changes, clock: environment.clock, within: limit)
                })
        }) {
        case .success(let observed): observed ?? ActionStep.StepOutcome(proof: .accepted)
        case .failure(let failure): accessibilityOutcome(failure, fallback: .accepted)
        }
    }

    func confirmAccessibility(_ readBack: ActionStep.ReadBack, seeing changes: AsyncStream<ApplicationSession.Message>) async -> ActionStep.StepOutcome {
        switch await Result(catching: { () async throws(AutomationError) in try await confirm(readBack, through: .accessibility, seeing: changes) }) {
        case .success(let observed): observed
        case .failure(let failure): accessibilityOutcome(failure, fallback: .unanswered)
        }
    }

    private func accessibilityOutcome(_ failure: AutomationError, fallback: ActionStep.StepOutcome.Proof) -> ActionStep.StepOutcome {
        ActionStep.StepOutcome(proof: failure.reason == .system(.noSuchProcess) ? .exit : fallback, tried: [.init(route: .accessibility, failure: failure)])
    }

    func confirm(
        _ readBack: ActionStep.ReadBack, through kind: InputRoute.Kind, seeing events: AsyncStream<ApplicationSession.Message>, valued: AsyncStream<Void>? = nil,
        receipts: AsyncStream<ApplicationSession.EventReceipt>? = nil, shot: (source: Capture.Source, first: CGImage, second: CGImage)? = nil,
        textCheck: (before: TextState, read: @Sendable () async -> TextState?)? = nil, proving: (userData: ClosedRange<Int64>, stateID: Int64)? = nil, received: @Sendable (Bool) -> Void = { _ in }
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let clock = environment.clock
        let receipt = Task { await Result { () async throws(AutomationError) -> Bool in try await session.delivered(proving, in: receipts, clock: clock) } }
        defer { receipt.cancel() }
        let delivered = { @Sendable in
            await withTaskCancellationHandler {
                await receipt.value[case: \.success] == true
            } onCancel: {
                receipt.cancel()
            }
        }
        func arrived() async -> Result<Bool, AutomationError> {
            let arrival = await receipt.value
            received(arrival[case: \.success] == true)
            return arrival
        }
        switch readBack {
        case .posting:
            let local: ActionStep.StepOutcome.Proof = kind == .accessibility ? .accepted : .posted
            return switch await arrived() {
            case .success(true): ActionStep.StepOutcome(proof: .delivered)
            case .success(false): ActionStep.StepOutcome(proof: local)
            case .failure(let failure) where failure.reason == .unansweredMayHaveRun: ActionStep.StepOutcome(proof: local, tried: [ActionStep.StepOutcome.Attempt(route: kind, failure: failure)])
            case .failure(let failure): throw failure
            }
        case .change, .pixels:
            let found: ActionStep.StepOutcome.Evidence? =
                switch readBack {
                case .change:
                    try await settling(after: delivered) { limit async throws(AutomationError) in
                        try await session.next(
                            { (change: InstanceEvent.Change) async -> ActionStep.StepOutcome.Evidence? in await session.evidence(of: change, target: target) }, in: events, clock: clock, within: limit)
                    }
                case .posting, .pixels, .value, .position: nil
                }
            let arrival = await arrived()
            let missing = ActionStep.StepOutcome(proof: .unanswered, tried: [ActionStep.StepOutcome.Attempt(route: kind, failure: arrival[case: \.failure] ?? .init(.noChangeSeen))])
            let textChanged: Bool =
                switch (found, textCheck) {
                case (nil, let check?): (await check.read()).map { after in after != check.before } == true
                case (.some, _), (nil, nil): false
                }
            return switch (found, textChanged, shot) {
            case (let evidence?, _, _): ActionStep.StepOutcome(proof: .change, evidence: evidence)
            case (nil, true, _): ActionStep.StepOutcome(proof: .change, evidence: ActionStep.StepOutcome.Evidence(ref: target.control, change: .value))
            case (nil, false, let shot?):
                switch await Result(catching: { () async throws(AutomationError) in
                    try await AutomationError.catching(as: { (_: any Error) in .cancelled }) { try await clock.sleep(for: readBack.is(\.pixels) ? environment.policy.inputTiming.settle : .zero) }
                    return try await drawn(shot)
                }) {
                case .success(let evidence?): ActionStep.StepOutcome(proof: .change, evidence: evidence)
                case .success(nil): missing
                case .failure(let failure): ActionStep.StepOutcome(proof: .unanswered, tried: [ActionStep.StepOutcome.Attempt(route: kind, failure: failure)])
                }
            case (nil, false, nil): missing
            }
        case .value(let attribute, let before, let after, let masked):
            let read = { @Sendable () async throws(AutomationError) -> AttributeValue.Scalar? in
                try await session.perform(on: target.control) { element throws(AutomationError) in
                    let direct = try element?.value(attribute)?.scalar
                    return switch (attribute, masked, after, direct) {
                    case (.value, false, .text, nil), (.value, false, .text, .text("")): try element?.textViaMarkers().map(AttributeValue.Scalar.text) ?? direct
                    default: direct
                    }
                }
            }
            let first = try await read()
            let awaited: Result<AttributeValue.Scalar?, AutomationError>? =
                try await first.states(after, masked: masked, emptyAllowsNewline: true)
                ? .success(first)
                : settling(after: delivered) { limit async throws(AutomationError) in
                    try await session.next(
                        { (change: InstanceEvent.Change) async -> Result<AttributeValue.Scalar?, AutomationError>? in
                            switch await session.evidence(of: change, target: target) {
                            case .some:
                                switch await Result(catching: read) {
                                case .success(let value) where value.states(after, masked: masked, emptyAllowsNewline: true): .success(value)
                                case .success: nil
                                case .failure(let failure): .failure(failure)
                                }
                            case nil: nil
                            }
                        }, in: events, clock: clock, within: limit)
                }
            let value: AttributeValue.Scalar? =
                switch awaited {
                case let awaited?: try awaited.get()
                case nil: try await read()
                }
            let matches = value.states(after, masked: masked, emptyAllowsNewline: true)
            _ = (matches ? receipt : nil).map { waiting in waiting.cancel() }
            _ = await arrived()
            return switch value {
            case _ where matches: ActionStep.StepOutcome(proof: .value)
            case before: ActionStep.StepOutcome(proof: .unanswered)
            case let value: throw .init(.readBack(value))
            }
        case .position(let before):
            let position = { @Sendable () async throws(AutomationError) -> [Double] in
                try await step.scrolled(.reading, on: session, windowRecords: windowRecords, policy: environment.policy)?.position ?? before
            }
            let reached: [Double]? = try await settling(after: delivered) { limit async throws(AutomationError) in
                try await Task.withDeadline(clock.now.advanced(by: limit), clock: clock) { () async throws(AutomationError) -> [Double] in
                    let values = valued ?? session.notices(of: .valueChanged)
                    let first = try await position()
                    return try await first == before ? values.map { _ in await Result(catching: position) }.first { moved in moved[case: \.success] != before }?.get() ?? before : first
                }
            }
            _ = await arrived()
            let after =
                switch reached {
                case let reached?: reached
                case nil: try await position()
                }
            return ActionStep.StepOutcome(proof: after != before && after.count == before.count ? .value : .unanswered)
        }
    }

    private func settling<Value: Sendable>(
        after arrived: @escaping @Sendable () async -> Bool, _ wait: @escaping @Sendable (Duration) async throws(AutomationError) -> Value?
    ) async throws(AutomationError) -> Value? {
        let (clock, settle, limit) = (environment.clock, environment.policy.inputTiming.settle, session.policy.messagingTimeout)
        let start = clock.now
        let settled = await session.quiescence()
        return try await Task.race(
            { () async throws(AutomationError) -> Value? in try await wait(limit + settle) },
            against: { () async -> Result<Value?, AutomationError>? in
                switch await arrived() {
                case true:
                    _ = await settled.debounce(for: settle, clock: clock).first(where: \.self)
                    return .success(nil)
                case false:
                    return await Result(catching: { () async throws(AutomationError) in
                        try await AutomationError.catching(as: { (_: any Error) in .cancelled }, { try await clock.sleep(until: start.advanced(by: limit), tolerance: .zero) })
                    }).map { _ -> Value? in nil }
                }
            })
    }

    private func drawn(_ shot: (source: Capture.Source, first: CGImage, second: CGImage)) async throws(AutomationError) -> ActionStep.StepOutcome.Evidence? {
        let image = try await session.still(shot.source)
        return try AutomationError.catching(as: AutomationError.Reason.init) { () throws(RenderingError) in try image.drew(after: shot.first, shot.second) }
            ? ActionStep.StepOutcome.Evidence(ref: shot.source[case: \.element], change: .drawn) : nil
    }

    func textState() async -> TextState? {
        await Result { () async throws(AutomationError) in
            try await session.perform(on: target.control) { resolved throws(AutomationError) -> TextState? in
                let aimed: AXUIElement? =
                    switch resolved {
                    case let resolved?: resolved
                    case nil: try AXUIElementCreateApplication(session.instance.process.pid).elements(.focusedUIElement).first
                    }
                return try aimed.map { element throws(AutomationError) in
                    let batch = element.attributeBatch([.subrole, .value, .numberOfCharacters, .selectedTextRange])
                    let values = try element.answered(batch.answer, batch.values) ?? [:]
                    let secure = values[.subrole]?.text == NSAccessibility.Subrole.secureTextField.rawValue
                    let value = secure ? nil : values[.value]?.scalar
                    let characters = values[.numberOfCharacters]?.index
                    let selection = values[.selectedTextRange]?.range.map { range in Control.TextRange(location: range.location, length: range.length) }
                    let marked = try !secure && (value == nil || value == .text("")) && (characters == nil || characters == 0) ? element.textViaMarkers() : nil
                    return TextState(value: value, characters: characters, selection: selection, marked: marked)
                }
            }
        }[case: \.success].flatMap(\.self)
    }
}
