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
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import Search
internal import Synchronization
internal import WindowServer

// --- [VALUES] --------------------------------------------------------------------------

private let planAttributes: [NSAccessibility.Attribute] = [
    .role, .position, .size, .frame, .activationPoint, .window, .enabled, .chromeAXNodeId, .domIdentifier, .editableAncestor, .hasPopup, .value, .selected, .valueIncrement, .allowedValues,
    .menuItemMarkChar, .children
]
private let planRequest = ElementSnapshotRequest(attributes: contentProtectionAttributes.union(planAttributes).elements, details: [.actions, .settableValue, .window], retryingOmissions: true)

private let windowChromeSubroles: Set<NSAccessibility.Subrole> = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton]

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    enum ExecutionPlan: Sendable {
        case proven(StepOutcome.Proof, route: InputRoute? = .accessibility)
        case answered(ReadBack)
        case uncertain(ReadBack)
        case pressing(ElementSnapshot<Element>, readBack: ReadBack? = nil)
        case posting(window: CGWindowID, inputs: [Input<Sample>], readBack: ReadBack)
        case opening(action: NSAccessibility.Action, remaining: Int)

        var isPosting: Bool {
            switch self {
            case .posting: true
            case .proven, .answered, .uncertain, .pressing, .opening: false
            }
        }

        func sampling(_ isSampled: Bool) async throws(AutomationError) -> Self {
            switch self {
            case .posting(let window, let inputs, .position(let area)) where isSampled: .posting(window: window, inputs: inputs, readBack: .position(try await area.sampled()))
            case .posting, .proven, .answered, .uncertain, .pressing, .opening: self
            }
        }
    }

    struct PlannedStep: Editable, Sendable {
        var window: CGWindowID?
        var plan: ExecutionPlan
        var tried: [StepOutcome.Attempt] = []
        var observationFailure: AutomationError?
        var focus: FocusTarget?
        var needsPromotion = false
        var owned: [Element] = []
        var frame: CGRect?
        var restored: AutomationError?
        var target: ElementReference?
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var windowHit: WindowHit?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var held: HeldContact?
    }
}

extension ActionStep {
    struct Planner<Timing: Clock<Duration>>: Sendable {
        let execution: Execution<Timing>
        let read: ElementSnapshot<Element>
        let presented: Bool
        let located: CGWindowID?
        let foreignWindow: Bool
        let menuBudget: Int

        var element: Element { read.id }
        var content: ElementSnapshot<Element>? { read.canDisclose ? read : nil }
        var attribute: NSAccessibility.Attribute { read.role == .row ? .selected : .value }
        var session: ApplicationSession { execution.session }
        var policy: ActionPolicy { execution.policy }
        var accessible: Bool { execution.isAccessible }
        var emptyAllowsNewline: Bool { read.role == .textArea || asyncValueWrite }
        var browserField: Bool { read.values[.chromeAXNodeId] != nil || read.values[.domIdentifier] != nil }
        var asyncValueWrite: Bool { browserField || element.owner != nil }
        var nonAtomicEditable: Bool { read.values[.chromeAXNodeId] != nil && read.values[.editableAncestor] != nil && (!read.children.isEmpty || (read.role != .textField && read.role != .textArea)) }
        var shown: AttributeScalar? { content?.values[attribute]?.scalar }
        var increment: Double? { content?.values[.valueIncrement]?.number }

        func planned(_ plan: ExecutionPlan, _ tried: [StepOutcome.Attempt] = [], observationFailure: AutomationError? = nil) -> PlannedStep {
            PlannedStep(window: located, plan: plan, tried: tried, observationFailure: observationFailure)
        }

        // --- [INPUT]

