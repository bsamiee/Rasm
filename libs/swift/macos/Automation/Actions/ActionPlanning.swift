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
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import Search
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct Planner: Sendable {
        private static let windowChromeSubroles: Set<NSAccessibility.Subrole> = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton]

        let step: ActionStep
        let read: ElementSnapshot<Element>
        let content: ElementSnapshot<Element>?
        let attribute: NSAccessibility.Attribute
        let session: ApplicationSession
        let windowRecords: IdentifiedArrayOf<WindowRecord>
        let presented: Bool
        let policy: ActionPolicy
        let sample: ActionStep.Sample?
        let located: CGWindowID?
        let foreignWindow: Bool

        var element: Element { read.id }
        var routes: ArraySlice<InputRoute.Kind> { InputRoute.Kind.allowed(from: step.from, through: policy.through) }
        var accessible: Bool { routes.contains(.accessibility) }
        var emptyAllowsNewline: Bool { read.role == .textArea || asyncValueWrite }
        var asyncValueWrite: Bool { read.values[.chromeAXNodeId] != nil || read.values[.domIdentifier] != nil || element.owner != nil }
        var nonAtomicEditable: Bool { read.values[.chromeAXNodeId] != nil && read.values[.editableAncestor] != nil && (!read.children.isEmpty || (read.role != .textField && read.role != .textArea)) }
        var shown: AttributeScalar? { content?.values[attribute]?.scalar }
        var increment: Double? { content?.values[.valueIncrement]?.number }

        func planned(_ plan: ExecutionPlan, _ tried: [StepOutcome.Attempt] = [], observationFailure: AutomationError? = nil) -> PlannedStep {
            PlannedStep(window: located, plan: plan, tried: tried, observationFailure: observationFailure)
        }

        // --- [INPUT]

        private var receiving: (host: CGWindowID, drawing: CGWindowID) {
            get async throws(AutomationError) {
                let windows = try await AutomationError.catching { try await element.inputWindows(using: windowRecords) }
                return switch windows.receiver ?? located {
                case let drawing?: (windows.host ?? located ?? drawing, drawing)
                case nil: throw .absent
                }
            }
        }

        private func requireInput(after tried: [StepOutcome.Attempt]) throws(AutomationError) {
            switch routes.contains(.window) || routes.contains(.focused) {
            case true: ()
            case false: throw .undelivered(routes: tried)
            }
        }

        private func clickInput() async throws(AutomationError) -> Input<Sample> {
            let revealed: Sample? =
                switch (sample, accessible) {
                case (let sample?, _): sample
                case (nil, false): throw .undelivered(routes: [])
                case (nil, true):
                    try await AutomationError.catching {
                        try await element.access(priority: .high, call: .action) { target throws(AccessibilityError) -> Sample? in
                            switch try target.actions().contains(.scrollToVisibleAction) {
                            case false: return nil
                            case true:
                                do throws(AccessibilityError) { try target.perform(.scrollToVisibleAction) } catch where error.isAbsent { return nil }
                                let values = try target.attributes([.activationPoint, .position, .size]).answered().values
                                return Sample.aimed(within: values.frame, at: values[.activationPoint]?.point)
                            }
                        }
                    }
                }
            return switch revealed {
            case let sample?: Input(.button(.left), along: [sample])
            case nil: throw .absent
            }
        }

        private func click(after tried: [StepOutcome.Attempt] = []) async throws(AutomationError) -> PlannedStep {
            try requireInput(after: tried)
            let input = try await clickInput()
            return planned(.posting(window: try await receiving.drawing, inputs: [input], readBack: .change), tried)
        }

        func aim(_ typed: [Input<Sample>], readBack: ReadBack, tried: [StepOutcome.Attempt] = [], selection: Selection? = nil) async throws(AutomationError) -> PlannedStep {
            try requireInput(after: tried)
            let windows = try await receiving
            switch read.role {
            case .window? where selection == nil:
                let current = try await AutomationError.catching { try await session.applicationRoot.keyboardWindow(windows.host, among: windowRecords, by: session.instance.process.pid) }
                let input = ExecutionPlan.posting(window: current?.drawing ?? windows.drawing, inputs: typed, readBack: readBack)
                return PlannedStep(window: windows.host, plan: input, tried: tried, needsPromotion: current?.drawing == nil)
            default: break
            }
            let focused = try await element.acceptsKeyboardFocus(within: session.policy.lineageLimit)
            let inputs: [Input<Sample>] =
                switch (typed.first?.pacing.edge, focused, accessible) {
                case _ where selection != nil: typed
                case (.up, _, _), (_, true, _): typed
                case (_, false, true) where try await element.requestKeyboardFocus(within: session.policy.lineageLimit): typed
                default: [try await clickInput()] + typed
                }
            let plan = ExecutionPlan.posting(window: windows.drawing, inputs: inputs, readBack: readBack)
            return PlannedStep(window: windows.host, plan: plan, tried: tried, focus: (element, selection), needsPromotion: !focused)
        }

        // --- [PRESSES]

        func press(_ action: NSAccessibility.Action) async throws(AutomationError) -> PlannedStep {
            let children: [Element] =
                switch (action, accessible, presented) {
                case (.press, true, false) where !read.actions.contains(.press):
                    try AutomationError.catching {
                        _ = try read.metadata.actions.required(or: .missing).observedValue
                        let index = try read.observations.firstIndex { $0.name == .children }.required(or: .missing)
                        switch (read.role, read.referenceFailures[index]?.first) {
                        case (.row, _): return []
                        case (_, let failure?): throw failure
                        default:
                            let value = try read.observations[index].observation.value(process: element.process?.pid)
                            return try value?.list.required().map { slot throws(AccessibilityError) in try slot.element.required() } ?? []
                        }
                    }
                default: []
                }
            let pressable = try await children.concurrentMap { child async throws(AutomationError) -> Element? in
                let answer = await Result { () async throws(AccessibilityError) in try await child.supports(.press) }
                let supported: Bool? = try AutomationError.catching { try answer.observedValue }
                return switch supported {
                case true?: child
                default: nil
                }
            }.compactMap(\.self)
            switch (action, accessible, pressable.count) {
            case _ where presented: return planned(.proven(.change))
            case (_, _, 1): return try await delegated(to: pressable[0])
            case (_, _, 2...):
                let request = ElementSnapshotRequest(attributes: [.roleDescription, .role, .title, .description, .attributedDescription], retryingOmissions: true, excludingProtectedContent: true)
                let snapshots = await element.client.snapshots(pressable.map { ($0, request) })
                let names = snapshots.map { reply -> String in
                    switch reply {
                    case .success(let sibling) where sibling.canDisclose:
                        let role = sibling.text(.roleDescription) ?? (sibling.role ?? .unknown).rawValue
                        return sibling.label(recognized: nil).map { "\(role) \(String(reflecting: $0.text))" } ?? role
                    default: return NSAccessibility.Role.unknown.rawValue
                    }
                }
                throw .unmatched(SearchError(subject: "item", query: nil, candidates: names))
            case (.press, _, _) where foreignWindow && read.role != .menuBarItem: return try await click()
            case (.showMenu, true, _): return planned(.opening(action: action))
            case (.press, true, _) where read.actions.contains(.press) && read.opensPopup: return planned(.opening(action: action))
            case (.press, true, _) where read.role == .row && !read.actions.contains(.press): return try await selectRow()
            case (.press, false, _): return try await click()
            case (_, true, _): return try await perform(action)
            case (_, false, _): throw .undelivered(routes: [])
            }
        }

        func delegated(to child: Element) async throws(AutomationError) -> PlannedStep {
            let inner = try await ActionStep(.press(.press), on: step.target, from: step.from).plan(on: child, in: session, among: windowRecords, presented: presented, policy: policy)
            switch inner.plan {
            case .opening(let opening):
                do throws(AutomationError) {
                    try await session.press(child, action: opening)
                    return PlannedStep(window: inner.window ?? located, plan: .answered(.change))
                } catch where error == .unansweredMayHaveRun { return PlannedStep(window: inner.window ?? located, plan: .uncertain(.change)) }
            case .proven, .answered, .uncertain, .pressing, .posting: return inner
            }
        }

        private func selectRow(_ selected: Bool? = nil) async throws(AutomationError) -> PlannedStep {
            try step.requireAccessibility(through: policy)
            let owner: Attribute<[Element], ReadWrite<[Element]>>.Binding? = try await element.nearest(within: session.policy.lineageLimit) { ancestor async throws(AccessibilityError) in
                switch try await ancestor.selectedRows.writable() {
                case true: ancestor.selectedRows
                case false where try await ancestor.selectedChildren.writable(): ancestor.selectedChildren
                case false: nil
                }
            }
            return switch (owner, selected) {
            case (let owner?, _): try await selectRow(using: owner, selected: selected)
            case (nil, nil): try await click()
            case (nil, .some): throw .undelivered(routes: [])
            }
        }

        private func selectRow(using owner: Attribute<[Element], ReadWrite<[Element]>>.Binding, selected: Bool?) async throws(AutomationError) -> PlannedStep {
            let target = element
            let name = owner.attribute.name
            let expected = Mutex<Set<AXElementHandle>?>(nil)
            let attempts: [StepOutcome.Attempt]
            do throws(AccessibilityError) {
                let proof = try await owner.element.access(priority: .high, call: .action) { raw throws(AccessibilityError) -> StepOutcome.Proof in
                    _ = try target.receiver()
                    let row = AXElementHandle(target.element)
                    let members: [AXElementHandle]
                    switch selected {
                    case nil: members = [row]
                    case let selected?:
                        let value = try raw.observation(of: name).requiredValue(process: raw.process)
                        let held = try value.list.required().map { member throws(AccessibilityError) in try member.element.required() }
                        switch (selected, held.contains(row)) {
                        case (true, false): members = held + [row]
                        case (false, true): members = held.filter { $0 != row }
                        default: return .unchanged
                        }
                        expected.withLock { $0 = Set(members) }
                    }
                    try raw.set(name, to: .list(values: members.map(AttributeValue<AXElementHandle>.element(id:))))
                    return .accepted
                }
                switch proof {
                case .unchanged: return planned(.proven(proof, route: nil))
                default: attempts = []
                }
            } catch where error.cause == .unansweredMayHaveRun { attempts = [.accessibility(.unansweredMayHaveRun)] } catch where error.unsupportedWrite && selected == nil {
                return try await click(after: [.accessibility(AutomationError(error))])
            } catch { throw AutomationError(error) }
            do throws(AccessibilityError) {
                let held = try await owner()
                let matches =
                    switch (selected, expected.withLock(\.self)) {
                    case (nil, _): held.contains(target)
                    case (.some, let members?): Set(held.map { AXElementHandle($0.element) }) == members
                    case (.some, nil): false
                    }
                return switch matches {
                case true: planned(.proven(.value), attempts)
                case false: planned(.proven(.unanswered), attempts, observationFailure: .readBack(nil))
                }
            } catch { return planned(.proven(.unanswered), attempts, observationFailure: AutomationError(error)) }
        }

        func perform(_ action: NSAccessibility.Action) async throws(AutomationError) -> PlannedStep {
            let expectation = PressExpectation(
                beforeMark: content?.observations.first { $0.name == .menuItemMarkChar && read.role == .menuItem }?.observation, beforeValue: content?.values[.value]?.scalar)
            switch action {
            case .press where read.actions.contains(.press) && (read.role == .menuItem || read.subrole.map(Self.windowChromeSubroles.contains) == true):
                return planned(.pressing(element: element, action: action, readBack: nil, expectation: expectation))
            default:
                do throws(AutomationError) { try await session.press(element, action: action) } catch where error[case: \.accessibility]?.code == .actionUnsupported && action == .press {
                    return try await pressAncestor(after: error)
                } catch where error[case: \.accessibility]?.code == .actionUnsupported { return try await namedAction(action, after: error) } catch where error == .unansweredMayHaveRun {
                    return planned(.uncertain(.change))
                }
                do throws(AccessibilityError) {
                    return switch try await expectation.changed(by: action, on: element) {
                    case true: planned(.proven(.value))
                    case false: planned(.proven(.accepted))
                    }
                } catch { return planned(.proven(.accepted), observationFailure: AutomationError(error)) }
            }
        }

        private func pressAncestor(after refusal: AutomationError) async throws(AutomationError) -> PlannedStep {
            let ancestor = try await element.nearest(within: session.policy.lineageLimit) { parent async throws(AccessibilityError) -> Element?? in
                switch try await parent.role() {
                case .window, .application, .webAreaRole: .some(nil)
                case _ where try await parent.supports(.press): .some(parent)
                default: nil
                }
            }.flatMap(\.self)
            let tried: [StepOutcome.Attempt] = [.accessibility(refusal)]
            switch ancestor {
            case let target?: return try await acknowledged(.press, on: target, after: tried)
            case nil: return try await click(after: tried)
            }
        }

        private func acknowledged(_ action: NSAccessibility.Action, on target: Element, after tried: [StepOutcome.Attempt]) async throws(AutomationError) -> PlannedStep {
            do throws(AutomationError) {
                try await session.press(target, action: action)
                return planned(.proven(.accepted), tried)
            } catch where error == .unansweredMayHaveRun { return planned(.uncertain(.change), tried) }
        }

        private func namedAction(_ requested: NSAccessibility.Action, after refusal: AutomationError) async throws(AutomationError) -> PlannedStep {
            var request = ElementSnapshotRequest(attributes: [], details: [.actionDescriptions])
            request.excludingActionDescriptions = [requested]
            let metadata = try await AutomationError.catching { try await element.snapshot(request).metadata }
            let actions = try AutomationError.catching { try metadata.actions.required(or: .missing).get() }
            let matching = try AutomationError.catching {
                let labels = try metadata.descriptions.required(or: .missing)
                return try OrderedSet(actions).subtracting([requested]).filter { action throws(AccessibilityError) in
                    let reply = try labels[action].required(or: .missing)
                    let label = try reply.get().required(or: .missing)
                    return label == requested.rawValue
                }
            }
            return switch (matching.count, matching.first) {
            case (1, .raise?): throw .invalidStep(field: .action, rules: [.disallowedAction(.raise)])
            case (1, let action?): try await acknowledged(action, on: element, after: [.accessibility(refusal)])
            case (0, _): throw .unmatched(SearchError(subject: "action", reason: .missing, query: requested.rawValue, candidates: actions.map(\.rawValue)))
            case (_, _): throw .unmatched(SearchError(subject: "action", reason: .ambiguous, query: requested.rawValue, candidates: matching.map(\.rawValue)))
            }
        }

        // --- [ASSIGNMENT]

        func assign(_ target: AttributeScalar) async throws(AutomationError) -> PlannedStep {
            let value: AttributeScalar =
                switch (attribute, shown, target) {
                case (.selected, _, .number(0)): .bool(false)
                case (.selected, _, .number(1)): .bool(true)
                case (.selected, _, _), (_, .bool, _): target.text.flatMap(Bool.init).map(AttributeScalar.bool) ?? target
                case (_, .number, _): target.number.map(AttributeScalar.number) ?? target
                case (_, .date, _): try target.text.map { text throws(AutomationError) -> AttributeScalar in .date(try AutomationError.catching { try Date(text, strategy: .iso8601) }) } ?? target
                default: target
                }
            let allowed = content?.values[.allowedValues]?.list?.compactMap(\.scalar) ?? []
            let item: String?
            switch value {
            case _ where !allowed.isEmpty && !allowed.contains(where: { option in option.states(value) }):
                throw .unmatched(SearchError(subject: "value", query: value.description, candidates: allowed.map(\.description)))
            case .bool(let goal) where content?.flag(attribute) == goal: return planned(.proven(.unchanged, route: nil))
            case .bool: item = nil
            case _ where attribute == .selected: throw .invalidValue(target)
            default: item = target.text
            }
            let settable =
                switch accessible && !(nonAtomicEditable && item != nil) {
                case true:
                    try await AutomationError.catching {
                        switch (attribute, read.metadata.settable) {
                        case (.value, .success(let writable)?): return writable
                        case (.value, .failure(let error)?) where error.unsupportedWrite: return false
                        case (.value, .failure(let error)?): throw error
                        default: return try await element.attribute(attribute).writable()
                        }
                    }
                case false: false
                }
            let stepping: Double? =
                switch accessible {
                case true where read.actions.contains(.increment) && read.actions.contains(.decrement): value.number
                default: nil
                }
            let menus: [Element] =
                switch (accessible, settable, content, item) {
                case (true, false, .some, .some): try await element.menus(maxDepth: policy.menuDepth, budget: session.policy.walkBudget)
                default: []
                }
            let opening: NSAccessibility.Action? =
                switch read.role {
                case _ where read.actions.contains(.showMenu): .showMenu
                case .some(.popUpButton), .some(.comboBox), .some(.menuButton): .press
                case .some, .none: nil
                }
            return switch (item, stepping) {
            case _ where settable: try await write(value, requested: target, stepping: stepping)
            case (let item?, _) where accessible && content != nil && (!menus.isEmpty || opening != nil): try await choose(item, listing: menus, opening: opening)
            case (_, let goal?): try await approach(goal)
            case (_, nil): try await entered(value, as: target, after: [])
            }
        }

        func expecting(_ value: AttributeScalar, before: AttributeScalar?) -> ReadBack {
            let previous: AttributeScalar? =
                switch value {
                case .bool: content?.flag(attribute).map(AttributeScalar.bool)
                default: before
                }
            return switch content {
            case nil: .posting
            case .some: .value(element: element, attribute: attribute, before: previous, after: value, increment: increment, emptyAllowsNewline: emptyAllowsNewline)
            }
        }

        func entered(_ value: AttributeScalar, as target: AttributeScalar, after tried: [StepOutcome.Attempt]) async throws(AutomationError) -> PlannedStep {
            switch (value, target.text) {
            case (.bool(let selected), _) where attribute == .selected: return try await selectRow(selected).with { $0.tried.insert(contentsOf: tried, at: 0) }
            case (.bool, _) where content?.flag(attribute) == nil: throw .readBack(shown)
            case (.bool, _):
                let pressed = try await press(.press)
                let expected = expecting(value, before: shown)
                let plan: ExecutionPlan =
                    switch pressed.plan {
                    case .posting(let window, let inputs, _): .posting(window: window, inputs: inputs, readBack: expected)
                    case .pressing(let target, let action, _, let expectation): .pressing(element: target, action: action, readBack: expected, expectation: expectation)
                    case .uncertain: .uncertain(expected)
                    case .proven(.unanswered, _): pressed.plan
                    case .proven, .answered: .answered(expected)
                    case .opening: throw .readBack(shown)
                    }
                return pressed.with { result in
                    result.tried = tried + result.tried
                    result.plan = plan
                }
            case (_, let text?):
                let current: AttributeScalar? =
                    switch (nonAtomicEditable, content, shown) {
                    case (true, .some, nil), (true, .some, .text("")):
                        try await AutomationError.catching { try await element.access { raw throws(AccessibilityError) in try raw.textViaMarkers() } }.map(AttributeScalar.text) ?? shown
                    default: shown
                    }
                let selectAll: Input<Sample>? =
                    switch current {
                    case let current? where current.states(.text(""), emptyAllowsNewline: emptyAllowsNewline): nil
                    default: Input(.key(.character("a")), modifiers: [.command])
                    }
                let commit: Input<Sample>? =
                    switch (read.role, read.values[.chromeAXNodeId], read.values[.domIdentifier]) {
                    case (.textArea, _, _), (_, .some, _), (_, _, .some): nil
                    default: Input(.key(.special(.return)))
                    }
                return try await aim([selectAll, Input<Sample>(entering: text), commit].compactMap(\.self), readBack: expecting(target, before: current), tried: tried)
            case (_, nil) where accessible: throw tried.last?.failure ?? .readBack(shown)
            case (_, nil): throw .undelivered(routes: [])
            }
        }

        // --- [MENUS]

        func choose(_ item: String, listing menus: [Element], opening action: NSAccessibility.Action?) async throws(AutomationError) -> PlannedStep {
            let listed = try await menus.items()
            let revealed: [Element]?
            switch (listed.isEmpty && !presented, action) {
            case (true, let opening?) where opening == .showMenu || read.opensPopup: return planned(.opening(action: opening))
            case (true, let opening?):
                try await session.press(element, action: opening)
                revealed = try await element.menus(maxDepth: policy.menuDepth, budget: session.policy.walkBudget)
            default: revealed = nil
            }
            let entries: [(element: Element, label: String?)] =
                switch revealed {
                case let revealed?: try await revealed.items()
                case nil: listed
                }
            let matches = entries.filter { entry in entry.label == item }.map(\.element)
            return switch (matches.count, matches.first, entries.isEmpty) {
            case (1, let match?, _): try await pressItem(match, selecting: item)
            case (_, _, false): throw await unlisted(item, cancelling: revealed ?? [], among: entries.compactMap(\.label))
            case (_, _, true): try await navigate(to: item, cancelling: revealed.map { _ in [element] } ?? [])
            }
        }

        private func pressItem(_ target: Element, selecting title: String) async throws(AutomationError) -> PlannedStep {
            let expected = ReadBack.value(element: element, attribute: .value, before: read.values[.value]?.scalar, after: .text(title))
            do throws(AutomationError) {
                try await session.press(target, action: .press)
                return switch read.role {
                case .menuButton?: planned(.proven(.accepted))
                default: planned(.answered(expected))
                }
            } catch where error == .unansweredMayHaveRun {
                let evidence: ReadBack =
                    switch read.role {
                    case .menuButton: .change
                    default: expected
                    }
                return planned(.uncertain(evidence))
            }
        }

        func navigate(to item: String, cancelling menus: [Element]) async throws(AutomationError) -> PlannedStep {
            let owned = try await [element].items().filter { entry in entry.label != nil }
            let state = try await AutomationError.catching { try await element.observations(\.selectedChildren, \.value) }
            let selected = try state.0.available(as: AutomationError.init) ?? []
            let value = try state.1.available(as: AutomationError.init)
            let current = owned.firstIndex(where: { entry in selected.contains(entry.element) }) ?? owned.firstIndex(where: { entry in entry.label == value?.text })
            let targets = owned.indices.filter { index in owned[index].label == item }
            switch (current, targets.count, targets.first) {
            case (let start?, 1, let goal?):
                let movement: Input<Sample> =
                    switch goal {
                    case ..<start: Input(.key(.special(.up)))
                    default: Input(.key(.special(.down)))
                    }
                return try await aim(
                    Array(repeating: movement, count: abs(goal - start)) + [Input<Sample>(.key(.special(.return)))],
                    readBack: .value(element: element, attribute: .value, before: value?.scalar, after: .text(item)))
            default: throw await unlisted(item, cancelling: menus, among: owned.compactMap(\.label))
            }
        }

        func unlisted(_ item: String, cancelling menus: [Element], among candidates: [String]) async -> AutomationError {
            await menus.async.reduce(nil as AutomationError?) { failure, menu in
                switch await Result(catching: { () async throws(AccessibilityError) in try await menu.cancel() }) {
                case .success: failure
                case .failure(let error): failure ?? AutomationError(error)
                }
            } ?? .unmatched(SearchError(subject: "item", query: item, candidates: candidates))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    private static let planRequest = ElementSnapshotRequest(
        attributes: InterfaceQuery.protectionAttributes + [
            .role, .position, .size, .activationPoint, .window, .enabled, .chromeAXNodeId, .domIdentifier, .editableAncestor, .hasPopup, .value, .selected, .valueIncrement, .allowedValues,
            .menuItemMarkChar, .children
        ], details: [.actions, .settableValue, .window], retryingOmissions: true)

    func plan(
        on element: Element, in session: ApplicationSession, among windowRecords: IdentifiedArrayOf<WindowRecord>, presented: Bool, policy: ActionPolicy
    ) async throws(AutomationError) -> PlannedStep {
        let read = try await AutomationError.catching { try await element.snapshot(Self.planRequest) }
        let restrictions = try read.restrictions
        let modal = await session.modalWindow(for: target)
        let named: CGWindowID? =
            switch (modal ?? read.window, read.values[.window]?.element) {
            case (let number?, _): number
            case (nil, let linked?): try await AutomationError.catching { try await linked.reportedWindow }
            case (nil, nil): nil
            }
        let sample = Sample.aimed(within: read.frame, at: read.activation)
        let process = element.applicationProcess?.pid
        let drawn: WindowLanding? =
            switch (named, process, sample) {
            case (nil, let process?, let sample?): try await Self.window(holding: sample, of: process, among: [], windowRecords: windowRecords, on: session, policy: policy)
            case (.some, _, _), (nil, nil, _), (nil, .some, nil): nil
            }
        let attribute: NSAccessibility.Attribute =
            switch read.role {
            case .row: .selected
            default: .value
            }
        let planner = Planner(
            step: self, read: read, content: read.disclosedContent, attribute: attribute, session: session, windowRecords: windowRecords, presented: presented, policy: policy, sample: sample,
            located: named ?? drawn?.number, foreignWindow: drawn.map { $0.owner != process } == true)
        return switch (action, restrictions.writing, restrictions.activation) {
        case (.set, let reason?, _), (.select, let reason?, _), (.replace, let reason?, _), (.input, let reason?, _), (.arrange, let reason?, _), (.press, _, let reason?), (.set, _, let reason?),
            (.select, _, let reason?), (.replace, _, let reason?), (.input, _, let reason?):
            throw reason
        case (.arrange, _, _), (.copy, _, _): throw .refused
        case (.press(let action), _, _): try await planner.press(action)
        case (.set(let value), _, _): try await planner.assign(value)
        case (.select(let range), _, _): try await planner.select(range, replacing: nil)
        case (.replace(let range, let text), _, _): try await planner.select(range, replacing: text)
        case (.input(let input, _), _, _): try await planner.aim([input.along([])], readBack: ReadBack(of: input))
        }
    }
}

