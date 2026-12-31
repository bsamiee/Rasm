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
internal import Pointer
internal import Processes
internal import Search
internal import Synchronization
internal import WindowServer

// --- [VALUES] --------------------------------------------------------------------------

private let planRequest = ElementSnapshotRequest(
    attributes: contentProtectionAttributes.elements + [
        .role, .position, .size, .activationPoint, .window, .enabled, .chromeAXNodeId, .domIdentifier, .editableAncestor, .hasPopup, .value, .selected, .valueIncrement, .allowedValues,
        .menuItemMarkChar, .children
    ], details: [.actions, .settableValue, .window], retryingOmissions: true)
private let windowChromeSubroles: Set<NSAccessibility.Subrole> = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton]

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    enum ExecutionPlan: Sendable {
        case proven(StepOutcome.Proof, route: InputRoute? = .accessibility)
        case answered(ReadBack)
        case uncertain(ReadBack)
        case pressing(element: Element, action: NSAccessibility.Action, readBack: ReadBack?, expectation: PressExpectation)
        case posting(window: CGWindowID, inputs: [Input<Sample>], readBack: ReadBack)
        case opening(action: NSAccessibility.Action, remaining: Int)
    }

    struct PlannedStep: Editable, Sendable {
        var window: CGWindowID?
        var plan: ExecutionPlan
        var tried: [StepOutcome.Attempt] = []
        var observationFailure: AutomationError?
        var focus: (element: Element, selection: Selection?)?
        var needsPromotion = false
        var owned: [Element] = []
        var frame: CGRect?
        var restored: AutomationError?
    }
}

extension ActionStep {
    struct Planner<Timing: Clock<Duration>>: Sendable {
        let execution: Execution<Timing>
        let read: ElementSnapshot<Element>
        let content: ElementSnapshot<Element>?
        let attribute: NSAccessibility.Attribute
        let presented: Bool
        let sample: ActionStep.Sample?
        let located: CGWindowID?
        let foreignWindow: Bool
        let menuBudget: Int