        func aim(_ typed: [Input<Sample>], readBack: ReadBack, tried: [StepOutcome.Attempt] = [], selection: Selection? = nil) async throws(AutomationError) -> PlannedStep {
            try requireInput(after: tried)
            let windows = try await receiving
            switch (read.role, selection) {
            case (.window?, nil):
                let current = try await AutomationError.catching { try await session.applicationRoot.keyboardWindow(windows.host, among: execution.records, by: execution.process) }
                let input = ExecutionPlan.posting(window: current?.drawing ?? windows.drawing, inputs: typed, readBack: readBack)
                return PlannedStep(window: windows.host, plan: input, tried: tried, needsPromotion: current?.drawing == nil)
            case (_, _):
                let focused = try await element.acceptsKeyboardFocus(within: session.policy.limits.ancestors)
                let plan = ExecutionPlan.posting(window: windows.drawing, inputs: typed, readBack: readBack)
                let ready = PlannedStep(window: windows.host, plan: plan, tried: tried, focus: FocusTarget(element: element, selection: selection), needsPromotion: !focused)
                let needsFocus = selection == nil && !focused && typed.first?.timing.edge != .up
                let acquired = try await element.requestKeyboardFocus(needsFocus && accessible, within: session.policy.limits.ancestors)
                return try await needsFocus && !acquired
                    ? clicking(after: tried) { input in ready.with { $0.plan = .posting(window: windows.drawing, inputs: [input] + typed, readBack: readBack) } } : ready
            }
        }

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

        private func click(after tried: [StepOutcome.Attempt] = []) async throws(AutomationError) -> PlannedStep {
            try requireInput(after: tried)
            return try await clicking(after: tried) { input async throws(AutomationError) in planned(.posting(window: try await receiving.drawing, inputs: [input], readBack: .change)) }
        }

        private func clicking(after tried: [StepOutcome.Attempt], preparing prepare: (Input<Sample>) async throws(AutomationError) -> PlannedStep) async throws(AutomationError) -> PlannedStep {
            var progress = StepOutcome(proof: .unanswered, route: .accessibility, tried: tried)
            do throws(AutomationError) {
                let (point, _) = try await execution.placement(of: read, recording: &progress)
                return try await prepare(Input(.button(.left), along: [point])).with { result in
                    result.tried = progress.tried
                    result.revealed = progress.scrolled
                }
            } catch where progress.scrolled != nil || error == .unansweredMayHaveRun {
                progress.interrupted(by: error)
                return planned(.proven(.unanswered), progress.tried, observationFailure: progress.observationFailure).with { $0.revealed = progress.scrolled }
            }
        }

        // --- [PRESSES]

        func press(_ action: NSAccessibility.Action) async throws(AutomationError) -> PlannedStep {
            try execution.requirePermitted(action)
            return try await presented ? planned(.proven(.change)) : press(action, through: pressTarget(for: action))
        }

        private func pressTarget(for action: NSAccessibility.Action) async throws(AutomationError) -> Self {
            let isDelegating = action == .press && accessible && !read.actions.contains(.press)
            let pressable = try await isDelegating ? pressableChildren() : []
            switch pressable.count {
            case 0: return self
            case 1:
                let target = try await execution.pressing(execution.step.target).planner(on: pressable[0], menuBudget: menuBudget)
                try AutomationError.require(target.read.actions.contains(.press), .refused)
                return target
            default:
                let request = ElementSnapshotRequest(attributes: [.roleDescription, .role, .title, .description, .attributedDescription], retryingOmissions: true, excludingProtectedContent: true)
                throw ActionStep.ambiguousPress(await element.client.snapshots(pressable.map { ($0, request) }))
            }
        }

        private func press(_ action: NSAccessibility.Action, through target: Self) async throws(AutomationError) -> PlannedStep {
            switch action {
            case .press where !accessible || target.foreignWindow && target.read.role != .menuBarItem: return try await target.click()
            case _ where !accessible: throw .undelivered(routes: [])
            case .showMenu: return planned(.opening(action: action, remaining: menuBudget))
            case .press where target.read.actions.contains(.press) && target.read.opensPopup:
                return try await target.element == element
                    ? planned(.opening(action: action, remaining: menuBudget)) : acknowledged(action, on: target.element, expecting: .change).with { $0.window = target.located ?? located }
            case .press where target.read.role == .row && !target.read.actions.contains(.press): return try await target.selectRow()
            default: return try await target.perform(action)
            }
        }

        private func pressableChildren() async throws(AutomationError) -> [Element] {
            let children = try AutomationError.catching {
                _ = try read.metadata.actions.required(or: .missing).observedValue
                return try read.role == .row ? [] : Result { () throws(AccessibilityError) in try read.value(\.children) }.observedValue ?? []
            }
            let answers = await element.client.snapshots(children.map { ($0, ElementSnapshotRequest(attributes: [], details: [.actions])) })
            return try AutomationError.catching {
                try answers.compactMap { answer in
                    let child = try answer.get()
                    return try child.metadata.actions.required(or: .missing).observedValue?.contains(.press) == true ? child.id : nil
                }
            }
        }