extension ApplicationSession {
    func actionElement(_ target: ElementReference) async throws(AutomationError) -> Element { try await resolveTarget(target, opening: false).bound(to: accessibility) }

    func plan(
        _ step: ActionStep, on target: ElementReference, among windowRecords: IdentifiedArrayOf<WindowRecord>, presented: Bool, policy: ActionPolicy
    ) async throws(AutomationError) -> ActionStep.PlannedStep {
        let element = try await actionElement(target)
        switch step.action {
        case _ where closed: throw .system(.noSuchProcess)
        case .set(.rect) where Task.isCancelled: throw .cancelled
        case .set(.rect(let frame)):
            try step.requireAccessibility(through: policy)
            return try await place(element, at: frame, among: windowRecords, policy: policy)
        case .arrange, .press, .set, .copy, .select, .replace, .input: return try await step.plan(on: element, in: self, among: windowRecords, presented: presented, policy: policy)
        }
    }
}

extension Input<ActionStep.Sample> {
    init(entering text: String) {
        switch text {
        case "": self.init(.key(.special(.delete)))
        default: self.init(.text(text))
        }
    }
}

extension ElementSnapshot {
    var withholdsContent: Bool { !canDisclose }

    var readableContent: Self {
        get throws(AutomationError) {
            switch disclosedContent {
            case let content?: content
            case nil: throw .secureField
            }
        }
    }