        var element: Element { read.id }
        var step: ActionStep { execution.step }
        var session: ApplicationSession { execution.session }
        var policy: ActionPolicy { execution.policy }
        var accessible: Bool { execution.isAccessible }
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
                let windows = try await AutomationError.catching { try await element.inputWindows(using: execution.records) }
                return switch windows.receiver ?? located {
                case let drawing?: (windows.host ?? located ?? drawing, drawing)
                case nil: throw .absent
                }
            }
        }

        private func requireInput(after tried: [StepOutcome.Attempt]) throws(AutomationError) {
            try AutomationError.require(execution.routes.contains { route in route != .accessibility }, .undelivered(routes: tried))
        }

        private func clickInput() async throws(AutomationError) -> Input<Sample> {
            try AutomationError.require(sample != nil || accessible, .undelivered(routes: []))
            let shown = try await sample == nil ? revealedSample() : sample
            return Input(.button(.left), along: [try AutomationError.require(shown, or: .absent)])
        }

        private func revealedSample() async throws(AutomationError) -> Sample? {
            try await AutomationError.catching {
                try await element.access(priority: .high, call: .action) { target throws(AccessibilityError) -> Sample? in
                    let isOffered = try target.actions().contains(.scrollToVisibleAction)
                    let answer = try isOffered ? target.performAction(.scrollToVisibleAction) : .actionUnsupported
                    try (answer.isAbsent ? .success : answer).check(call: .action)
                    let values = try answer.isAbsent ? [:] : target.attributes([.activationPoint, .position, .size]).answered().values
                    return Sample.aimed(within: values.frame, at: values[.activationPoint]?.point)
                }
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
                let current = try await AutomationError.catching { try await session.applicationRoot.keyboardWindow(windows.host, among: execution.records, by: execution.process) }
                let input = ExecutionPlan.posting(window: current?.drawing ?? windows.drawing, inputs: typed, readBack: readBack)
                return PlannedStep(window: windows.host, plan: input, tried: tried, needsPromotion: current?.drawing == nil)
            default: break
            }
            let focused = try await element.acceptsKeyboardFocus(within: session.policy.limits.lineage)
            let inputs: [Input<Sample>] =
                switch (typed.first?.pacing.edge, focused, accessible) {
                case _ where selection != nil: typed
                case (.up, _, _), (_, true, _): typed
                case (_, false, true) where try await element.requestKeyboardFocus(within: session.policy.limits.lineage): typed
                default: [try await clickInput()] + typed
                }
            let plan = ExecutionPlan.posting(window: windows.drawing, inputs: inputs, readBack: readBack)
            return PlannedStep(window: windows.host, plan: plan, tried: tried, focus: (element, selection), needsPromotion: !focused)
        }

        // --- [PRESSES]

        func press(_ action: NSAccessibility.Action) async throws(AutomationError) -> PlannedStep {
            let isDelegating = action == .press && accessible && !presented && !read.actions.contains(.press)
            let pressable = try await isDelegating ? pressableChildren() : []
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
                throw .unmatched(SearchError(subject: "item", reason: .ambiguous, candidates: names))
            case (.press, _, _) where foreignWindow && read.role != .menuBarItem: return try await click()
            case (.showMenu, true, _): return planned(.opening(action: action, remaining: menuBudget))
            case (.press, true, _) where read.actions.contains(.press) && read.opensPopup: return planned(.opening(action: action, remaining: menuBudget))
            case (.press, true, _) where read.role == .row && !read.actions.contains(.press): return try await selectRow()
            case (.press, false, _): return try await click()
            case (_, true, _): return try await perform(action)
            case (_, false, _): throw .undelivered(routes: [])
            }
        }

        private func pressableChildren() async throws(AutomationError) -> [Element] {
            let children = try AutomationError.catching {
                _ = try read.metadata.actions.required(or: .missing).observedValue
                return try read.role == .row ? [] : Result { () throws(AccessibilityError) in try read.value(\.children) }.observedValue ?? []
            }
            let answers = await element.client.snapshots(children.map { ($0, ElementSnapshotRequest(attributes: [], details: .actions)) })
            return try AutomationError.catching {
                try zip(children, answers).filter { _, answer in try answer.get().metadata.actions.required(or: .missing).observedValue?.contains(.press) == true }.map(\.0)
            }
        }

        func delegated(to child: Element) async throws(AutomationError) -> PlannedStep {
            let inner = try await execution.pressing(step.target).plan(on: child, presented: presented, menuBudget: menuBudget)
            switch inner.plan {
            case .opening(let opening, _):
                do throws(AutomationError) {
                    try await session.press(child, action: opening)
                    return PlannedStep(window: inner.window ?? located, plan: .answered(.change))
                } catch where error == .unansweredMayHaveRun { return PlannedStep(window: inner.window ?? located, plan: .uncertain(.change)) }
            case .proven, .answered, .uncertain, .pressing, .posting: return inner
            }
        }

        private func selectRow(_ selected: Bool? = nil) async throws(AutomationError) -> PlannedStep {
            try execution.requireAccessibility()
            let owner: Attribute<[Element], ReadWrite<[Element]>>.Binding? = try await AutomationError.catching {
                try await element.firstAncestor(reading: .init(attributes: [], checkingSettable: [.selectedRows, .selectedChildren]), budget: session.policy.limits.lineage) {
                    ancestor async throws(AccessibilityError) in
                    let (metadata, target) = (ancestor.metadata, ancestor.id)
                    return try metadata.isWritable(.selectedRows) ? target.selectedRows : metadata.isWritable(.selectedChildren) ? target.selectedChildren : nil
                }
            }
            return switch (owner, selected) {
            case (let owner?, _): try await selectRow(using: owner, selected: selected)
            case (nil, nil): try await click()
            case (nil, .some): throw .undelivered(routes: [])
            }
        }

        private func selectRow(using owner: Attribute<[Element], ReadWrite<[Element]>>.Binding, selected: Bool?) async throws(AutomationError) -> PlannedStep {
            let (target, name) = (element, owner.attribute.name)
            let peer = { @Sendable (member: Element) throws(AccessibilityError) in try member.handle(in: owner.element.client, relativeTo: owner.element) }
            let expected = Mutex<Set<AXElementHandle>?>(nil)
            let attempts: [StepOutcome.Attempt]
            do throws(AccessibilityError) {
                let proof = try await owner.element.access(priority: .high, call: .action) { raw throws(AccessibilityError) -> StepOutcome.Proof in
                    let row = try peer(target)
                    let members: [AXElementHandle]
                    switch selected {
                    case nil: members = [row]
                    case let selected?:
                        let value = try raw.observation(of: name).requiredValue()
                        let held = try value.list.required().map { member throws(AccessibilityError) in try peer(owner.element.client.element(member.element.required().element)) }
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
                let held = Set(try await owner().map(peer))
                let row = try peer(target)
                let isSettled = expected.withLock(\.self).map { $0 == held } ?? (selected == nil && held.contains(row))
                return isSettled ? planned(.proven(.value), attempts) : planned(.proven(.unanswered), attempts, observationFailure: .readBack(nil))
            } catch { return planned(.proven(.unanswered), attempts, observationFailure: AutomationError(error)) }
        }

        func perform(_ action: NSAccessibility.Action) async throws(AutomationError) -> PlannedStep {
            let expectation = PressExpectation(
                beforeMark: content?.observations.first { $0.name == .menuItemMarkChar && read.role == .menuItem }?.observation, beforeValue: content?.values[.value]?.scalar)
            switch action {
            case .press where read.actions.contains(.press) && (read.role == .menuItem || read.subrole.map(windowChromeSubroles.contains) == true):
                return planned(.pressing(element: element, action: action, readBack: nil, expectation: expectation))
            default:
                do throws(AutomationError) { try await session.press(element, action: action) } catch where error[case: \.accessibility]?.code == .actionUnsupported && action == .press {
                    return try await pressAncestor(after: error)
                } catch where error[case: \.accessibility]?.code == .actionUnsupported { return try await namedAction(action, after: error) } catch where error == .unansweredMayHaveRun {
                    return planned(.uncertain(.change))
                }
                do throws(AccessibilityError) {
                    return planned(.proven(try await expectation.changed(by: action, on: element) ? .value : .accepted))
                } catch { return planned(.proven(.accepted), observationFailure: AutomationError(error)) }
            }
        }

        private func pressAncestor(after refusal: AutomationError) async throws(AutomationError) -> PlannedStep {
            let ancestor = try await AutomationError.catching {
                try await element.firstAncestor(reading: .init(attributes: [.role]), budget: session.policy.limits.lineage) { parent async throws(AccessibilityError) -> Element?? in
                    switch try parent.value(\.role) {
                    case .window, .application, .webAreaRole: .some(nil)
                    case _ where try await parent.id.supports(.press): .some(parent.id)
                    default: nil
                    }
                }.flatMap(\.self)
            }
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
            return switch SearchError.single(matching, subject: "action", query: requested.rawValue, candidates: actions.map(\.rawValue), named: \.rawValue) {
            case .failure(let error): throw .unmatched(error)
            case .success(.raise): throw .invalidStep(field: .action, rules: [.disallowedAction(.raise)])
            case .success(let action): try await acknowledged(action, on: element, after: [.accessibility(refusal)])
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
            let isTyped = nonAtomicEditable && item != nil
            let settable = try await accessible && !isTyped ? isWritable() : false
            let stepping = accessible && read.actions.contains(.increment) && read.actions.contains(.decrement) ? value.number : nil
            let isListing = accessible && !settable && content != nil && item != nil
            let listing = try await isListing ? element.menus(maxDepth: policy.menuDepth, budget: menuBudget) : (menus: [], remaining: menuBudget)
            let opening: NSAccessibility.Action? =
                switch read.role {
                case _ where read.actions.contains(.showMenu): .showMenu
                case .some(.popUpButton), .some(.comboBox), .some(.menuButton): .press
                case .some, .none: nil
                }
            return switch (item, stepping) {
            case _ where settable: try await write(value, requested: target, stepping: stepping)
            case (let item?, _) where accessible && content != nil && (!listing.menus.isEmpty || opening != nil): try await choose(item, listing: listing, opening: opening)
            case (_, let goal?): try await approach(goal)
            case (_, nil): try await entered(value, as: target, after: [])
            }
        }

        private func isWritable() async throws(AutomationError) -> Bool {
            try await AutomationError.catching {
                try await attribute == .value && read.metadata.settable != nil ? read.metadata.isWritable(.value) : element.attribute(attribute).writable()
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
                        try await AutomationError.catching { try await element.access { raw throws(AccessibilityError) in try raw.markerText() } }.map(AttributeScalar.text) ?? shown
                    default: shown
                    }
                let isBlank = current.states(.text(""), emptyAllowsNewline: emptyAllowsNewline)
                let selectAll: Input<Sample>? = isBlank ? nil : Input(.key(.character("a")), modifiers: [.command])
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

        private func choose(
            _ item: String, listing listed: (menus: [Element], remaining: Int), opening action: NSAccessibility.Action?
        ) async throws(AutomationError) -> PlannedStep {
            let visible = try await listed.menus.items(remaining: listed.remaining)
            let opener = visible.entries.isEmpty && !presented ? action : nil
            try AutomationError.require(opener == nil || visible.remaining > 0, AutomationError(AccessibilityError.incomplete(.nodes)))
            switch opener {
            case let opening? where opening == .showMenu || read.opensPopup: return planned(.opening(action: opening, remaining: visible.remaining))
            case let opening?:
                try await session.press(element, action: opening)
                var owned = [element]
                do throws(AutomationError) {
                    let revealed = try await element.menus(maxDepth: policy.menuDepth, budget: visible.remaining)
                    owned = revealed.menus.isEmpty ? owned : revealed.menus
                    return try await select(item, among: revealed.menus.items(remaining: revealed.remaining)).with { planned in
                        switch planned.plan {
                        case .posting: planned.owned = owned
                        case .proven, .answered, .uncertain, .pressing, .opening: planned.owned = []
                        }
                    }
                } catch { throw await owned.cancelled(after: error) }
            case nil: return try await select(item, among: visible)
            }
        }

        private func select(_ item: String, among listed: (entries: [(element: Element, label: String?)], remaining: Int)) async throws(AutomationError) -> PlannedStep {
            let entries = listed.entries
            return switch SearchError.single(entries.filter { $0.label == item }, subject: "item", query: item, candidates: entries.compactMap(\.label), named: { _ in item }) {
            case .success(let match): try await pressItem(match.element, selecting: item)
            case .failure(let error) where !entries.isEmpty: throw .unmatched(error)
            case .failure: try await navigate(to: item, remaining: listed.remaining)
            }
        }

        private func pressItem(_ target: Element, selecting title: String) async throws(AutomationError) -> PlannedStep {
            let expected = ReadBack.value(element: element, attribute: .value, before: read.values[.value]?.scalar, after: .text(title))
            let isCommand = read.role == .menuButton
            do throws(AutomationError) {
                try await session.press(target, action: .press)
                return planned(isCommand ? .proven(.accepted) : .answered(expected))
            } catch where error == .unansweredMayHaveRun { return planned(.uncertain(isCommand ? .change : expected)) }
        }

        private func navigate(to item: String, remaining: Int) async throws(AutomationError) -> PlannedStep {
            let entries = try await [element].items(remaining: remaining).entries
            let request = ElementSnapshotRequest(attributes: [.selectedChildren, .value], retryingOmissions: true, excludingProtectedContent: true)
            let state = try await AutomationError.catching { try await element.snapshot(request) }.readableContent
            let (selected, value) = try AutomationError.catching {
                (
                    try Result { () throws(AccessibilityError) in try state.value(\.selectedChildren) }.observedValue ?? [],
                    try Result { () throws(AccessibilityError) in try state.value(\.value) }.observedValue
                )
            }
            func position(where matches: ((element: Element, label: String?)) -> Bool) -> Int? {
                let found = entries.indices.filter { matches(entries[$0]) }
                return found.count == 1 ? found[0] : nil
            }
            let current =
                switch (selected.count, selected.first) {
                case (0, _): value?.text.flatMap { text in position { $0.label == text } }
                case (1, let child?): position { $0.element == child }
                default: Int?.none
                }
            let goal = try SearchError.single(entries.indices.filter { entries[$0].label == item }, subject: "item", query: item, candidates: entries.compactMap(\.label), named: { _ in item })
                .mapError(AutomationError.unmatched).get()
            let start = try AutomationError.require(current, or: .refused)
            try AutomationError.require(entries[min(start, goal)...max(start, goal)].allSatisfy { $0.label != nil }, .refused)
            let movement = Input<Sample>(.key(.special(goal < start ? .up : .down)))
            return try await aim(
                Array(repeating: movement, count: abs(goal - start)) + [Input<Sample>(.key(.special(.return)))],
                readBack: .value(element: element, attribute: .value, before: value?.scalar, after: .text(item)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Execution {
    func plan(on target: ElementReference, presented: Bool = false, menuBudget: Int) async throws(AutomationError) -> ActionStep.PlannedStep {
        let element = try await session.actionElement(target)
        try await session.requireOpen()
        switch step.action {
        case .set(.rect(let frame)):
            try requireAccessibility()
            return try await session.place(element, for: target, at: frame, among: records, policy: policy)
        case .arrange, .press, .set, .copy, .select, .replace, .input: return try await plan(on: element, presented: presented, menuBudget: menuBudget)
        }
    }

    func plan(on element: Element, presented: Bool = false, menuBudget: Int) async throws(AutomationError) -> ActionStep.PlannedStep {
        let read = try await AutomationError.catching { try await element.snapshot(planRequest) }
        let restrictions = try read.restrictions
        let modal = await session.modalWindow(for: step.target)
        let named: CGWindowID? =
            switch (modal ?? read.window, read.values[.window]?.element) {
            case (let number?, _): number
            case (nil, let linked?): try await AutomationError.catching { try await linked.reportedWindow }
            case (nil, nil): nil
            }
        let sample = ActionStep.Sample.aimed(within: read.frame, at: read.activation)
        let owner = element.applicationProcess?.pid
        let drawn: ActionStep.WindowLanding? =
            switch (named, owner, sample) {
            case (nil, let owner?, let sample?): try await landing(holding: sample, of: owner)
            case (.some, _, _), (nil, nil, _), (nil, .some, nil): nil
            }
        let planner = ActionStep.Planner(
            execution: self, read: read, content: read.disclosedContent, attribute: read.role == .row ? .selected : .value, presented: presented, sample: sample,
            located: named ?? drawn?.number, foreignWindow: drawn.map { $0.owner != owner } == true, menuBudget: menuBudget)
        return switch (step.action, restrictions.writing, restrictions.activation) {
        case (.set, let reason?, _), (.select, let reason?, _), (.replace, let reason?, _), (.input, let reason?, _), (.arrange, let reason?, _), (.press, _, let reason?), (.set, _, let reason?),
            (.select, _, let reason?), (.replace, _, let reason?), (.input, _, let reason?):
            throw reason
        case (.arrange, _, _), (.copy, _, _): throw .refused
        case (.press(let action), _, _): try await planner.press(action)
        case (.set(let value), _, _): try await planner.assign(value)
        case (.select(let range), _, _): try await planner.select(range, replacing: nil)
        case (.replace(let range, let text), _, _): try await planner.select(range, replacing: text)
        case (.input(let input, _), _, _): try await planner.aim([input.along([])], readBack: ActionStep.ReadBack(of: input))
        }
    }
}

extension ApplicationSession {
    func actionElement(_ target: ElementReference) async throws(AutomationError) -> Element { try await resolveTarget(target, opening: false).bound(to: accessibility) }
}

extension Input<ActionStep.Sample> { init(entering text: String) { self.init(text.isEmpty ? .key(.special(.delete)) : .text(text)) } }

extension ElementSnapshot {
    var readableContent: Self {
        get throws(AutomationError) {
            switch isProtected {
            case .success(let isWithheld): try AutomationError.require(isWithheld ? nil : self, or: .secureField)
            case .failure(let error): throw AutomationError(error)
            }
        }
    }

    fileprivate var disclosedContent: Self? { canDisclose ? self : nil }
}

extension ElementMetadata {
    func isWritable(_ name: NSAccessibility.Attribute) throws(AccessibilityError) -> Bool {
        do throws(AccessibilityError) { return try writability[name].required(or: .missing).get() } catch where error.unsupportedWrite { return false }
    }
}

extension AXUIElement {
    func markerText() throws(AccessibilityError) -> String? {
        let runs = try textRuns(includesBounds: false)
        return runs.isEmpty ? nil : runs.map(\.text).joined()
    }
}

extension ElementSnapshot<Element> {
    var restrictions: (writing: AutomationError?, activation: AutomationError?) {
        get throws(AutomationError) {
            let enabled: Bool? = try AutomationError.catching {
                let field = try observations.first { $0.name == .enabled }.required(or: .missing)
                return try field.observation.value()?.flag.required()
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
    func supports(_ action: NSAccessibility.Action) async throws(AccessibilityError) -> Bool {
        try await snapshot(.init(attributes: [], details: .actions)).metadata.actions.required(or: .missing).get().contains(action)
    }

    fileprivate func childPage(limit: Int) async throws(AccessibilityError) -> (children: [Element], truncated: Bool) {
        let page = try await access { raw throws(AccessibilityError) -> (children: [AXElementHandle], truncated: Bool) in
            let read = try raw.elements(.children, limit: limit)
            return (children: read.elements.map(AXElementHandle.init), truncated: read.truncated)
        }
        return (try page.children.map { handle throws(AccessibilityError) in try client.element(handle.element) }, page.truncated)
    }

    fileprivate func menus(maxDepth depth: Int, budget: Int) async throws(AutomationError) -> (menus: [Element], remaining: Int) {
        try await AutomationError.catching {
            let walk = Traversal<Element, Element>(from: [self], levels: depth, countingBelow: true, offset: 0, limit: .max, budget: budget)
            let read = try await walk.completed { wave async throws(AccessibilityError) in
                try await wave.concurrentMap { visit async throws(AccessibilityError) -> Traversal<Element, Element>.Reading in
                    switch (visit.depth, try await visit.node.role(), visit.childLimit) {
                    case (_, .menu, _) where visit.isCandidate, (_, .list, _) where visit.isCandidate: return .init(match: visit.node)
                    case (0, _, let limit?), (_, .scrollArea, let limit?):
                        let page = try await visit.node.childPage(limit: limit)
                        return .init(children: page.children, isTruncated: page.truncated)
                    default: return .init()
                    }
                }
            }
            try AccessibilityError.checkCancellation()
            try read.limits.first.map { limit in AccessibilityError.incomplete(limit) }?.raise()
            return (Array(read.matches), budget - read.visited)
        }
    }
}

extension [Element] {
    fileprivate func items(remaining: Int) async throws(AutomationError) -> (entries: [(element: Element, label: String?)], remaining: Int) {
        let request = ElementSnapshotRequest(attributes: [.title, .description, .value, .titleUIElement], retryingOmissions: true, excludingProtectedContent: true)
        let listed = try await AutomationError.catching {
            try await self.async.reduce(into: (elements: [Element](), room: remaining)) { state, menu in
                let page = try await menu.childPage(limit: state.room)
                try AccessibilityError.require(!page.truncated, .incomplete(.nodes))
                state.elements += page.children
                state.room -= page.children.count
            }
        }
        try AutomationError.checkCancellation()
        let entries = try await listed.elements.concurrentMap { entry async throws(AutomationError) -> (element: Element, label: String?) in
            try await AutomationError.catching {
                let read = try await entry.snapshot(request).readableContent
                let label = read.text(.title) ?? read.text(.description)
                let title: Element? = label == nil ? read.values[.titleUIElement]?.element : nil
                let linked: String? = try await title?.snapshot(.init(attributes: [.value], retryingOmissions: true, excludingProtectedContent: true)).readableContent.text(.value)
                return (entry, label ?? linked ?? read.text(.value))
            }
        }
        return (entries, listed.room)
    }

    func cancelled(after error: AutomationError) async -> AutomationError {
        await withTaskCancellationShield {
            let failures: [AutomationError?] = await Array<AutomationError?>(
                self.async.map { menu async -> AutomationError? in
                    do throws(AccessibilityError) { try await menu.cancel() } catch { return AutomationError(error) }
                    return nil
                })
            let refused: AutomationError? = failures.compactMap(\.self).first
            return AutomationError([refused, error]) ?? error
        }
    }
}
