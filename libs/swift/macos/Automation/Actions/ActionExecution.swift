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
        struct Position: Equatable, Sendable {
            let range: Range<Int>
            var usesMarkers = false
        }

        let text: String
        let position: Position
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
            try step.requireDuration(within: environment.policy.inputTiming.replyLimit)
        }

        var policy: ActionPolicy { environment.policy }
        var process: pid_t { session.instance.process.pid }
        var isAccessible: Bool { routes.contains(.accessibility) }

        func requireAccessibility() throws(AutomationError) { try AutomationError.require(isAccessible, .undelivered(routes: [])) }

        func requirePermitted(_ action: NSAccessibility.Action) throws(AutomationError) { try AutomationError.require(action != .raise || policy.foreground != nil, .foregroundRequired) }

        func record(_ number: CGWindowID) throws(AutomationError) -> WindowRecord? { try AutomationError.catching { try records[id: number] ?? session.connection.window(id: number, reading: []) } }

        func refreshed() throws(AutomationError) -> Self { try with { execution throws(AutomationError) in execution.records = try AutomationError.catching { try session.connection.windows() } } }

        func pressing(_ target: ElementReference?) -> Self { with { execution in execution.step = ActionStep(.press(.press), on: target, from: step.from) } }
    }
}

extension ActionStep.Execution {
    func run(clipboard: ElementReference?) async throws(AutomationError) -> ActionStep.StepOutcome {
        try AutomationError.checkCancellation()
        switch (step.action, step.target) {
        case (.input(let input, let windows), let target):
            return switch (try environment.contact(endedBy: input, on: target, in: windows, through: routes), target) {
            case (let held?, _): try await lifting(input, ending: held)
            case (nil, let target?): try await reaching([target])
            case (nil, nil): try await reaching(input.path.compactMap(\.element))
            }
        case (.arrange(let arrangement, let motion), let target?):
            try requireAccessibility()
            return try await session.arrange(arrangement, at: target, among: records, motion: motion, policy: policy, clock: environment.clock)
        case (.set(let value), let target?) where target == clipboard: return try await copied(.text(value: AutomationError.require(value.text, or: .invalidValue(value))))
        case (.copy(let content), let target?) where target == clipboard: return try await copied(content)
        case (.press(let name), let target?) where target.bound != nil && isAccessible: return try await invoke(name, on: target)
        case (.set(.rect), let target?), (.select, let target?), (.replace, let target?):
            try requireAccessibility()
            return try await reaching([target])
        case (.press, let target?), (.set, let target?): return try await reaching([target])
        case (.copy, _), (_, nil): throw .refused
        }
    }

    private func invoke(_ action: NSAccessibility.Action, on target: ElementReference) async throws(AutomationError) -> ActionStep.StepOutcome {
        try requirePermitted(action)
        do throws(AutomationError) { return try await session.invoke(action, on: target).with { $0.route = .accessibility } } catch .unansweredMayHaveRun {
            return ActionStep.StepOutcome(proof: .unanswered, route: .accessibility, tried: [.accessibility(.unansweredMayHaveRun)])
        }
    }