    fileprivate var disclosedContent: Self? {
        switch withholdsContent {
        case true: nil
        case false: self
        }
    }
}

extension ElementSnapshot<Element> {
    var restrictions: (writing: AutomationError?, activation: AutomationError?) {
        get throws(AutomationError) {
            let enabled: Bool? = try AutomationError.catching {
                let field = try observations.first { $0.name == .enabled }.required(or: .missing)
                return try field.observation.value(process: id.process?.pid)?.flag.required()
            }
            return switch (subrole, enabled) {
            case (.secureTextField, false?) where settable != true: (.secureField, .disabled)
            case (.secureTextField, _) where settable != true: (.secureField, nil)
            case (_, false?): (nil, .disabled)
            default: (nil, nil)
            }
        }
    }
}

extension AccessibilityError {
    var unsupportedWrite: Bool {
        switch cause {
        case .unsupported: true
        case .accessibility(let status): status.code == .attributeUnsupported || status.code == .notImplemented || status.code == .parameterizedAttributeUnsupported
        default: false
        }
    }
}

extension Attribute.Binding {
    func writable() async throws(AccessibilityError) -> Bool { do throws(AccessibilityError) { return try await isSettable() } catch where error.unsupportedWrite { return false } }
}

extension Element {
    func supports(_ action: NSAccessibility.Action) async throws(AccessibilityError) -> Bool { try await capabilities([.actions]).actionNames.required(or: .missing).get().contains(action) }

