internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Processes
internal import Search
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct Selection: Sendable {
        enum Position: Equatable, Sendable {
            case characters(Range<Int>)
            case markers(Range<Int>)

            var range: Range<Int> {
                switch self {
                case .characters(let range), .markers(let range): range
                }
            }
        }

        let text: String
        let position: Position
    }

    struct PreparedStep {
        var planned: PlannedStep
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: WindowLanding?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var aimed: ElementReference?
        var held: HeldContact?
    }

    struct Execution<Timing: Clock<Duration>>: Editable, Sendable {
        private(set) var step: ActionStep
        let session: ApplicationSession
        let environment: InputEnvironment<Timing>
        let routes: ArraySlice<InputRoute.Kind>
        var records: IdentifiedArrayOf<WindowRecord>

        init(_ step: ActionStep, on session: ApplicationSession, among records: IdentifiedArrayOf<WindowRecord>, environment: InputEnvironment<Timing>) throws(AutomationError) {
            routes = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            (self.step, self.session, self.records, self.environment) = (step, session, records, environment)
            try AutomationError.require(step.from != .source && !routes.isEmpty, .undelivered(routes: []))
        }

        var policy: ActionPolicy { environment.policy }
        var process: pid_t { session.instance.process.pid }
        var isAccessible: Bool { routes.contains(.accessibility) }

        func requireAccessibility() throws(AutomationError) { try AutomationError.require(isAccessible, .undelivered(routes: [])) }

        func refreshed() throws(AutomationError) -> Self { try with { execution throws(AutomationError) in execution.records = try AutomationError.catching { try session.connection.windows() } } }

        func pressing(_ target: ElementReference?) -> Self { with { execution in execution.step = ActionStep(.press(.press), on: target, from: step.from) } }
    }
}

extension ActionStep.Execution {
    func run(clipboard: ElementReference?) async throws(AutomationError) -> ActionStep.StepOutcome {
        try AutomationError.checkCancellation()
        switch step.action {
        case .arrange, .set(.rect), .select, .replace: try requireAccessibility()
        case .press, .set, .copy, .input: ()
        }
        let held: ActionStep.HeldContact? =
            switch step.action {
            case .input(let input, let windows): try environment.contact(endedBy: input, on: step.target, in: windows, through: routes)
            case .arrange, .press, .set, .copy, .select, .replace: nil
            }
        return switch (step.action, step.target, held) {
        case (.input(let input, _), _, let held?): try await lifting(input, ending: held)
        case (.press(let name), let target?, _) where target.bound != nil && isAccessible:
            switch await Result(catching: { () async throws(AutomationError) in try await session.invoke(name, on: target) }) {
            case .success(let outcome): outcome.with { $0.route = .accessibility }
            case .failure(.unansweredMayHaveRun): ActionStep.StepOutcome(proof: .unanswered, route: .accessibility, tried: [.accessibility(.unansweredMayHaveRun)])
            case .failure(let failure): throw failure
            }
        case (.arrange(let arrangement, let motion), let target?, _):
            try await session.applyArrangement(arrangement, at: target, among: records, motion: motion, policy: policy, clock: environment.clock)
        case (.set(let value), let target?, _) where target == clipboard: try await copied(.text(value: AutomationError.require(value.text, or: .invalidValue(value))))
        case (.copy(let content), let target?, _) where target == clipboard: try await copied(content)
        case (.copy, _, _): throw .refused
        case (.input(let input, _), nil, nil): try await reaching(input.path.compactMap { point in point.element })
        case (_, _, _): try await reaching([step.target].compactMap(\.self))
        }
    }

