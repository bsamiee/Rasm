internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Imaging
internal import OrderedCollections
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    @CasePathable @dynamicMemberLookup enum ReadBack: Sendable {
        case posting
        case change
        case pixels
        case value(element: Element, attribute: NSAccessibility.Attribute, before: AttributeScalar?, after: AttributeScalar, increment: Double? = nil, emptyAllowsNewline: Bool = false)
        case position(ActionStep.ScrollArea)

        init(of input: Input<some Hashable & Sendable>, observing: Set<ActionPolicy.Observation> = []) {
            self =
                switch (input.contact, input.pacing.edge) {
                case (.hover, _) where observing.contains(.pixels): .pixels
                case (.hover, _), (.modifiers, _), (_, .some): .posting
                default: .change
                }
        }
    }
}

extension ActionStep.Delivery {
    struct TextState: Sendable {
        let element: Element
        let value: AttributeScalar?
        let characters: Int?
        let selection: Range<Int>?

        func change(from before: Self, ignoringSelection: Bool) -> ActionStep.StepOutcome.Evidence.Change? {
            switch element {
            case before.element where changed(from: before.value, to: value) || changed(from: before.characters, to: characters): .value
            case before.element where !ignoringSelection && changed(from: before.selection, to: selection): .selection
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func changed<Value: Equatable>(from before: Value?, to after: Value?) -> Bool {
    switch (before, after) {
    case (let before?, let after?): before != after
    default: false
    }
}

extension ElementSnapshot<Element> {
    func changedAfterPress() async throws(AccessibilityError) -> Bool {
        let beforeMark = canDisclose && role == .menuItem ? observations.first { $0.name == .menuItemMarkChar }?.observation : nil
        let beforeValue = canDisclose ? values[.value]?.scalar : nil
        let attributes: [NSAccessibility.Attribute?] = [beforeMark.map { _ in .menuItemMarkChar }, beforeValue.map { _ in .value }]
        let names = attributes.compactMap(\.self)
        let read = try await names.isEmpty ? nil : id.snapshot(.init(attributes: names, retryingOmissions: true, excludingProtectedContent: true))
        let fields = read?.canDisclose == true ? read?.observations : nil
        let mark = fields?.first { $0.name == .menuItemMarkChar }?.observation
        switch (beforeMark, mark) {
        case (.value(.text(let before))?, .value(.text(let after))?) where before != after: return true
        case (.refused(.noValue)?, .value(.text(let after))?) where !after.isEmpty: return true
        case (.value(.text(let before))?, .refused(.noValue)?) where !before.isEmpty: return true
        case _ where try changed(from: beforeValue, to: fields?.first { $0.name == .value }?.observation.value()?.scalar): return true
        default:
            _ = try mark?.value()
            return false
        }
    }
}

extension ActionStep.Delivery {

    // --- [READ_BACK]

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
                try await readBack.change == nil
                ? nil : observing(events, after: delivered) { _, evidence in ignoringFocusAndSelection && (evidence.change == .focused || evidence.change == .selection) ? nil : evidence }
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
                        try AutomationError.checkCancellation()
                        switch readBack {
                        case .pixels: try await AutomationError.catching { try await clock.sleep(for: environment.policy.inputTiming.settle) }
                        default: break
                        }
                        return try await drawn(shot)
                    }) {
                    case .success(let evidence?): .init(proof: .change, evidence: evidence)
                    case .success(nil): missing
                    case .failure(let failure): .init(proof: .unanswered, observationFailure: failure)
                    }
                case (nil, _, nil): missing
                }
            return observed.with { $0.observationFailure = AutomationError([$0.observationFailure, textChange?.failure]) }
        case .value(let element, let attribute, let before, let after, let increment, let emptyAllowsNewline):
            let replacement: String? =
                switch (execution.step.action, after) {
                case (.replace, .text(let expected)): expected
                default: nil
                }
            let matches = { @Sendable (value: AttributeScalar?) in
                replacement.map { value?.text?.utf16.elementsEqual($0.utf16) == true } ?? value.states(after, within: increment, emptyAllowsNewline: emptyAllowsNewline)
            }
            let read = { @Sendable () async throws(AutomationError) -> AttributeScalar? in
                switch replacement {
                case .some: return try await AutomationError.catching { try await element.fullText() }.map(AttributeScalar.text)
                case nil: break
                }
                return try await AutomationError.catching {
                    let request = ElementSnapshotRequest(attributes: [attribute], retryingOmissions: true, excludingProtectedContent: true)
                    let sample = try await element.snapshot(request).readableContent
                    let value = try sample.observations.first { $0.name == attribute }?.observation.value()
                    let direct: AttributeScalar? =
                        switch after {
                        case .bool: value?.flag.map(AttributeScalar.bool)
                        default: value?.scalar
                        }
                    return switch (attribute, after, direct) {
                    case (.value, .text, nil), (.value, .text, .text("")): try await element.fullText().map(AttributeScalar.text) ?? direct
                    case (.value, .text(let goal), .text(let text)) where !goal.isEmpty && text.unicodeScalars.contains(where: { Int($0.value) == NSTextAttachment.character }):
                        try await element.hasToken(goal, budget: session.policy.limits.walk) ? after : direct
                    default: direct
                    }
                }
            }
            let first = try await read()
            let awaited: Result<AttributeScalar?, AutomationError>? =
                try await matches(first)
                ? .success(first)
                : observing(events, after: delivered) { _, _ in
                    switch await Result(catching: read) {
                    case .success(let value) where !matches(value): nil
                    case let matched: matched
                    }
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
            let reached: ActionStep.StepOutcome.Proof? = try await settling(after: delivered) { end async throws(AutomationError) in
                try await Task.withDeadline(at: end, clock: clock) { () async throws(AutomationError) -> ActionStep.StepOutcome.Proof? in
                    let values = valued ?? session.channels.notices(of: .valueChanged)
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
                        let attributes = try element.attributes(contentProtectionAttributes.elements + [.numberOfCharacters, .selectedTextRange]).answered()
                        let isWithheld = try attributes.isProtected()
                        let characters = try attributes.value(.numberOfCharacters)?.index
                        let indexed = try attributes.value(.selectedTextRange)?.characterRange
                        let clear =
                            try isWithheld
                            ? nil
                            : element.unprotected { () throws(AccessibilityError) -> TextState in
                                let markers = try indexed == nil ? selected.textMarkerRange(on: element) : nil
                                let selection = try markers.flatMap { range throws(AccessibilityError) in try selected.textOffsets(of: range, on: element) }
                                let value = try element.value(.value)?.scalar
                                let incomplete = value == nil || value == .text("") || characters.map { value?.text?.utf16.count != $0 } == true
                                let content = try incomplete ? element.fullText().map(AttributeScalar.text) ?? value : value
                                return TextState(element: selected, value: content, characters: characters, selection: indexed ?? selection)
                            }
                        return clear ?? TextState(element: selected, value: nil, characters: characters, selection: indexed)
                    }
                }
            }
        }
    }

    private func observing<Value: Sendable>(
        _ events: AsyncStream<ApplicationSession.Message>, after delivered: @escaping @Sendable () async -> Bool = { true },
        _ match: @escaping @Sendable (ApplicationSession.Message, ActionStep.StepOutcome.Evidence) async -> Value?
    ) async throws(AutomationError) -> Value? {
        try await settling(after: delivered) { end async throws(AutomationError) in
            try await session.policy.next(
                { message in
                    switch await session.evidence(of: message, target: target) {
                    case let evidence?: await match(message, evidence)
                    case nil: nil
                    }
                }, in: events, clock: environment.clock, until: end
            ).flatMap(\.self)
        }
    }

    private func settling<Value: Sendable>(
        after arrived: @escaping @Sendable () async -> Bool, _ wait: @escaping @Sendable (Timing.Instant) async throws(AutomationError) -> Value?
    ) async throws(AutomationError) -> Value? {
        let (clock, settle, limit) = (environment.clock, environment.policy.inputTiming.settle, session.policy.timing.messaging)
        let start = clock.now
        let deadline = start.advanced(by: limit + settle)
        let settled = await session.quiescence()
        let result = try await Task.race(
            { () async throws(AutomationError) -> Value? in try await wait(deadline) },
            against: { () async -> Result<Value?, AutomationError>? in
                let quiet = { @Sendable () async throws(any Error) in extendLifetime(await settled.debounce(for: settle, clock: clock).first(where: \.self)) }
                let expiry = { @Sendable () async throws(any Error) in try await clock.sleep(until: start.advanced(by: limit), tolerance: .zero) }
                let waited = await arrived() ? quiet : expiry
                return await Result(catching: waited).mapError(AutomationError.init(classifying:)).map { _ -> Value? in nil }
            })
        try AutomationError.checkCancellation()
        return result
    }

    private func drawn(_ shot: (source: Capture.Source, first: CGImage, second: CGImage)) async throws(AutomationError) -> ActionStep.StepOutcome.Evidence? {
        try AutomationError.require(shot.first.width == shot.second.width && shot.first.height == shot.second.height, .readBack(nil))
        let image = try await session.still(shot.source)
        let isDrawn = try await AutomationError.catching { try await image.drew(after: shot.first, shot.second, using: CapturePlan.imageContext) }
        return await isDrawn ? ActionStep.StepOutcome.Evidence(ref: session.number(of: shot.source.element), change: .drawn) : nil
    }

    // --- [ACCESSIBILITY_OUTCOMES]

    func confirmAccessibility(_ readBack: ActionStep.ReadBack, seeing changes: AsyncStream<ApplicationSession.Message>, uncertain: Bool = false) async -> ActionStep.StepOutcome {
        let evidence: ActionStep.ReadBack = uncertain && readBack.is(\.posting) ? .change : readBack
        let result =
            switch await Result(catching: { () async throws(AutomationError) in try await confirm(evidence, through: .accessibility, seeing: changes) }) {
            case .success(let outcome): outcome
            case .failure(let failure): accessibilityOutcome(failure, fallback: .unanswered)
            }
        return result.with { $0.tried = (uncertain ? [.accessibility(.unansweredMayHaveRun)] : []) + $0.tried }
    }

    func acceptedOutcome(amid changes: AsyncStream<ApplicationSession.Message>) async -> ActionStep.StepOutcome {
        do throws(AutomationError) {
            return try await observing(changes) { message, evidence in
                ActionStep.StepOutcome(proof: .change, activation: prepared.activation ?? message.event?.change.prompting?.activation, evidence: evidence)
            } ?? ActionStep.StepOutcome(proof: .accepted)
        } catch { return accessibilityOutcome(error, fallback: .accepted) }
    }

    private func accessibilityOutcome(_ failure: AutomationError, fallback: ActionStep.StepOutcome.Proof) -> ActionStep.StepOutcome {
        ActionStep.StepOutcome(proof: failure == .system(.noSuchProcess) ? .exit : fallback, observationFailure: failure)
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
                    let value = try token.observations.first { $0.name == .value }?.observation.value()
                    return switch value?.string ?? token.text(.title) {
                    case text? where token.canDisclose: true
                    default: nil
                    }
                case .failure(_, let error): throw error
                case .limit(let limit): throw .incomplete(limit)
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
        case (.text(let shown), .text(let goal)) where shown != goal:
            switch URLComponents(string: goal, encodingInvalidCharacters: false) {
            case var address? where address.encodedHost?.isEmpty == false && (address.scheme == "http" || address.scheme == "https"):
                address.scheme = nil
                let displayed = "//\(shown)"
                switch address.percentEncodedPath {
                case "", "/":
                    let exact = address.string == displayed
                    address.percentEncodedPath = address.percentEncodedPath.isEmpty ? "/" : ""
                    return exact || address.string == displayed
                default: return address.string == displayed
                }
            default: return false
            }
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