    func targeting(
        _ target: ElementReference, delivering deliver: (ActionStep.PlannedStep, IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        try await session.requireReachable(control: target, window: nil)
        let budget = session.policy.limits.nodes
        let opening: (action: NSAccessibility.Action?, remaining: Int)
        switch await Result(catching: { () async throws(AutomationError) in try await plan(on: target, menuBudget: budget) }) {
        case .success(let read):
            switch read.plan {
            case .opening(let action, let remaining): opening = (action, remaining)
            case .posting, .pressing, .proven, .answered, .uncertain: return try await deliver(read.with { $0.target = target }, records)
            }
        case .failure(.disabled) where await session.isUnopenedMenuItem(target): opening = (nil, budget)
        case .failure(let failure): throw failure
        }
        try requireAccessibility()
        let keeping = opening.action != nil && step.action.is(\.press)
        let ref = try AutomationError.require(await session.number(of: target), or: .notOpen(nearest: nil))
        return try await ActionStep.StepOutcome(
            session.presenting([ref], foreground: policy.foreground, by: opening.action, keeping: keeping, validating: opening.action == nil, clock: environment.clock) {
                containers, activation async throws(AutomationError) in
                let shown = try refreshed()
                let planned = try await shown.plan(on: target, presented: opening.action != nil, menuBudget: opening.remaining)
                let opened = keeping ? containers.last?.ref : nil
                let ready = opened != nil && activation == nil ? ActionStep.PlannedStep(window: planned.window, plan: .proven(.unchanged, route: nil)) : planned
                return try await deliver(
                    ready.with { result in
                        result.activation = activation
                        result.openedContainer = opened
                        result.target = target
                    }, shown.records)
            })
    }

    private func copied(_ content: Pasteboard.Content) async throws(AutomationError) -> ActionStep.StepOutcome {
        ActionStep.StepOutcome(proof: .accepted, pasteboardPreparation: try await Pasteboard.write(content, to: .general, options: session.policy.pasteboard.writingOptions))
    }

    private func lifting(_ input: Input<ActionStep.PointerTarget>, ending held: ActionStep.HeldContact) async throws(AutomationError) -> ActionStep.StepOutcome {
        let path = input.contact.isKeyboard ? [] : input.path
        let reached = try await path.resolving { reference async throws(AutomationError) in
            let placed = try await session.frame(of: reference, revealing: false)
            try AutomationError.require(placed.window.map { $0 == held.host || $0 == held.window.id } != false, .notOpen(nearest: nil))
            return (try AutomationError.require(ActionStep.Sample.center(of: placed.frame, preferring: nil), or: .absent), placed.window)
        }
        let raised = Input(input.contact, along: reached.map(\.sample), modifiers: held.modifiers, timing: input.timing, stylus: input.stylus)
        let plan = ActionStep.ExecutionPlan.posting(window: held.window.id, inputs: [raised], readBack: ActionStep.ReadBack(of: input, observing: policy.observations))
        let target = step.element ?? held.target
        let receiver = await ApplicationSession.ActionTarget(window: held.host, control: target, container: session.container(of: target), placed: session.placements())
        let changes = session.channels.live.stream()
        let prepared = ActionStep.PlannedStep(window: held.host, plan: plan, target: target, held: held)
        return try await ActionStep.Delivery(execution: self, target: receiver, foreign: held.receiver != session.instance.process, prepared: prepared).outcome(scroll: nil, amid: changes)
    }

    private func reaching(_ targets: [ElementReference]) async throws(AutomationError) -> ActionStep.StepOutcome {
        @Sendable func closedControl(_ target: ElementReference) async throws(AutomationError) -> Int? {
            do throws(AutomationError) {
                _ = try await session.resolveTarget(target, opening: false)
                return nil
            } catch { return try AutomationError.require(error.is(\.notOpen) ? target.control : nil, or: error) }
        }
        let closed = try await AutomationError.catching { try await Array(targets.async.compactMap(closedControl)) }
        try AutomationError.checkCancellation()
        switch closed.first {
        case nil: return try await execute()
        case .some:
            try requireAccessibility()
            return try await ActionStep.StepOutcome(
                session.presenting(
                    closed, foreground: policy.foreground, retained: { outcome in outcome.openedContainer != nil }, clock: environment.clock,
                    { _, _ async throws(AutomationError) in try await refreshed().execute() }))
        }
    }

    private func execute() async throws(AutomationError) -> ActionStep.StepOutcome {
        let placed = await session.placements()
        let initialContainer = await session.container(of: step.element)
        let changes = session.channels.live.stream()
        let scroll = try await scrolling()
        func deliver(_ ready: ActionStep.PlannedStep, _ records: IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome {
            let plan = try await ready.plan.sampling(step.element != nil && isAccessible)
            let prepared = ready.with { $0.plan = plan }
            let current = with { $0.records = records }
            let foreign = try prepared.window.flatMap(current.record).map { $0.ownerPID != process } == true
            let targetContainer = await session.container(of: prepared.target) ?? initialContainer
            let receiver = ApplicationSession.ActionTarget(window: (foreign ? prepared.windowHit?.host : nil) ?? prepared.window, control: prepared.target, container: targetContainer, placed: placed)
            return try await ActionStep.Delivery(execution: current, target: receiver, foreign: foreign, prepared: prepared).outcome(scroll: scroll?.area, amid: changes)
        }
        return switch (step.action, step.target, scroll?.plan) {
        case (_, _, let plan?): try await deliver(plan.with { $0.target = step.element }, records)
        case (.input(let input, let windows), nil, nil): try await pointing(input, in: windows, after: scroll?.area, delivering: deliver)
        case (_, let target?, _): try await targeting(target, delivering: deliver)
        case (_, nil, nil): throw .refused
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Planner {

    // --- [VALUE_WRITES]

    func write(_ value: AttributeScalar, requested: AttributeScalar, stepping: Double?) async throws(AutomationError) -> ActionStep.PlannedStep {
        let isEditing = read.role == .textField && value.is(\.text) && !asyncValueWrite && read.actions.contains(.confirm)
        try await element.requestKeyboardFocus(isEditing, within: session.policy.limits.ancestors)
        let expected = expecting(value, before: shown)
        do throws(AccessibilityError) { try await element.attribute(attribute)(assign: .init(value)) } catch .unansweredMayHaveRun { return planned(.uncertain(expected)) } catch
            where error.isUnsupportedWrite
        {
            let refusal = AutomationError(error)
            return switch stepping {
            case let goal?: try await approach(goal).with { $0.tried.insert(.accessibility(refusal), at: 0) }
            case nil: try await entered(value, as: requested, after: [.accessibility(refusal)])
            }
        } catch { throw AutomationError(error) }
        return planned(.answered(expected))
    }

    func adjustment(from value: Double, toward goal: Double) -> NSAccessibility.Action? {
        let action: NSAccessibility.Action = value < goal ? .increment : .decrement
        return value != goal && read.actions.contains(action) ? action : nil
    }

    func approach(_ goal: Double) async throws(AutomationError) -> ActionStep.PlannedStep {
        var value = try AutomationError.require(policy.stepLimit > 0 ? shown?.number : nil, or: .readBack(shown))
        let expected = expecting(.number(goal), before: shown)
        var count = 0
        var matched: Bool { AttributeScalar.number(value).states(.number(goal), within: increment) }
        func advance() async throws(AccessibilityError) -> Result<Double, AccessibilityError>? {
            try AccessibilityError.checkCancellation()
            switch adjustment(from: value, toward: goal) {
            case let action?: try await element.perform(action)
            case nil: return nil
            }
            count += 1
            do throws(AccessibilityError) {
                let next = try await element.attribute(attribute)().scalar?.number
                return .success(try next.required())
            } catch where error != .cancelled { return .failure(error) }
        }
        do throws(AccessibilityError) {
            while !matched, count < policy.stepLimit, let observation = try await advance() {
                switch observation {
                case .success(let next) where abs(goal - next) < abs(goal - value): value = next
                case .success: return planned(.answered(expected))
                case .failure(let error): return planned(.answered(expected), observationFailure: AutomationError(error))
                }
            }
            try AccessibilityError.require(matched || !Task.isCancelled, .cancelled)
            return planned(matched ? .proven(.value, route: count == 0 ? nil : .accessibility) : .answered(expected))
        } catch .unansweredMayHaveRun { return planned(.uncertain(expected)) } catch where count == 0 { throw AutomationError(error) } catch .cancelled {
            return planned(.proven(.unanswered), observationFailure: AutomationError([.readBack(.number(value)), .cancelled]))
        } catch { return planned(.answered(expected), [.accessibility(AutomationError(error))]) }
    }

    // --- [TEXT_SELECTION]

    func select(_ range: ActionStep.TextRange, replacing text: String?) async throws(AutomationError) -> ActionStep.PlannedStep {
        let readable = try read.readableContent.id
        let value = try await AutomationError.catching { try await readable.fullText() } ?? ""
        let found: Range<Int>? =
            switch range {
            case .text(let sought): value.range(of: sought).map { NSRange($0, in: value) }.map { $0.location..<NSMaxRange($0) }
            case .characters(let span):
                span.lowerBound >= 0 && span.upperBound <= value.utf16.count
                    && [span.lowerBound, span.upperBound].allSatisfy { offset in String.Index(utf16Offset: offset, in: value).samePosition(in: value.unicodeScalars) != nil } ? span : nil
            }
        let submitted = try await submitSelection(range, at: found, in: value)
        let replacing = text.flatMap { $0.utf16.elementsEqual(submitted.sought.utf16) ? nil : $0 }
        return switch (submitted.position, replacing) {
        case (let position?, let inserted?): try await replace(inserted, at: .init(text: submitted.sought, position: position), in: value)
        case (nil, _), (.some, nil): try await confirm(submitted, at: found, in: value, replacing: replacing, isReplacement: text != nil)
        }
    }

    private func submitSelection(
        _ range: ActionStep.TextRange, at found: Range<Int>?, in value: String
    ) async throws(AutomationError) -> (sought: String, position: ActionStep.Selection.Position?, attempts: [ActionStep.StepOutcome.Attempt], mismatch: AutomationError) {
        let unmatched = AutomationError.unmatched(SearchError(subject: "text", query: "\(range)", candidates: []))
        let match = found.map { span in (value as NSString).substring(with: NSRange(span)) }
        let exact: Result<ActionStep.Selection.Position, AccessibilityError>? =
            switch found {
            case let span?: await Result { () async throws(AccessibilityError) in try await element.select(span) }
            case nil: nil
            }
        let uncertain = [ActionStep.StepOutcome.Attempt.accessibility(.unansweredMayHaveRun)]
        switch (exact, match, range) {
        case (.success(let position)?, let match?, _): return (match, position, [], .readBack(nil))
        case (.failure(.unansweredMayHaveRun)?, let match?, _): return (match, nil, uncertain, .readBack(nil))
        case (.failure(let error)?, _, _) where !error.isUnsupportedWrite: throw AutomationError(error)
        case (_, _, .characters): throw unmatched
        case (_, _, .text(let query)):
            do throws(AccessibilityError) {
                try await element.selectText(.init(searchStrings: [query]))
                return (match ?? query, nil, [], unmatched)
            } catch .unansweredMayHaveRun { return (match ?? query, nil, uncertain, unmatched) } catch { throw error.isUnsupportedWrite ? unmatched : AutomationError(error) }
        }
    }

    private func confirm(
        _ submitted: (sought: String, position: ActionStep.Selection.Position?, attempts: [ActionStep.StepOutcome.Attempt], mismatch: AutomationError), at found: Range<Int>?, in value: String,
        replacing: String?, isReplacement: Bool
    ) async throws(AutomationError) -> ActionStep.PlannedStep {
        let (sought, attempts) = (submitted.sought, submitted.attempts)
        let observed = await Result { () async throws(AccessibilityError) in
            try await element.access(priority: .high) { raw throws(AccessibilityError) in try element.currentSelection(on: raw, preferring: submitted.position) }
        }
        switch (observed, replacing) {
        case (.failure(let error), _): return planned(.proven(.unanswered), attempts, observationFailure: AutomationError(error))
        case (.success((let selected, let current)), _)
        where selected?.utf16.elementsEqual(sought.utf16) != true || current.map({ $0.range.count != sought.utf16.count }) == true || found.map({ current?.range != $0 }) == true:
            return planned(.proven(.unanswered), attempts, observationFailure: submitted.mismatch)
        case (.success((_, nil)), _) where isReplacement || !attempts.isEmpty: return planned(.proven(.unanswered), attempts, observationFailure: .readBack(nil))
        case (.success, _) where isReplacement && !attempts.isEmpty: return planned(.proven(.unanswered), attempts)
        case (.success((_, let current?)), let inserted?):
            let selection = ActionStep.Selection(text: sought, position: current)
            return switch (found, value.isEmpty) {
            case (.some, _): try await replace(inserted, at: selection, in: value)
            case (nil, true): try await replaceSelected(inserted, matching: selection, readBack: .change)
            case (nil, false): planned(.proven(.unanswered), observationFailure: submitted.mismatch)
            }
        case (.success, _): return planned(.proven(isReplacement ? .unchanged : .value), attempts)
        }
    }

    private func replace(_ inserted: String, at selection: ActionStep.Selection, in value: String) async throws(AutomationError) -> ActionStep.PlannedStep {
        let expected = (value as NSString).replacingCharacters(in: NSRange(selection.position.range), with: inserted)
        return try await replaceSelected(inserted, matching: selection, readBack: expecting(.text(expected), before: .text(value)))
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
        case .success(.failure(let error)?) where error.isUnsupportedWrite:
            try await aim([Input(entering: inserted)], readBack: readBack, tried: [.accessibility(AutomationError(error))], selection: selection)
        case .failure(.unansweredMayHaveRun), .success(.failure(.unansweredMayHaveRun)?):
            readBack.change != nil ? planned(.proven(.unanswered), [.accessibility(.unansweredMayHaveRun)]) : planned(.uncertain(readBack))
        case .failure(let error): planned(.proven(.unanswered), observationFailure: AutomationError(error))
        case .success(.failure(let error)?): throw AutomationError(error)
        }
    }
}

extension ActionStep.StepOutcome {
    mutating func interrupted(by failure: AutomationError) {
        (tried, observationFailure) = failure == .unansweredMayHaveRun ? (tried + [.accessibility(failure)], observationFailure) : (tried, failure)
    }

    fileprivate init(_ scoped: (value: Self, activation: ApplicationSession.ActivationState?, restored: AutomationError?)) {
        self = scoped.value.with { outcome in
            outcome.activation = scoped.activation ?? outcome.activation
            outcome.restored = AutomationError([outcome.restored, scoped.restored])
        }
    }
}

extension ActionStep.StepOutcome.Attempt { static func accessibility(_ failure: AutomationError) -> Self { Self(route: .accessibility, failure: failure) } }

extension Element {
    fileprivate func select(_ span: Range<Int>) async throws(AccessibilityError) -> ActionStep.Selection.Position {
        try await access(priority: .high, call: .action) { raw throws(AccessibilityError) in
            try AccessibilityError.require(!raw.isTextProtected(), .absent)
            do throws(AccessibilityError) {
                try AccessibilityError.require(raw.isSettable(.selectedTextRange), .unsupported)
                try raw.set(.selectedTextRange, to: .characterRange(span))
                return .init(range: span)
            } catch where error.isUnsupportedWrite {
                let markers = try textMarkerRange(for: span, on: raw).required(or: .unsupported)
                try select(markers, on: raw)
                return .init(range: span, usesMarkers: true)
            }
        }
    }

    func selectionMatches(_ selection: ActionStep.Selection?) async throws(AccessibilityError) -> Bool {
        switch selection {
        case let selection?: try await access(priority: .high) { raw throws(AccessibilityError) in try selectionMatches(selection, on: raw) }
        case nil: true
        }
    }

    fileprivate func selectionMatches(_ selection: ActionStep.Selection, on raw: AXUIElement) throws(AccessibilityError) -> Bool {
        let current = try currentSelection(on: raw, preferring: selection.position)
        return current.position == selection.position && selection.position.range.count == selection.text.utf16.count && current.text?.utf16.elementsEqual(selection.text.utf16) == true
    }

    fileprivate func currentSelection(
        on raw: AXUIElement, preferring position: ActionStep.Selection.Position? = nil
    ) throws(AccessibilityError) -> (text: String?, position: ActionStep.Selection.Position?) {
        let read = try raw.unprotected { () throws(AccessibilityError) in try selection(on: raw, preferringMarkers: position?.usesMarkers == true).required() }.required(or: .absent)
        let current = read.range.map { range in ActionStep.Selection.Position(range: range, usesMarkers: read.markers != nil) }
        return (read.text, position?.usesMarkers == false && current?.usesMarkers == true ? nil : current)
    }
}
