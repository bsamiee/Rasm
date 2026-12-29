internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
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
        var unrestored: AutomationError?
        var aimed: ElementReference?
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    func requireAccessibility(through policy: ActionPolicy) throws(AutomationError) {
        switch InputRoute.Kind.allowed(from: from, through: policy.through).contains(.accessibility) {
        case true: ()
        case false: throw .undelivered(routes: [])
        }
    }

    func run(
        on session: ApplicationSession, among windowRecords: IdentifiedArrayOf<WindowRecord>, clipboard: ElementReference?, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> StepOutcome {
        let allowed = InputRoute.Kind.allowed(from: from, through: environment.policy.through)
        switch (from, allowed.isEmpty) {
        case (.source, _), (_, true): throw .undelivered(routes: [])
        case (_, false): ()
        }
        try AutomationError.checkCancellation()
        switch action {
        case .arrange, .set(.rect), .select, .replace: try requireAccessibility(through: environment.policy)
        case .press, .set, .copy, .input: ()
        }
        return switch (action, target) {
        case (.press(let name), let target?) where target.bound != nil && allowed.contains(.accessibility):
            switch await Result(catching: { () async throws(AutomationError) in try await session.invoke(name, on: target) }) {
            case .success(let outcome): outcome.with { $0.route = .accessibility }
            case .failure(.unansweredMayHaveRun): StepOutcome(proof: .unanswered, route: .accessibility, tried: [.accessibility(.unansweredMayHaveRun)])
            case .failure(let failure): throw failure
            }
        case (.arrange(let arrangement, let motion), let target?):
            try await session.applyArrangement(arrangement, at: target, among: windowRecords, motion: motion, policy: environment.policy, clock: environment.clock)
        case (.set(let value), let target?) where target == clipboard:
            switch value.text {
            case let text?: try await copied(.text(value: text))
            case nil: throw .invalidValue(value)
            }
        case (.copy(let content), let target?) where target == clipboard: try await copied(content)
        case (.copy, _): throw .refused
        case (.input(let input, _), nil): try await reaching(input.path.compactMap { point in point.element }, among: windowRecords, on: session, environment: environment)
        case (_, _): try await reaching([target].compactMap(\.self), among: windowRecords, on: session, environment: environment)
        }
    }

    private func copied(_ content: Pasteboard.Content) async throws(AutomationError) -> StepOutcome {
        try await Pasteboard.write(content, to: .general)
        return StepOutcome(proof: .accepted)
    }

    private func reaching(
        _ targets: [ElementReference], among windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> StepOutcome {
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
        switch closed {
        case []: return try await execute(among: windowRecords, on: session, environment: environment)
        default:
            try requireAccessibility(through: environment.policy)
            let scoped = try await session.presenting(
                closed, foreground: environment.policy.foreground, retained: { outcome in outcome.openedContainer != nil }, clock: environment.clock,
                { _ async throws(AutomationError) in try await execute(among: AutomationError.catching { try session.connection.windows() }, on: session, environment: environment) })
            return scoped.value.with { outcome in
                outcome.activation = scoped.activation ?? outcome.activation
                outcome.restored = AutomationError([outcome.restored, scoped.restored])
            }
        }
    }

    private func execute(
        among windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> StepOutcome {
        let process = session.instance.process.pid
        let placed = await session.placements()
        let initialContainer = await session.container(of: aimed)
        let changes = session.live.stream()
        let scroll = try await scrolling(on: session, windowRecords: windowRecords, policy: environment.policy)
        var prepared: PreparedStep =
            switch (action, target, scroll?.plan) {
            case (_, _, let plan?): PreparedStep(planned: plan, aimed: aimed)
            case (.input(let input, let windows), nil, nil): try await pointing(input, in: windows, after: scroll?.area, on: session, windowRecords: windowRecords, environment: environment)
            case (.press, let target?, _), (.set, let target?, _), (.select, let target?, _), (.replace, let target?, _), (.input, let target?, _):
                try await targeting(target, among: windowRecords, on: session, environment: environment)
            case (.arrange, _, _), (.copy, _, _), (_, nil, _): throw .refused
            }
        switch prepared.planned.plan {
        case .posting(let window, let inputs, .position(let area)) where aimed != nil && InputRoute.Kind.allowed(from: from, through: environment.policy.through).contains(.accessibility):
            prepared.planned.plan = .posting(window: window, inputs: inputs, readBack: .position(try await area.sampled()))
        default: break
        }
        let foreign =
            prepared.planned.window.flatMap { number in windowRecords[id: number]?.ownerPID ?? (try? session.connection.window(id: number, reading: []))?.ownerPID }.map { owner in owner != process }
            ?? false
        let targetContainer = await session.container(of: prepared.aimed) ?? initialContainer
        let receiver = ApplicationSession.ActionTarget(window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, container: targetContainer, placed: placed)
        return try await Delivery(step: self, session: session, target: receiver, foreign: foreign, windowRecords: windowRecords, environment: environment).outcome(
            of: prepared, scroll: scroll?.area, amid: changes)
    }

    func targeting(
        _ target: ElementReference, among windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> PreparedStep {
        try await session.requireReachable(control: target, window: nil)
        let opening: (action: NSAccessibility.Action?, validating: Bool)
        let firstPlan = await Result { () async throws(AutomationError) in try await session.plan(self, on: target, among: windowRecords, presented: false, policy: environment.policy) }
        switch firstPlan {
        case .success(let read):
            switch read.plan {
            case .opening(let action): opening = (action, false)
            default: return PreparedStep(planned: read, aimed: target)
            }
        case .failure(.disabled) where await session.isUnopenedMenuItem(target): opening = (nil, true)
        case .failure(let failure): throw failure
        }
        try requireAccessibility(through: environment.policy)
        let keeping =
            switch action {
            case .press: opening.action != nil
            case .arrange, .set, .copy, .select, .replace, .input: false
            }
        let ref: Int =
            switch await session.number(of: target) {
            case let ref?: ref
            case nil: throw .notOpen(nearest: nil)
            }
        let presented = try await session.presenting([ref], foreground: environment.policy.foreground, by: opening.action, keeping: keeping, validating: opening.validating, clock: environment.clock) {
            containers async throws(AutomationError) in
            (
                plan: try await session.plan(self, on: target, among: AutomationError.catching { try session.connection.windows() }, presented: opening.action != nil, policy: environment.policy),
                shown: containers.last?.ref
            )
        }
        let shown: Int? = keeping ? presented.value.shown : nil
        let planned: PlannedStep =
            switch (shown, presented.activation) {
            case (.some, nil): PlannedStep(window: presented.value.plan.window, plan: .proven(.unchanged, route: nil))
            default: presented.value.plan
            }
        return PreparedStep(planned: planned, activation: presented.activation, openedContainer: shown, unrestored: presented.restored, aimed: target)
    }
}

extension ActionStep.Planner {
    func write(_ value: AttributeScalar, requested: AttributeScalar, stepping: Double?) async throws(AutomationError) -> ActionStep.PlannedStep {
        switch (read.role, value) {
        case (.textField?, .text) where !asyncValueWrite && read.actions.contains(.confirm): _ = try await element.requestKeyboardFocus(within: session.policy.lineageLimit)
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
        let start: Double =
            switch shown?.number {
            case let number? where policy.stepLimit > 0: number
            default: throw .readBack(shown)
            }
        let expected = expecting(.number(goal), before: shown)
        let steps = (0..<policy.stepLimit).async.reductions((value: start, stop: Result<ActionStep.PlannedStep, AutomationError>?.none)) { state, index in
            let direction: NSAccessibility.Action
            switch state.value {
            case let value where AttributeScalar.number(value).states(.number(goal), within: increment): return (value, .success(planned(.proven(.value, route: index == 0 ? nil : .accessibility))))
            case ..<goal: direction = .increment
            default: direction = .decrement
            }
            do throws(AccessibilityError) { try await element.action(direction)() } catch where error.cause == .unansweredMayHaveRun {
                return (state.value, .success(planned(.uncertain(expected))))
            } catch where index == 0 { return (state.value, .failure(AutomationError(error))) } catch {
                return (state.value, .success(planned(.answered(expected), [.accessibility(AutomationError(error))])))
            }
            do throws(AccessibilityError) {
                return switch try await element.attribute(attribute)().scalar?.number {
                case let next? where abs(goal - next) < abs(goal - state.value): (next, nil)
                default: (state.value, .success(planned(.answered(expected))))
                }
            } catch { return (state.value, .success(planned(.answered(expected), observationFailure: AutomationError(error)))) }
        }
        return try await steps.compactMap(\.stop).first { _ in true }?.get() ?? planned(.answered(expected))
    }

    // --- [TEXT]

    func select(_ range: ActionStep.TextRange, replacing text: String?) async throws(AutomationError) -> ActionStep.PlannedStep {
        let content = try read.readableContent
        let value: String =
            switch content.text(.value) {
            case let text? where !text.isEmpty: text
            default: try await AutomationError.catching { try await element.access { raw throws(AccessibilityError) in try raw.textViaMarkers() } } ?? ""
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
        let offered = try await AutomationError.catching { try await element.capabilities([.parameterizedAttributes]).parameterizedAttributeNames?.available() }
        do throws(AccessibilityError) {
            try await element.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                switch offered?.contains(.selectTextWithCriteria) {
                case true? where try !raw.isTextProtected():
                    let criteria = ["AXSelectTextSearchStrings": [sought]] as CFDictionary
                    try raw.answer(to: .selectTextWithCriteria, passing: criteria, call: .action).answer.check(process: raw.process, call: .action)
                default: throw .unsupported
                }
            }
        } catch where error.unsupportedWrite { throw unmatched } catch where error.cause == .unansweredMayHaveRun {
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
                let protected = try raw.isTextProtected()
                do throws(AccessibilityError) {
                    let attribute: NSAccessibility.Attribute =
                        switch protected {
                        case true: throw .absent
                        case false where try raw.isSettable(.selectedTextRange): .selectedTextRange
                        case false: throw .unsupported
                        }
                    try raw.set(attribute, to: .characterRange(span))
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
        case .success(true): planned(.proven(proof))
        case .success(false): planned(.proven(.unanswered), observationFailure: .readBack(nil))
        case .failure(let error): planned(.proven(.unanswered), observationFailure: AutomationError(error))
        }
    }

    private func replaceSelection(with inserted: String, at selection: ActionStep.Selection, in value: String) async throws(AutomationError) -> ActionStep.PlannedStep {
        let expected = (value as NSString).replacingCharacters(in: NSRange(selection.position.range), with: inserted)
        return switch expected == value {
        case true: await confirmedSelection(selection, proof: .unchanged)
        case false: try await replaceSelected(inserted, matching: selection, readBack: expecting(.text(expected), before: .text(value)))
        }
    }

    private func replaceSelected(_ inserted: String, matching selection: ActionStep.Selection, readBack: ActionStep.ReadBack) async throws(AutomationError) -> ActionStep.PlannedStep {
        let write = await Result { () async throws(AccessibilityError) -> Result<Void, AccessibilityError>? in
            try await element.access(priority: .high, call: .action) { raw throws(AccessibilityError) -> Result<Void, AccessibilityError>? in
                let settable = Result { () throws(AccessibilityError) in try raw.isSettable(.selectedText) }
                return switch try element.selectionMatches(selection, on: raw) {
                case true:
                    Result { () throws(AccessibilityError) in
                        switch try settable.get() {
                        case true: try raw.set(.selectedText, to: .text(value: inserted))
                        case false: throw .unsupported
                        }
                    }
                case false: nil
                }
            }
        }
        return switch write {
        case .success(nil): planned(.proven(.unanswered), observationFailure: .readBack(nil))
        case .success(.success?) where readBack.change != nil: planned(.answered(.posting))
        case .success(.success?): planned(.answered(readBack))
        case .success(.failure(let error)?) where error.unsupportedWrite:
            try await aim([Input(entering: inserted)], readBack: readBack, tried: [.accessibility(AutomationError(error))], selection: selection)
        case .failure(let error) where error.cause == .unansweredMayHaveRun, .success(.failure(let error)?) where error.cause == .unansweredMayHaveRun:
            switch readBack {
            case .change: planned(.proven(.unanswered), [.accessibility(.unansweredMayHaveRun)])
            default: planned(.uncertain(readBack))
            }
        case .failure(let error): planned(.proven(.unanswered), observationFailure: AutomationError(error))
        case .success(.failure(let error)?): throw AutomationError(error)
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
        let text: String? =
            switch try raw.isTextProtected() {
            case true: throw .absent
            case false: try raw.value(.selectedText)?.string
            }
        let indexed: Range<Int>? =
            switch position {
            case .markers?: nil
            case .characters?, nil: try raw.value(.selectedTextRange)?.characterRange
            }
        switch (indexed, position) {
        case (let range?, _):
            let selected: String? =
                switch (text, range.isEmpty) {
                case (let text?, _): text
                case (nil, true): ""
                case (nil, false): try self.stringForRange.attribute.value(passing: range, on: self)
                }
            return (selected, .characters(range))
        case (nil, .characters?): return (text, nil)
        case (nil, _):
            let markers = try textMarkerRange(on: raw)
            let offsets = try markers.flatMap { range throws(AccessibilityError) in try textOffsets(of: range, on: raw) }
            let selected: String? =
                switch (text, offsets?.isEmpty) {
                case (let text?, _): text
                case (nil, true?): ""
                default: try markers.flatMap { range throws(AccessibilityError) in try self.text(in: range, on: raw) }
                }
            return (selected, offsets.map(ActionStep.Selection.Position.markers))
        }
    }
}
