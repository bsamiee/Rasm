internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Imaging
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep.Delivery {
    struct TextState: Sendable {
        let element: Element
        let value: AttributeScalar?
        let characters: Int?
        let selection: Range<Int>?

        func change(from before: Self, ignoringSelection: Bool) -> ActionStep.StepOutcome.Evidence.Change? {
            func differs<Value: Equatable>(_ field: KeyPath<Self, Value?>) -> Bool {
                switch (before[keyPath: field], self[keyPath: field]) {
                case (let first?, let last?): first != last
                default: false
                }
            }
            return switch element {
            case before.element where differs(\.value) || differs(\.characters): .value
            case before.element where !ignoringSelection && differs(\.selection): .selection
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Delivery {

    // --- [ACTION_RESULTS]

    func acceptedOutcome(activation: ApplicationSession.ActivationState?, amid changes: AsyncStream<ApplicationSession.Message>) async -> ActionStep.StepOutcome {
        switch await Result(catching: { () async throws(AutomationError) in
            try await settling(
                after: { true },
                { limit async throws(AutomationError) in
                    try await session.next(
                        { message in
                            await session.evidence(of: message, target: target).map { evidence in
                                ActionStep.StepOutcome(proof: .change, activation: activation ?? message.event?.change.prompting?.activation, evidence: evidence)
                            }
                        }, in: changes, clock: environment.clock, within: limit)
                })
        }) {
        case .success(let observed): observed ?? ActionStep.StepOutcome(proof: .accepted)
        case .failure(let failure): accessibilityOutcome(failure, fallback: .accepted)
        }
    }

    func confirmAccessibility(_ readBack: ActionStep.ReadBack, seeing changes: AsyncStream<ApplicationSession.Message>, uncertain: Bool = false) async -> ActionStep.StepOutcome {
        let evidence: ActionStep.ReadBack =
            switch readBack {
            case .posting where uncertain: .change
            default: readBack
            }
        let result =
            switch await Result(catching: { () async throws(AutomationError) in try await confirm(evidence, through: .accessibility, seeing: changes) }) {
            case .success(let outcome): outcome
            case .failure(let failure): accessibilityOutcome(failure, fallback: .unanswered)
            }
        return switch uncertain {
        case true: result.with { $0.tried.insert(.accessibility(.unansweredMayHaveRun), at: 0) }
        case false: result
        }
    }

    private func accessibilityOutcome(_ failure: AutomationError, fallback: ActionStep.StepOutcome.Proof) -> ActionStep.StepOutcome {
        ActionStep.StepOutcome(proof: failure == .system(.noSuchProcess) ? .exit : fallback, observationFailure: failure)
    }

    func confirm(
        _ readBack: ActionStep.ReadBack, through kind: InputRoute.Kind, seeing events: AsyncStream<ApplicationSession.Message>, valued: AsyncStream<Void>? = nil,
        shot: (source: Capture.Source, first: CGImage, second: CGImage)? = nil, textCheck: TextState? = nil, ignoringFocusAndSelection: Bool = false,
        delivered: @escaping @Sendable () async -> Bool = { true }
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let clock = environment.clock
        switch readBack {
        case .posting where kind == .accessibility: return .init(proof: .accepted)
        case .posting: return .init(proof: .posted)
        case .change, .pixels:
            let found: ActionStep.StepOutcome.Evidence? =
                switch readBack {
                case .change:
                    try await settling(after: delivered) { limit async throws(AutomationError) in
                        try await session.next(
                            { (message: ApplicationSession.Message) async -> ActionStep.StepOutcome.Evidence? in
                                let evidence = await session.evidence(of: message, target: target)
                                return switch (ignoringFocusAndSelection, evidence?.change) {
                                case (true, .focused), (true, .selection): nil
                                default: evidence
                                }
                            }, in: events, clock: clock, within: limit)
                    }
                case .posting, .pixels, .value, .position: nil
                }
            let missing = ActionStep.StepOutcome(proof: .unanswered, observationFailure: .noChangeSeen)
            let textChange: Result<ActionStep.StepOutcome.Evidence.Change?, AutomationError>? =
                switch (found, textCheck) {
                case (nil, let before?): await textState().map { $0?.change(from: before, ignoringSelection: ignoringFocusAndSelection) }
                case (.some, _), (nil, nil): nil
                }
            let observed: ActionStep.StepOutcome =
                switch (found, textChange, shot) {
                case (let evidence?, _, _): .init(proof: .change, evidence: evidence)
                case (nil, .success(let change?)?, _): .init(proof: .change, evidence: .init(ref: await session.number(of: target.control), change: change))
                case (nil, _, let shot?):
                    switch await Result(catching: { () async throws(AutomationError) in
                        try await AutomationError.catching { try await clock.sleep(for: readBack.pixels != nil ? environment.policy.inputTiming.settle : .zero) }
                        return try await drawn(shot)
                    }) {
                    case .success(let evidence?): .init(proof: .change, evidence: evidence)
                    case .success(nil): missing
                    case .failure(let failure): .init(proof: .unanswered, observationFailure: failure)
                    }
                case (nil, _, nil): missing
                }
            return observed.with { $0.observationFailure = AutomationError([$0.observationFailure, textChange?[case: \.failure]]) }
        case .value(let element, let attribute, let before, let after, let increment, let emptyAllowsNewline):
            let matches = { @Sendable (value: AttributeScalar?) in value.states(after, within: increment, emptyAllowsNewline: emptyAllowsNewline) }
            let read = { @Sendable () async throws(AutomationError) -> AttributeScalar? in
                try await AutomationError.catching {
                    let request = ElementSnapshotRequest(attributes: [attribute], retryingOmissions: true, excludingProtectedContent: true)
                    let sample = try await element.snapshot(request).readableContent
                    let value = try sample.observations.first { $0.name == attribute }?.observation.value(process: element.process?.pid)
                    let direct: AttributeScalar? =
                        switch after {
                        case .bool: value?.flag.map(AttributeScalar.bool)
                        default: value?.scalar
                        }
                    return switch (attribute, after, direct) {
                    case (.value, .text, nil), (.value, .text, .text("")): try await element.access { raw throws(AccessibilityError) in try raw.textViaMarkers().map(AttributeScalar.text) } ?? direct
                    case (.value, .text(let goal), .text(let text)) where !goal.isEmpty && text.unicodeScalars.contains(where: { Int($0.value) == NSTextAttachment.character }):
                        switch try await element.hasToken(goal, budget: session.policy.walkBudget) {
                        case true: after
                        case false: direct
                        }
                    default: direct
                    }
                }
            }
            let first = try await read()
            let awaited: Result<AttributeScalar?, AutomationError>? =
                try await matches(first)
                ? .success(first)
                : settling(after: delivered) { limit async throws(AutomationError) in
                    try await session.next(
                        { (message: ApplicationSession.Message) async -> Result<AttributeScalar?, AutomationError>? in
                            switch await session.evidence(of: message, target: target) {
                            case .some:
                                switch await Result(catching: read) {
                                case .success(let value) where matches(value): .success(value)
                                case .success: nil
                                case .failure(let failure): .failure(failure)
                                }
                            case nil: nil
                            }
                        }, in: events, clock: clock, within: limit)
                }
            let value: AttributeScalar? =
                switch awaited {
                case let awaited?: try awaited.get()
                case nil: try await read()
                }
            return switch value {
            case _ where matches(value): ActionStep.StepOutcome(proof: .value)
            case before: ActionStep.StepOutcome(proof: .unanswered)
            case let value: throw .readBack(value)
            }
        case .position(let area):
            let reached: ActionStep.StepOutcome.Proof? = try await settling(after: delivered) { limit async throws(AutomationError) in
                try await Task.withDeadline(in: limit, clock: clock) { () async throws(AutomationError) -> ActionStep.StepOutcome.Proof? in
                    let values = valued ?? session.notices(of: .valueChanged)
                    let movement = values.map { _ in await Result { () async throws(AutomationError) in try await area.movement() } }
                    return switch try await area.movement() {
                    case let proof?: proof
                    case nil: try await movement.first { $0 != .success(nil) }?.get()
                    }
                }.flatMap(\.self)
            }
            return switch reached {
            case let proof?: .init(proof: proof)
            case nil: try await .init(proof: area.movement() ?? .unanswered)
            }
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
                    return await Result(catching: { () async throws(AutomationError) in try await AutomationError.catching { try await clock.sleep(until: start.advanced(by: limit), tolerance: .zero) }
                        }).map { _ -> Value? in nil }
                }
            })
    }

    private func drawn(_ shot: (source: Capture.Source, first: CGImage, second: CGImage)) async throws(AutomationError) -> ActionStep.StepOutcome.Evidence? {
        let image = try await session.still(shot.source)
        switch [shot.first, shot.second].allSatisfy({ $0.width == image.width && $0.height == image.height }) {
        case false: throw .readBack(nil)
        case true: break
        }
        return switch try await AutomationError.catching({ try await image.drew(after: shot.first, shot.second) }) {
        case true: ActionStep.StepOutcome.Evidence(ref: await session.number(of: shot.source.element), change: .drawn)
        case false: nil
        }
    }

    // --- [TEXT_STATE]

    func textState() async -> Result<TextState?, AutomationError> {
        await Result { () async throws(AutomationError) -> TextState? in
            let selected: Element? =
                switch target.control {
                case let control?: try await session.actionElement(control)
                case nil: try await AutomationError.catching { try await session.applicationRoot.observations(\.focusedUIElement).available() }
                }
            return try await AutomationError.catching {
                switch selected {
                case nil: return nil
                case let selected?:
                    return try await selected.access { element throws(AccessibilityError) in
                        let attributes = try element.attributes(InterfaceQuery.protectionAttributes + [.value, .numberOfCharacters, .selectedTextRange]).answered()
                        let characters = try attributes.value(.numberOfCharacters)?.index
                        let protected = try attributes.isProtected()
                        let selection: Range<Int>? =
                            switch (try attributes.value(.selectedTextRange)?.characterRange, protected) {
                            case (nil, false): try selected.textMarkerRange(on: element).flatMap { markers throws(AccessibilityError) in try selected.textOffsets(of: markers, on: element) }
                            case (let range, _): range
                            }
                        let value = try attributes.value(.value)?.scalar
                        let content: AttributeScalar? =
                            switch (protected, value, characters) {
                            case (true, _, _): nil
                            case (false, nil, nil), (false, nil, 0?), (false, .text("")?, nil), (false, .text("")?, 0?): try element.textViaMarkers().map(AttributeScalar.text) ?? value
                            case (false, _, _): value
                            }
                        return TextState(element: selected, value: content, characters: characters, selection: selection)
                    }
                }
            }
        }
    }
}

extension Element {
    fileprivate func hasToken(_ text: String, budget: Int) async throws(AutomationError) -> Bool {
        let request = ElementSnapshotRequest(attributes: [.value, .title], retryingOmissions: true, excludingProtectedContent: true)
        do throws(AccessibilityError) {
            let found = try await traverse(budget: budget).firstReading { event async throws(AccessibilityError) -> Bool? in
                switch event {
                case .element(let child, _):
                    let token = try await child.snapshot(request)
                    let value = try token.observations.first { $0.name == .value }?.observation.value(process: child.process?.pid)
                    return switch value?.string ?? token.text(.title) {
                    case text? where token.canDisclose: true
                    default: nil
                    }
                case .failure(_, let error): throw error
                case .limit: return nil
                }
            }
            return found == true
        } catch { throw AutomationError(error) }
    }
}

extension AttributeScalar {
    func states(_ asked: Self, within step: Double? = nil, masked: Bool = false, emptyAllowsNewline: Bool = false) -> Bool {
        switch (self, asked) {
        case (_, .text) where masked: return false
        case (.text(let shown), .text("")) where emptyAllowsNewline: return shown.trimmingCharacters(in: .newlines).isEmpty
        case (.text(let shown), .text(let goal)) where shown != goal && URL(string: goal)?.scheme.map(["http", "https"].contains) == true:
            return URL(string: goal).flatMap { (written: URL) -> Bool? in
                URL(string: "\(written.scheme ?? "")://\(shown)").map { (displayed: URL) -> Bool in
                    let paths: [[String]] = [written, displayed].map { url in url.pathComponents.filter { component in component != "/" } }
                    let parts: [[String?]] = [written, displayed].map { url in [url.host(), url.query(), url.fragment()] }
                    return written.port == displayed.port && written.user() == displayed.user() && written.password() == displayed.password() && paths[0] == paths[1] && parts[0] == parts[1]
                }
            } == true
        case (.number(0), .bool(let flag)): return !flag
        case (.number(1), .bool(let flag)): return flag
        case (.number, .text), (_, .number):
            return switch (number, asked.number, step) {
            case (let shown?, let goal?, let step?) where step > 0: abs(shown - goal) < step
            case (let shown?, let goal?, _): shown == goal
            default: false
            }
        default: return self == asked
        }
    }
}

extension AttributeScalar? {
    func states(_ asked: AttributeScalar, within step: Double? = nil, masked: Bool = false, emptyAllowsNewline: Bool = false) -> Bool {
        map { $0.states(asked, within: step, masked: masked, emptyAllowsNewline: emptyAllowsNewline) } ?? false
    }
}

extension ActionStep.PressExpectation {
    func changed(by action: NSAccessibility.Action, on element: Element) async throws(AccessibilityError) -> Bool {
        let evidence: [(NSAccessibility.Attribute, Bool)] = [(.menuItemMarkChar, beforeMark != nil), (.value, beforeValue != nil)]
        let names = evidence.filter { $0.1 }.map { $0.0 }
        return switch (action, names.isEmpty) {
        case (.press, false): try await changed(on: element, reading: names)
        default: false
        }
    }

    private func changed(on element: Element, reading names: [NSAccessibility.Attribute]) async throws(AccessibilityError) -> Bool {
        let read = try await element.snapshot(.init(attributes: names, retryingOmissions: true, excludingProtectedContent: true))
        let mark = read.observations.first { $0.name == .menuItemMarkChar }?.observation
        switch (read.canDisclose, beforeMark, mark) {
        case (false, _, _): return false
        case (true, .value(.text(let before))?, .value(.text(let after))?) where before != after: return true
        case (true, .refused(.noValue)?, .value(.text(let after))?) where !after.isEmpty: return true
        case (true, .value(.text(let before))?, .refused(.noValue)?) where !before.isEmpty: return true
        default:
            let value = try read.observations.first { $0.name == .value }?.observation.value(process: element.process?.pid)?.scalar
            switch (beforeValue, value) {
            case (let before?, let after?) where before != after: return true
            default:
                _ = try mark?.value(process: element.process?.pid)
                return false
            }
        }
    }
}
