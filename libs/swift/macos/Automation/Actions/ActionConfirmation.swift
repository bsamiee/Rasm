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
                switch (input.contact, input.timing.edge) {
                case (.hover, _): observing.contains(.pixels) ? .pixels : .posting
                case (.modifiers, _), (_, .some): .posting
                case (.button, nil), (.wheel, nil), (.key, nil), (.text, nil): .change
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
            let isEdited = changed(from: before.value, to: value) || changed(from: before.characters, to: characters)
            let isReselected = !ignoringSelection && changed(from: before.selection, to: selection)
            return element != before.element ? nil : isEdited ? .value : isReselected ? .selection : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func changed<Value: Equatable>(from before: Value?, to after: Value?) -> Bool { before.flatMap { before in after.map { after in before != after } } == true }

extension ElementSnapshot<Element> {
    func changedAfterPress() async throws(AccessibilityError) -> Bool {
        let value = canDisclose ? values[.value]?.scalar : nil
        let mark: String? =
            switch observations.first(where: { $0.name == .menuItemMarkChar })?.observation {
            case .value(let shown)? where canDisclose && role == .menuItem: shown.text
            case .refused(.noValue)? where canDisclose && role == .menuItem: ""
            case .some, nil: nil
            }
        let names: [NSAccessibility.Attribute] = [mark.map { _ in .menuItemMarkChar }, value.map { _ in .value }].compactMap(\.self)
        let read = try await names.isEmpty ? nil : id.snapshot(.init(attributes: names, retryingOmissions: true, excludingProtectedContent: true))
        let fields = read?.canDisclose == true ? read?.observations ?? [] : []
        let shown = try fields.first { $0.name == .value }?.observation.value()?.scalar
        let marked = try fields.first { $0.name == .menuItemMarkChar }.map { field throws(AccessibilityError) in try field.observation.value()?.text ?? "" }
        return changed(from: mark, to: marked) || changed(from: value, to: shown)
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
        case .change: return try await confirmChange(seeing: events, shot: shot, textCheck: textCheck, ignoringFocusAndSelection: ignoringFocusAndSelection, delivered: delivered)
        case .pixels:
            let evidence = await Result { () async throws(AutomationError) in
                try AutomationError.checkCancellation()
                try await AutomationError.catching { try await clock.sleep(for: environment.policy.inputTiming.settle) }
                return try await drawn(shot)
            }
            return .init(drawn: evidence)
        case .value(let element, let attribute, let before, let after, let increment, let emptyAllowsNewline):
            let replacement = execution.step.action.is(\.replace) ? after[case: \.text] : nil
            let matches = { @Sendable (value: AttributeScalar?) in
                replacement.map { value?.text?.utf16.elementsEqual($0.utf16) == true } ?? value.states(after, within: increment, emptyAllowsNewline: emptyAllowsNewline)
            }
            let read = { @Sendable () async throws(AutomationError) -> AttributeScalar? in
                try await AutomationError.catching {
                    switch replacement {
                    case nil: return try await element.scalar(attribute, expecting: after, budget: session.policy.limits.nodes)
                    case .some: return try await element.fullText().map(AttributeScalar.text)
                    }
                }
            }
            let first = try await read()
            let awaited: Result<AttributeScalar?, AutomationError>? =
                try await matches(first)
                ? .success(first)
                : observing(events, after: delivered) { _, _ in
                    let reading = await Result(catching: read)
                    return reading.success.map(matches) == false ? nil : reading
                }
            let value: AttributeScalar? =
                switch awaited {
                case let awaited?: try awaited.get()
                case nil: try await read()
                }
            try AutomationError.require(matches(value) || value == before, .readBack(value))
            return ActionStep.StepOutcome(proof: matches(value) ? .value : .unanswered)
        case .position(let area):
            let reached: ActionStep.StepOutcome.Proof? = try await settling(after: delivered) { end async throws(AutomationError) in
                try await Task.withDeadline(at: end, clock: clock) { () async throws(AutomationError) -> ActionStep.StepOutcome.Proof? in
                    let values = valued ?? session.channels.signals(of: .valueChanged)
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

    private func confirmChange(
        seeing events: AsyncStream<ApplicationSession.Message>, shot: (source: Capture.Source, first: CGImage, second: CGImage)?, textCheck: TextState?, ignoringFocusAndSelection: Bool,
        delivered: @escaping @Sendable () async -> Bool
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let found = try await observing(events, after: delivered) { _, evidence in ignoringFocusAndSelection && [.focused, .selection].contains(evidence.change) ? nil : evidence }
        let text = await found == nil && textCheck != nil ? textState() : nil
        let change = text?.success.flatMap(\.self).flatMap { state in textCheck.flatMap { before in state.change(from: before, ignoringSelection: ignoringFocusAndSelection) } }
        let observed: ActionStep.StepOutcome =
            switch (found, change) {
            case (let evidence?, _): .init(proof: .change, evidence: evidence)
            case (nil, let change?): .init(proof: .change, evidence: .init(ref: await session.number(of: target.control), change: change))
            case (nil, nil): .init(drawn: await Result { () async throws(AutomationError) in try await drawn(shot) })
            }
        return observed.with { $0.observationFailure = AutomationError([$0.observationFailure, text?.failure]) }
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
        let (clock, settle, limit) = (environment.clock, environment.policy.inputTiming.settle, session.policy.requests.messagingTimeout)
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

    private func drawn(_ shot: (source: Capture.Source, first: CGImage, second: CGImage)?) async throws(AutomationError) -> ActionStep.StepOutcome.Evidence? {
        switch shot {
        case nil: return nil
        case (let source, let first, let second)?:
            try AutomationError.checkCancellation()
            try AutomationError.require(first.width == second.width && first.height == second.height, .readBack(nil))
            let image = try await session.still(source)
            let isDrawn = try await AutomationError.catching { try await image.drew(after: first, second, using: CapturePlan.imageContext) }
            return await isDrawn ? ActionStep.StepOutcome.Evidence(ref: session.number(of: source.element), change: .drawn) : nil
        }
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

extension ActionStep.StepOutcome {
    fileprivate init(drawn evidence: Result<Evidence?, AutomationError>) {
        let found = evidence.success.flatMap(\.self)
        self.init(proof: found == nil ? .unanswered : .change, observationFailure: found == nil ? evidence.failure ?? .noChangeSeen : nil, evidence: found)
    }
}

extension Element {
    fileprivate func scalar(_ attribute: NSAccessibility.Attribute, expecting after: AttributeScalar, budget: Int) async throws(any Error) -> AttributeScalar? {
        let sample = try await snapshot(.init(attributes: [attribute], retryingOmissions: true, excludingProtectedContent: true)).readableContent
        let value = try sample.observations.first { $0.name == attribute }?.observation.value()
        let direct = after.is(\.bool) ? value?.flag.map(AttributeScalar.bool) : value?.scalar
        let goal = attribute == .value ? after[case: \.text] : nil
        let holdsAttachment = direct?[case: \.text]?.utf16.contains(UInt16(NSTextAttachment.character)) == true
        switch (goal, direct) {
        case (.some, nil), (.some, .text("")?): return try await fullText().map(AttributeScalar.text) ?? direct
        case (let goal?, .some) where holdsAttachment && !goal.isEmpty: return try await hasToken(goal, budget: budget) ? after : direct
        case (.some, .some), (nil, _): return direct
        }
    }

    private func hasToken(_ text: String, budget: Int) async throws(AccessibilityError) -> Bool {
        let request = ElementSnapshotRequest(attributes: [.value, .title], retryingOmissions: true, excludingProtectedContent: true)
        let found = try await traverse(budget: budget).firstReading { event async throws(AccessibilityError) -> Bool? in
            switch event {
            case .element(let child, _):
                let token = try await child.snapshot(request)
                let value = try token.observations.first { $0.name == .value }?.observation.value()
                return token.canDisclose && (value?.string ?? token.text(.title)) == text ? true : nil
            case .failure(_, let error): throw error
            case .limit(let limit): throw .incomplete(limit)
            }
        }
        return found == true
    }
}

extension AttributeScalar {
    func states(_ asked: Self, within step: Double? = nil, emptyAllowsNewline: Bool = false) -> Bool {
        switch (self, asked) {
        case (.text(let shown), .text("")) where emptyAllowsNewline: shown.allSatisfy(\.isNewline)
        case (.text(let shown), .text(let goal)): shown == goal || goal.addressForms.contains(shown)
        case (.number(let shown), .bool(let flag)): shown == (flag ? 1 : 0)
        case (.number, .text), (_, .number): self.number.flatMap { shown in asked.number.map { goal in step.map { step in step > 0 && abs(shown - goal) < step } == true || shown == goal } } == true
        case (.bool, _), (.date, _), (.rect, _), (.text, .bool), (.text, .date), (.text, .rect), (.number, .date), (.number, .rect): self == asked
        }
    }
}

extension AttributeScalar? {
    func states(_ asked: AttributeScalar, within step: Double? = nil, emptyAllowsNewline: Bool = false) -> Bool {
        map { shown in shown.states(asked, within: step, emptyAllowsNewline: emptyAllowsNewline) } ?? false
    }
}

extension String {
    fileprivate var addressForms: [Self] {
        switch URLComponents(string: self, encodingInvalidCharacters: false) {
        case var address? where address.encodedHost?.isEmpty == false && ["http", "https"].contains(address.scheme):
            address.scheme = nil
            let isRoot = ["", "/"].contains(address.percentEncodedPath)
            let stated = address.string
            address.percentEncodedPath = isRoot && address.percentEncodedPath.isEmpty ? "/" : isRoot ? "" : address.percentEncodedPath
            return [stated, address.string].compactMap { form in form.map { Self($0.trimmingPrefix("//")) } }
        case .some, nil: return []
        }
    }
}