    func targeting(
        _ target: ElementReference, delivering deliver: (ActionStep.PreparedStep, IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        try await session.requireReachable(control: target, window: nil)
        let budget = session.policy.limits.walk
        let opening: (action: NSAccessibility.Action?, remaining: Int)
        switch await Result(catching: { () async throws(AutomationError) in try await plan(on: target, menuBudget: budget) }) {
        case .success(let read):
            switch read.plan {
            case .opening(let action, let remaining): opening = (action, remaining)
            default: return try await deliver(ActionStep.PreparedStep(planned: read, aimed: target), records)
            }
        case .failure(.disabled) where await session.isUnopenedMenuItem(target): opening = (nil, budget)
        case .failure(let failure): throw failure
        }
        try requireAccessibility()
        let keeping =
            switch step.action {
            case .press: opening.action != nil
            case .arrange, .set, .copy, .select, .replace, .input: false
            }
        let ref = try AutomationError.require(await session.number(of: target), or: .notOpen(nearest: nil))
        return try await ActionStep.StepOutcome(
            session.presenting([ref], foreground: policy.foreground, by: opening.action, keeping: keeping, validating: opening.action == nil, clock: environment.clock) {
                containers, activation async throws(AutomationError) in
                let shown = try refreshed()
                let planned = try await shown.plan(on: target, presented: opening.action != nil, menuBudget: opening.remaining)
                let opened = keeping ? containers.last?.ref : nil
                let isStanding = opened != nil && activation == nil
                return try await deliver(
                    ActionStep.PreparedStep(
                        planned: isStanding ? ActionStep.PlannedStep(window: planned.window, plan: .proven(.unchanged, route: nil)) : planned, activation: activation, openedContainer: opened,
                        aimed: target), shown.records)
            })
    }

    private func copied(_ content: Pasteboard.Content) async throws(AutomationError) -> ActionStep.StepOutcome {
        ActionStep.StepOutcome(proof: .accepted, pasteboardPreparation: try await Pasteboard.write(content, to: .general))
    }

    private func lifting(_ input: Input<ActionStep.PointerTarget>, ending held: ActionStep.HeldContact) async throws(AutomationError) -> ActionStep.StepOutcome {
        let samples = try await AutomationError.catching {
            try await Array(
                (input.contact.isKeyboard ? [] : input.path).async.map { point async throws(any Error) -> ActionStep.Sample in
                    switch point {
                    case .point(let sample): return sample
                    case .element(let reference):
                        let placed = try await session.frame(of: reference, revealing: false)
                        try AutomationError.require(placed.window.map { $0 == held.host || $0 == held.window.id } != false, .notOpen(nearest: nil))
                        return try AutomationError.require(ActionStep.Sample.aimed(within: placed.frame, at: nil), or: .absent)
                    }
                })
        }
        try AutomationError.checkCancellation()
        let plan = ActionStep.ExecutionPlan.posting(window: held.window.id, inputs: [input.along(samples)], readBack: ActionStep.ReadBack(of: input, observing: policy.observations))
        let aimed = step.aimed ?? held.target
        let receiver = await ApplicationSession.ActionTarget(window: held.host, control: aimed, container: session.container(of: aimed), placed: session.placements())
        let changes = session.channels.live.stream()
        return try await ActionStep.Delivery(execution: self, target: receiver, foreign: held.receiver != session.instance.process).outcome(
            of: ActionStep.PreparedStep(planned: ActionStep.PlannedStep(window: held.host, plan: plan), aimed: aimed, held: held), scroll: nil, amid: changes)
    }

    private func reaching(_ targets: [ElementReference]) async throws(AutomationError) -> ActionStep.StepOutcome {
        @Sendable func closedControl(_ target: ElementReference) async throws(AutomationError) -> Int? {
            do throws(AutomationError) {
                _ = try await session.resolveTarget(target, opening: false)
                return nil
            } catch {
                return switch (error, target) {
                case (.notOpen, .control(let ref)): ref
                default: throw error
                }
            }
        }
        let closed = try await AutomationError.catching { try await Array(targets.async.compactMap(closedControl)) }
        try AutomationError.checkCancellation()
        switch closed {
        case []: return try await execute()
        default:
            try requireAccessibility()
            return try await ActionStep.StepOutcome(
                session.presenting(
                    closed, foreground: policy.foreground, retained: { outcome in outcome.openedContainer != nil }, clock: environment.clock,
                    { _, _ async throws(AutomationError) in try await refreshed().execute() }))
        }
    }

    private func execute() async throws(AutomationError) -> ActionStep.StepOutcome {
        let placed = await session.placements()
        let initialContainer = await session.container(of: step.aimed)
        let changes = session.channels.live.stream()
        let scroll = try await scrolling()
        func deliver(_ ready: ActionStep.PreparedStep, _ records: IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome {
            var prepared = ready
            switch prepared.planned.plan {
            case .posting(let window, let inputs, .position(let area)) where step.aimed != nil && isAccessible:
                prepared.planned.plan = .posting(window: window, inputs: inputs, readBack: .position(try await area.sampled()))
            default: ()
            }
            let owner: pid_t? = try prepared.planned.window.flatMap { number throws(AutomationError) -> pid_t? in
                switch records[id: number] {
                case let listed?: listed.ownerPID
                case nil: try AutomationError.catching { try session.connection.window(id: number, reading: []) }?.ownerPID
                }
            }
            let foreign = owner.map { $0 != process } == true
            let targetContainer = await session.container(of: prepared.aimed) ?? initialContainer
            let receiver = ApplicationSession.ActionTarget(
                window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, container: targetContainer, placed: placed)
            return try await ActionStep.Delivery(execution: with { execution in execution.records = records }, target: receiver, foreign: foreign).outcome(
                of: prepared, scroll: scroll?.area, amid: changes)
        }
        return switch (step.action, step.target, scroll?.plan) {
        case (_, _, let plan?): try await deliver(ActionStep.PreparedStep(planned: plan, aimed: step.aimed), records)
        case (.input(let input, let windows), nil, nil): try await pointing(input, in: windows, after: scroll?.area, delivering: deliver)
        case (.press, let target?, _), (.set, let target?, _), (.select, let target?, _), (.replace, let target?, _), (.input, let target?, _): try await targeting(target, delivering: deliver)
        case (.arrange, _, _), (.copy, _, _), (_, nil, _): throw .refused
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Planner {

    // --- [VALUE_WRITES]

    func write(_ value: AttributeScalar, requested: AttributeScalar, stepping: Double?) async throws(AutomationError) -> ActionStep.PlannedStep {
        switch (read.role, value) {
        case (.textField?, .text) where !asyncValueWrite && read.actions.contains(.confirm): _ = try await element.requestKeyboardFocus(within: session.policy.limits.lineage)
        default: break
        }
        let expected = expecting(value, before: shown)
        let encoded: AttributeValue<Element> =
            switch value {
            case .bool(let flag): .bool(value: flag)
            case .number(let number): .real(value: number)
            case .text(let text): .text(value: text)
            case .date(let date): .date(value: date)
            case .rect(let frame): .rect(value: frame)
            }
        do throws(AccessibilityError) { try await element.attribute(attribute)(assign: encoded) } catch where error.cause == .unansweredMayHaveRun { return planned(.uncertain(expected)) } catch
            where error.unsupportedWrite
        {
            let refusal = AutomationError(error)
            return switch stepping {
            case let goal?: try await approach(goal).with { $0.tried.insert(.accessibility(refusal), at: 0) }
            case nil: try await entered(value, as: requested, after: [.accessibility(refusal)])
            }
        } catch { throw AutomationError(error) }
        return planned(.answered(expected))
    }

    func approach(_ goal: Double) async throws(AutomationError) -> ActionStep.PlannedStep {
        let start = try AutomationError.require(policy.stepLimit > 0 ? shown?.number : nil, or: .readBack(shown))
        let expected = expecting(.number(goal), before: shown)
        return try await approach(goal, from: start, after: 0, expecting: expected)
    }

    private func approach(_ goal: Double, from value: Double, after steps: Int, expecting expected: ActionStep.ReadBack) async throws(AutomationError) -> ActionStep.PlannedStep {
        switch steps {
        case _ where AttributeScalar.number(value).states(.number(goal), within: increment): return planned(.proven(.value, route: steps == 0 ? nil : .accessibility))
        case policy.stepLimit...: return planned(.answered(expected))
        default:
            let (next, stop) = try await adjust(from: value, toward: goal, isFirst: steps == 0, expecting: expected)
            return switch stop {
            case let stop?: stop
            case nil: try await approach(goal, from: next, after: steps + 1, expecting: expected)
            }
        }
    }

    private func adjust(from value: Double, toward goal: Double, isFirst: Bool, expecting expected: ActionStep.ReadBack) async throws(AutomationError) -> (value: Double, stop: ActionStep.PlannedStep?)
    {
        do throws(AccessibilityError) {
            try AccessibilityError.checkCancellation()
            try await element.action(value < goal ? .increment : .decrement)()
        } catch where error.cause == .unansweredMayHaveRun { return (value, planned(.uncertain(expected))) } catch where isFirst { throw AutomationError(error) } catch where error.cause == .cancelled
        { return (value, planned(.proven(.unanswered), observationFailure: AutomationError([.readBack(.number(value)), .cancelled]))) } catch {
            return (value, planned(.answered(expected), [.accessibility(AutomationError(error))]))
        }
        do throws(AccessibilityError) {
            let next = try await element.attribute(attribute)().scalar?.number
            let closer = next.flatMap { abs(goal - $0) < abs(goal - value) ? $0 : nil }
            return (closer ?? value, closer == nil ? planned(.answered(expected)) : nil)
        } catch { return (value, planned(.answered(expected), observationFailure: AutomationError(error))) }
    }

    // --- [TEXT_SELECTION]

    func select(_ range: ActionStep.TextRange, replacing text: String?) async throws(AutomationError) -> ActionStep.PlannedStep {
        let content = try read.readableContent
        let value: String =
            switch content.text(.value) {
            case let text? where !text.isEmpty: text
            default: try await AutomationError.catching { try await element.access { raw throws(AccessibilityError) in try raw.markerText() } } ?? ""
            }
        let found: Range<Int>? =
            switch range {
            case .text(let sought): value.range(of: sought).map { NSRange($0, in: value) }.map { $0.location..<NSMaxRange($0) }
            case .characters(let span)
            where span.lowerBound >= 0 && span.upperBound <= value.utf16.count
                && [span.lowerBound, span.upperBound].allSatisfy({ offset in String.Index(utf16Offset: offset, in: value).samePosition(in: value.unicodeScalars) != nil }):
                span
            case .characters: nil
            }
        let explicit: ActionStep.PlannedStep? =
            switch found {
            case let span?: try await select(span, of: value, replacing: text)
            case nil: nil
            }
        let unmatched = AutomationError.unmatched(SearchError(subject: "text", query: "\(range)", candidates: []))
        return switch (range, explicit) {
        case (_, let plan?): plan
        case (.text(let sought), nil): try await select(matching: sought, at: found, in: value, replacing: text, unmatched: unmatched)
        case (.characters, nil): throw unmatched
        }
    }

    private func select(
        matching sought: String, at expected: Range<Int>?, in value: String, replacing text: String?, unmatched: AutomationError
    ) async throws(AutomationError) -> ActionStep.PlannedStep {
        do throws(AccessibilityError) { try await element.selectText(matching: [sought]) } catch where error.unsupportedWrite { throw unmatched } catch where error.cause == .unansweredMayHaveRun {
            return planned(.proven(.unanswered), [.accessibility(.unansweredMayHaveRun)])
        } catch { throw AutomationError(error) }
        let observed = await Result { () async throws(AccessibilityError) in try await element.access(priority: .high) { raw throws(AccessibilityError) in try element.currentSelection(on: raw) } }
        switch (observed, text) {
        case (.failure(let error), _): return planned(.proven(.unanswered), observationFailure: AutomationError(error))
        case (.success((let selected, let position)), _) where selected != sought || expected.map({ position?.range != $0 }) == true:
            return planned(.proven(.unanswered), observationFailure: unmatched)
        case (.success, nil): return planned(.proven(.value))
        case (.success((_, let position?)), let inserted?):
            let span = NSRange(position.range)
            let selection = ActionStep.Selection(text: sought, position: position)
            return switch value {
            case _ where position.range.upperBound <= value.utf16.count && (value as NSString).substring(with: span) == sought: try await replaceSelection(with: inserted, at: selection, in: value)
            case "": try await replaceSelected(inserted, matching: selection, readBack: .change)
            default: planned(.proven(.unanswered), observationFailure: unmatched)
            }
        case (.success((_, nil)), .some): return planned(.proven(.unanswered), observationFailure: .readBack(nil))
        }
    }

    private func select(_ span: Range<Int>, of value: String, replacing text: String?) async throws(AutomationError) -> ActionStep.PlannedStep? {
        let submitted = await Result { () async throws(AccessibilityError) -> ActionStep.Selection.Position in
            try await element.access(priority: .high, call: .action) { raw throws(AccessibilityError) -> ActionStep.Selection.Position in
                try AccessibilityError.require(!raw.isTextProtected(), .absent)
                do throws(AccessibilityError) {
                    try AccessibilityError.require(raw.isSettable(.selectedTextRange), .unsupported)
                    try raw.set(.selectedTextRange, to: .characterRange(span))
                    return .characters(span)
                } catch where error.unsupportedWrite {
                    let markers = try element.textMarkerRange(for: span, on: raw)
                    try element.select(markers.required(or: .unsupported), on: raw)
                    return .markers(span)
                }
            }
        }
        switch submitted {
        case .failure(let error):
            return switch error.cause {
            case .unansweredMayHaveRun: planned(.proven(.unanswered), [.accessibility(.unansweredMayHaveRun)])
            case _ where error.unsupportedWrite: nil
            default: throw AutomationError(error)
            }
        case .success(let position):
            let selection = ActionStep.Selection(text: (value as NSString).substring(with: NSRange(span)), position: position)
            return switch text {
            case let inserted?: try await replaceSelection(with: inserted, at: selection, in: value)
            case nil: await confirmedSelection(selection)
            }
        }
    }

    private func confirmedSelection(_ selection: ActionStep.Selection, proof: ActionStep.StepOutcome.Proof = .value) async -> ActionStep.PlannedStep {
        switch await Result(catching: { () async throws(AccessibilityError) in try await element.selectionMatches(selection) }) {
        case .success(let isMatching): isMatching ? planned(.proven(proof)) : planned(.proven(.unanswered), observationFailure: .readBack(nil))
        case .failure(let error): planned(.proven(.unanswered), observationFailure: AutomationError(error))
        }
    }

    private func replaceSelection(with inserted: String, at selection: ActionStep.Selection, in value: String) async throws(AutomationError) -> ActionStep.PlannedStep {
        let expected = (value as NSString).replacingCharacters(in: NSRange(selection.position.range), with: inserted)
        return try await expected == value
            ? confirmedSelection(selection, proof: .unchanged) : replaceSelected(inserted, matching: selection, readBack: expecting(.text(expected), before: .text(value)))
    }

    private func replaceSelected(_ inserted: String, matching selection: ActionStep.Selection, readBack: ActionStep.ReadBack) async throws(AutomationError) -> ActionStep.PlannedStep {
        let write = await Result { () async throws(AccessibilityError) -> Result<Void, AccessibilityError>? in
            try await element.access(priority: .high, call: .action) { raw throws(AccessibilityError) -> Result<Void, AccessibilityError>? in
                let settable = Result { () throws(AccessibilityError) in try raw.isSettable(.selectedText) }
                let isMatching = try element.selectionMatches(selection, on: raw)
                let write = { () throws(AccessibilityError) in
                    try AccessibilityError.require(settable.get(), .unsupported)
                    try raw.set(.selectedText, to: .text(value: inserted))
                }
                return isMatching ? Result(catching: write) : nil
            }
        }
        return switch write {
        case .success(nil): planned(.proven(.unanswered), observationFailure: .readBack(nil))
        case .success(.success?) where readBack.change != nil: planned(.answered(.posting))
        case .success(.success?): planned(.answered(readBack))
        case .success(.failure(let error)?) where error.unsupportedWrite:
            try await aim([Input(entering: inserted)], readBack: readBack, tried: [.accessibility(AutomationError(error))], selection: selection)
        case .failure(let error) where error.cause == .unansweredMayHaveRun, .success(.failure(let error)?) where error.cause == .unansweredMayHaveRun:
            readBack.change != nil ? planned(.proven(.unanswered), [.accessibility(.unansweredMayHaveRun)]) : planned(.uncertain(readBack))
        case .failure(let error): planned(.proven(.unanswered), observationFailure: AutomationError(error))
        case .success(.failure(let error)?): throw AutomationError(error)
        }
    }
}

extension ActionStep.StepOutcome {
    fileprivate init(_ scoped: (value: Self, activation: ApplicationSession.ActivationState?, restored: AutomationError?)) {
        self = scoped.value.with { outcome in
            outcome.activation = scoped.activation ?? outcome.activation
            outcome.restored = AutomationError([outcome.restored, scoped.restored])
        }
    }
}

extension ActionStep.StepOutcome.Attempt { static func accessibility(_ failure: AutomationError) -> Self { Self(route: .accessibility, failure: failure) } }

extension Element {
    func selectionMatches(_ selection: ActionStep.Selection) async throws(AccessibilityError) -> Bool {
        try await access(priority: .high) { raw throws(AccessibilityError) in try selectionMatches(selection, on: raw) }
    }

    fileprivate func selectionMatches(_ selection: ActionStep.Selection, on raw: AXUIElement) throws(AccessibilityError) -> Bool {
        let current = try currentSelection(on: raw, preferring: selection.position)
        return current.position == selection.position && current.text == selection.text
    }

    fileprivate func currentSelection(
        on raw: AXUIElement, preferring position: ActionStep.Selection.Position? = nil
    ) throws(AccessibilityError) -> (text: String?, position: ActionStep.Selection.Position?) {
        try AccessibilityError.require(!raw.isTextProtected(), .absent)
        let text = try raw.value(.selectedText)?.string
        let indexed: Range<Int>? =
            switch position {
            case .markers?: nil
            case .characters?, nil: try raw.value(.selectedTextRange)?.characterRange
            }
        switch (indexed, position) {
        case (let range?, _):
            let selected: String? =
                switch text {
                case let text?: text
                case nil: try range.isEmpty ? "" : self.stringForRange.attribute.value(passing: range, on: self)
                }
            return (selected, .characters(range))
        case (nil, .characters?): return (text, nil)
        case (nil, _):
            let markers = try textMarkerRange(on: raw)
            let offsets = try markers.flatMap { range throws(AccessibilityError) in try textOffsets(of: range, on: raw) }
            let selected: String? =
                switch (text, offsets, markers) {
                case (let text?, _, _): text
                case (nil, let offsets?, _) where offsets.isEmpty: ""
                case (nil, _, let markers?): try self.text(in: markers, on: raw)
                case (nil, _, nil): nil
                }
            return (selected, offsets.map(ActionStep.Selection.Position.markers))
        }
    }
}