        private func selectRow(_ selected: Bool? = nil) async throws(AutomationError) -> PlannedStep {
            try execution.requireAccessibility()
            let owner: Attribute<[Element]>.Accessor? = try await AutomationError.catching {
                try await element.firstAncestor(reading: .init(attributes: [], checkingSettable: [.selectedRows, .selectedChildren]), budget: session.policy.limits.ancestors) {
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

        private func selectRow(using owner: Attribute<[Element]>.Accessor, selected: Bool?) async throws(AutomationError) -> PlannedStep {
            let (target, name) = (element, owner.attribute.name)
            let peer = { @Sendable (member: Element) throws(AccessibilityError) in try member.handle(in: owner.element.client, relativeTo: owner.element) }
            let expected = Mutex<Set<AXElementHandle>?>(nil)
            func confirmed(after attempts: [StepOutcome.Attempt]) async -> PlannedStep {
                do throws(AccessibilityError) {
                    let held = Set(try await owner().map(peer))
                    let row = try peer(target)
                    let isSettled = expected.withLock(\.self).map { $0 == held } ?? (selected == nil && held.contains(row))
                    return isSettled ? planned(.proven(.value), attempts) : planned(.proven(.unanswered), attempts, observationFailure: .readBack(nil))
                } catch { return planned(.proven(.unanswered), attempts, observationFailure: AutomationError(error)) }
            }
            do throws(AccessibilityError) {
                let isWritten = try await owner.element.access(priority: .high, call: .action) { raw throws(AccessibilityError) -> Bool in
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
                        case (true, true), (false, false): return false
                        }
                        expected.withLock { $0 = Set(members) }
                    }
                    try raw.set(name, to: .list(values: members.map(AttributeValue<AXElementHandle>.element(id:))))
                    return true
                }
                return await isWritten ? confirmed(after: []) : planned(.proven(.unchanged, route: nil))
            } catch .unansweredMayHaveRun { return await confirmed(after: [.accessibility(.unansweredMayHaveRun)]) } catch where error.isUnsupportedWrite && selected == nil {
                return try await click(after: [.accessibility(AutomationError(error))])
            } catch { throw AutomationError(error) }
        }

        private func perform(_ action: NSAccessibility.Action) async throws(AutomationError) -> PlannedStep {
            switch action {
            case .press where read.actions.contains(.press) && (read.role == .menuItem || read.subrole.map(windowChromeSubroles.contains) == true): return planned(.pressing(read))
            default:
                do throws(AutomationError) { try await session.press(element, action: action) } catch .unansweredMayHaveRun { return planned(.uncertain(.change)) } catch
                    where error == .accessibility(AccessibilityStatus(.actionUnsupported))
                { return try await action == .press ? pressAncestor(after: error) : namedAction(action, after: error) }
                do throws(AccessibilityError) {
                    let changed = try await action == .press ? read.changedAfterPress() : false
                    return planned(.proven(changed ? .value : .accepted))
                } catch { return planned(.proven(.accepted), observationFailure: AutomationError(error)) }
            }
        }

        private func pressAncestor(after refusal: AutomationError) async throws(AutomationError) -> PlannedStep {
            let ancestor = try await element.pressTarget(includingRoot: false, stoppingAt: [.window, .application, .webAreaRole], selectingRows: false, budget: session.policy.limits.ancestors)
            let tried: [StepOutcome.Attempt] = [.accessibility(refusal)]
            switch ancestor?.element {
            case let target?: return try await acknowledged(.press, on: target, after: tried)
            case nil: return try await click(after: tried)
            }
        }

        private func acknowledged(
            _ action: NSAccessibility.Action, on target: Element, after tried: [StepOutcome.Attempt] = [], expecting readBack: ReadBack? = nil
        ) async throws(AutomationError) -> PlannedStep {
            do throws(AutomationError) {
                try await session.press(target, action: action)
                return planned(readBack.map(ExecutionPlan.answered) ?? .proven(.accepted), tried)
            } catch .unansweredMayHaveRun { return planned(.uncertain(readBack ?? .change), tried) }
        }

        private func namedAction(_ requested: NSAccessibility.Action, after refusal: AutomationError) async throws(AutomationError) -> PlannedStep {
            var request = ElementSnapshotRequest(attributes: [], details: [.actionDescriptions])
            request.excludingActionDescriptions = [requested]
            let metadata = try await AutomationError.catching { try await element.snapshot(request).metadata }
            let action = try ActionStep.action(named: requested, in: metadata)
            try execution.requirePermitted(action)
            return try await acknowledged(action, on: element, after: [.accessibility(refusal)])
        }

        // --- [ASSIGNMENT]

        func assign(_ target: AttributeScalar) async throws(AutomationError) -> PlannedStep {
            let value: AttributeScalar =
                switch (attribute, shown, target) {
                case (.selected, _, .number(0)): .bool(false)
                case (.selected, _, .number(1)): .bool(true)
                case (.selected, _, _), (_, .bool?, _): target.text.flatMap(Bool.init).map(AttributeScalar.bool) ?? target
                case (_, .number?, _): target.number.map(AttributeScalar.number) ?? target
                case (_, .date?, _): try target.text.map { text throws(AutomationError) -> AttributeScalar in .date(try AutomationError.catching { try Date(text, strategy: .iso8601) }) } ?? target
                case (_, .text?, _), (_, .rect?, _), (_, nil, _): target
                }
            let allowed = content?.values[.allowedValues]?.list?.compactMap(\.scalar) ?? []
            try AutomationError.require(
                allowed.isEmpty || allowed.contains { option in option.states(value) }, .unmatched(SearchError(subject: "value", query: value.description, candidates: allowed.map(\.description))))
            switch value {
            case .bool(let goal) where content?.values[attribute]?.flag == goal: return planned(.proven(.unchanged, route: nil))
            case .bool: return try await assign(value, requested: target, item: nil)
            case .number, .text, .date, .rect:
                try AutomationError.require(attribute != .selected, .invalidValue(target))
                return try await assign(value, requested: target, item: target.text)
            }
        }

        private func assign(_ value: AttributeScalar, requested target: AttributeScalar, item: String?) async throws(AutomationError) -> PlannedStep {
            let goal = accessible ? value.number : nil
            let offered = Set(read.actions).intersection([.increment, .decrement])
            let stepping: Double? = goal.flatMap { goal in
                switch shown?.number {
                case let current? where current != goal: adjustment(from: current, toward: goal).map { _ in goal }
                case .some: offered.isEmpty ? nil : goal
                case nil: offered.count == 2 ? goal : nil
                }
            }
            let isSettable = try await accessible && !(nonAtomicEditable && item != nil) ? isWritable() : false
            let listed = accessible && content != nil && !isSettable ? item : nil
            let listing = try await listed == nil ? (menus: [], remaining: menuBudget) : element.menus(maxDepth: policy.menuDepth, budget: menuBudget)
            let opening: NSAccessibility.Action? = read.actions.contains(.showMenu) ? .showMenu : [.popUpButton, .comboBox, .menuButton].contains(read.role) ? .press : nil
            return switch (listed, stepping) {
            case _ where isSettable: try await write(value, requested: target, stepping: stepping)
            case (let item?, _) where !listing.menus.isEmpty || opening != nil: try await choose(item, listing: listing, opening: opening)
            case (_, let goal?): try await approach(goal)
            case (_, nil): try await entered(value, as: target, after: [])
            }
        }

        private func isWritable() async throws(AutomationError) -> Bool {
            try await AutomationError.catching { try await attribute == .value && read.metadata.settable != nil ? read.metadata.isWritable(.value) : element.attribute(attribute).isWritable() }
        }

        func expecting(_ value: AttributeScalar, before: AttributeScalar?) -> ReadBack {
            let previous = value.is(\.bool) ? content?.values[attribute]?.flag.map(AttributeScalar.bool) : before
            return switch content {
            case nil: .posting
            case .some: .value(element: element, attribute: attribute, before: previous, after: value, increment: increment, emptyAllowsNewline: emptyAllowsNewline)
            }
        }

        func entered(_ value: AttributeScalar, as target: AttributeScalar, after tried: [StepOutcome.Attempt]) async throws(AutomationError) -> PlannedStep {
            switch (value, target.text) {
            case (.bool(let selected), _) where attribute == .selected: return try await selectRow(selected).with { $0.tried.insert(contentsOf: tried, at: 0) }
            case (.bool, _) where content?.values[attribute]?.flag == nil: throw .readBack(shown)
            case (.bool, _):
                let pressed = try await press(.press)
                let expected = expecting(value, before: shown)
                let plan: ExecutionPlan =
                    switch pressed.plan {
                    case .posting(let window, let inputs, _): .posting(window: window, inputs: inputs, readBack: expected)
                    case .pressing(let read, _): .pressing(read, readBack: expected)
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
                let isUnread = nonAtomicEditable && content != nil && (shown == nil || shown == .text(""))
                let current = try await isUnread ? AutomationError.catching { try await element.fullText() }.map(AttributeScalar.text) ?? shown : shown
                let isBlank = current.states(.text(""), emptyAllowsNewline: emptyAllowsNewline)
                let commits = read.role != .textArea && !browserField
                let strokes = [isBlank ? nil : policy.selectAllShortcut, commits ? policy.confirmShortcut : nil].map { chord in chord.map { Input<Sample>(.key($0.key), modifiers: $0.modifiers) } }
                return try await aim([strokes[0], Input(entering: text), strokes[1]].compactMap(\.self), readBack: expecting(target, before: current), tried: tried)
            case (_, nil) where accessible: throw tried.last?.failure ?? .readBack(shown)
            case (_, nil): throw .undelivered(routes: [])
            }
        }

        // --- [MENUS]

        private func choose(_ item: String, listing listed: (menus: [Element], remaining: Int), opening action: NSAccessibility.Action?) async throws(AutomationError) -> PlannedStep {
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
                    return try await select(item, among: revealed.menus.items(remaining: revealed.remaining)).with { planned in planned.owned = planned.plan.isPosting ? owned : [] }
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
            return try await acknowledged(.press, on: target, expecting: read.role == .menuButton ? nil : expected)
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
            let current = selected.isEmpty ? value?.text.flatMap { text in position { $0.label == text } } : selected.count == 1 ? position { $0.element == selected[0] } : nil
            let distance = try ActionStep.menuMovement(in: entries.map(\.label), from: current, to: item)
            let movement = Input<Sample>(.key(.special(distance < 0 ? .up : .down)))
            return try await aim(
                Array(repeating: movement, count: abs(distance)) + [Input<Sample>(.key(.special(.return)))],
                readBack: .value(element: element, attribute: .value, before: value?.scalar, after: .text(item)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    static func ambiguousPress<Reference>(_ snapshots: [Result<ElementSnapshot<Reference>, AccessibilityError>]) -> AutomationError {
        let names = snapshots.map { reply -> String in
            switch reply {
            case .success(let sibling):
                let role = sibling.text(.roleDescription) ?? (sibling.role ?? .unknown).rawValue
                let label = sibling.canDisclose ? sibling.label(recognized: nil) : nil
                return label.map { "\(role) \(String(reflecting: $0.text))" } ?? role
            case .failure: return NSAccessibility.Role.unknown.rawValue
            }
        }
        return .unmatched(SearchError(subject: "item", reason: .ambiguous, candidates: names))
    }

    static func action(named requested: NSAccessibility.Action, in metadata: ElementMetadata) throws(AutomationError) -> NSAccessibility.Action {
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
        case .success(let action): action
        }
    }

    static func menuMovement(in labels: [String?], from start: Int?, to item: String) throws(AutomationError) -> Int {
        let goal = try SearchError.single(labels.indices.filter { labels[$0] == item }, subject: "item", query: item, candidates: labels.compactMap(\.self), named: { _ in item }).mapError(
            AutomationError.unmatched
        ).get()
        let start = try AutomationError.require(start, or: .refused)
        try AutomationError.require(labels.indices.contains(start) && !labels[min(start, goal)...max(start, goal)].contains(nil), .refused)
        return goal - start
    }
}

extension ActionStep.Execution {
    func plan(on target: ElementReference, presented: Bool = false, menuBudget: Int) async throws(AutomationError) -> ActionStep.PlannedStep {
        let element = try await session.actionElement(target)
        try await session.requireOpen()
        func planner() async throws(AutomationError) -> ActionStep.Planner<Timing> { try await self.planner(on: element, presented: presented, menuBudget: menuBudget) }
        switch step.action {
        case .arrange, .copy: throw .refused
        case .set(.rect(let frame)):
            try requireAccessibility()
            return try await session.place(element, for: target, at: frame, among: records, policy: policy, clock: environment.clock)
        case .set(let value): return try await planner().assign(value)
        case .press(let action): return try await planner().press(action)
        case .select(let range): return try await planner().select(range, replacing: nil)
        case .replace(let range, let text): return try await planner().select(range, replacing: text)
        case .input(let input, _): return try await planner().aim([input.along([])], readBack: ActionStep.ReadBack(of: input))
        }
    }

    func planner(on element: Element, presented: Bool = false, menuBudget: Int) async throws(AutomationError) -> ActionStep.Planner<Timing> {
        let read = try await AutomationError.catching { try await element.snapshot(planRequest) }
        try read.requireInteraction(writing: !step.action.is(\.press))
        let modal = await session.modalWindow(for: step.target)
        let named: CGWindowID? =
            switch (modal ?? read.window, read.values[.window]?.element) {
            case (let number?, _): number
            case (nil, let linked?): try await AutomationError.catching { try await linked.reportedWindow }
            case (nil, nil): nil
            }
        let sample = ActionStep.Sample.center(of: read.frame, preferring: read.activation)
        let owner = element.applicationProcess?.pid
        let drawn: ActionStep.WindowHit? =
            switch (named, owner, sample) {
            case (nil, let owner?, let sample?): try await hitTest(at: sample, of: owner)
            case (.some, _, _), (nil, nil, _), (nil, .some, nil): nil
            }
        return ActionStep.Planner(execution: self, read: read, presented: presented, located: named ?? drawn?.number, foreignWindow: drawn.map { $0.owner != owner } == true, menuBudget: menuBudget)
    }
}

extension ApplicationSession { func actionElement(_ target: ElementReference) async throws(AutomationError) -> Element { try await resolveTarget(target, opening: false).bound(to: accessibility) } }

extension Input<ActionStep.Sample> { init(entering text: String) { self.init(text.isEmpty ? .key(.special(.delete)) : .text(text)) } }

extension ElementSnapshot {
    var readableContent: Self {
        get throws(AutomationError) {
            let isWithheld = try isProtected.mapError(AutomationError.init).get()
            try AutomationError.require(!isWithheld, .secureField)
            return self
        }
    }
}

extension ElementSnapshot<Element> {
    func requireInteraction(writing: Bool) throws(AutomationError) {
        let enabled = try AutomationError.catching { try observations.first { $0.name == .enabled }.required(or: .missing).observation.value()?.flag.required() }
        try AutomationError.require(!writing || subrole != .secureTextField || settable == true, .secureField)
        try AutomationError.require(enabled != false, .disabled)
    }
}

extension ElementMetadata {
    func isWritable(_ name: NSAccessibility.Attribute) throws(AccessibilityError) -> Bool {
        do throws(AccessibilityError) { return try writability[name].required(or: .missing).get() } catch where error.isUnsupportedWrite { return false }
    }
}

extension Element {
    func pressTarget(
        includingRoot: Bool, stoppingAt boundaries: Set<NSAccessibility.Role>, selectingRows: Bool, budget: Int
    ) async throws(AutomationError) -> (element: Element, effect: ActionStep.StepOutcome.Resolved.Effect)? {
        try await AutomationError.catching {
            try await firstAncestor(reading: .init(attributes: [.role], details: [.actions]), includingRoot: includingRoot, budget: budget) {
                ancestor async throws(AccessibilityError) -> (element: Element, effect: ActionStep.StepOutcome.Resolved.Effect)?? in
                switch try ancestor.value(\.role) {
                case let role where boundaries.contains(role): .some(nil)
                case _ where try ancestor.metadata.actions.required(or: .missing).get().contains(.press): .some((ancestor.id, .pressed))
                case .row where selectingRows: .some((ancestor.id, .selected))
                default: nil
                }
            }.flatMap(\.self)
        }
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
    func cancelled(after error: AutomationError) async -> AutomationError {
        await withTaskCancellationShield {
            let failures = await [AutomationError?](
                self.async.map { menu in await AccessibilityError.failure { () async throws(AccessibilityError) in try await menu.perform(.cancel) }.map(AutomationError.init) })
            return error.adding(failures)
        }
    }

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
}