    func nearest<Match: Sendable>(
        within budget: Int, includingRoot: Bool = false, _ select: @escaping @Sendable (Element) async throws(AccessibilityError) -> Match?
    ) async throws(AutomationError) -> Match? {
        do throws(AccessibilityError) {
            return try await traverse(through: .parent, includingRoot: includingRoot, budget: budget).firstReading { event async throws(AccessibilityError) -> Match? in
                switch event {
                case .element(let ancestor, _): try await select(ancestor)
                case .failure(_, let error): throw error
                case .limit(let limit): throw .incomplete(limit)
                }
            }
        } catch { throw AutomationError(error) }
    }

    fileprivate func menus(maxDepth depth: Int, budget: Int) async throws(AutomationError) -> [Element] {
        try await AutomationError.catching {
            let walk = Traversal<Element, Element>(from: [self], levels: depth, countingBelow: true, offset: 0, limit: .max, budget: budget)
            let read = try await walk.completed { wave async throws(AccessibilityError) in
                try await wave.concurrentMap { visit async throws(AccessibilityError) -> Traversal<Element, Element>.Reading in
                    let node = visit.node
                    let role = try await node.role()
                    switch (visit.depth, role, visit.childLimit) {
                    case (_, .menu, _) where visit.isCandidate, (_, .list, _) where visit.isCandidate: return .init(match: node)
                    case (0, _, let limit?), (_, .scrollArea, let limit?):
                        do throws(AccessibilityError) {
                            let children = try await node.children(range: 0..<(min(limit, Int.max - 1) + 1))
                            return .init(children: Array(children.prefix(limit)), isTruncated: children.count > limit)
                        } catch where error.unsupportedWrite { return .init() }
                    default: return .init()
                    }
                }
            }
            return switch read.limits.first {
            case let limit?: throw AccessibilityError.incomplete(limit)
            case nil: Array(read.matches)
            }
        }
    }
}

extension [Element] {
    fileprivate func items() async throws(AutomationError) -> [(element: Element, label: String?)] {
        let entries = try await self.concurrentMap { menu async throws(AutomationError) -> [Element] in try await AutomationError.catching { try await menu.children() } }.joined()
        return try await Array(entries).concurrentMap { entry async throws(AutomationError) in
            try await AutomationError.catching {
                let read = try await entry.snapshot(.init(attributes: InterfaceQuery.protectionAttributes + [.title, .description, .value, .titleUIElement], retryingOmissions: true)).readableContent
                let label = read.text(.title) ?? read.text(.description)
                switch (label, read.values[.titleUIElement]?.element) {
                case (nil, let title?):
                    let linked = try await title.snapshot(.init(attributes: InterfaceQuery.protectionAttributes + [.value], retryingOmissions: true)).readableContent
                    return (entry, linked.text(.value) ?? read.text(.value))
                default: return (entry, label ?? read.text(.value))
                }
            }
        }
    }
}
