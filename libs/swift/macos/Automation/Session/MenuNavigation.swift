internal import Errors
internal import Algorithms
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    private struct Level: Sendable {
        let container: Container?
        let activation: ActivationState?
        let keeping: Bool
    }

    private enum Move: Sendable {
        case held(Container)
        case step(ref: Int, index: Int)
        case unreachable(DomainError<AutomationReason>)
    }

    private enum Opened: Sendable {
        case container(Container?)
        case window
    }

    // --- [MENUS]

    func level(of ref: Int) throws(DomainError<AutomationReason>) -> InterfaceTree {
        let item: Control? = handleStore.controls[ref]?.control
        let menu: AXUIElement? = try (item?.opens).flatMap { _ in handleStore.element(ref) }.flatMap { element throws(DomainError<AutomationReason>) in
            try element.elements(.children).first { child in child.role == .menu }
        }
        return switch try menu.flatMap({ menu throws(DomainError<AutomationReason>) in try track(menu, openedBy: item) }) {
        case let tree?: tree
        case nil: throw stale(ref)
        }
    }

    func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(DomainError<AutomationReason>) -> InterfaceTree? {
        let head = read(menu)
        let root: AccessibilityElement? = try menu.answered(head.answer, head.element, reading: "menu").flatMap { (element: AccessibilityElement) -> AccessibilityElement? in
            element.role == .menu ? element : nil
        }
        return try root.map { root throws(DomainError<AutomationReason>) -> InterfaceTree in
            let row: InstanceState.Window? = menu.drawingWindow(using: connection.windows()).flatMap { number in InstanceState.Window.described(number, in: connection) }.flatMap { row in
                row.onScreen && row.owner == instance.process.pid ? row : nil
            }
            let listing: Int? = handleStore.owners[root.id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
            let opener: (control: Control, container: Int)? = [control?.ref, listing, root.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }].firstNonNil { ref in
                ref.flatMap { ref in handleStore.controls[ref] }
            }
            let (elements, truncated) = try walk([(id: root.id, reach: .menu, depth: 2)], page: nil)
            let framed: AccessibilityElement? = row.flatMap { row in
                elements[root.id].map { element in
                    AccessibilityElement(
                        id: element.id, values: element.merging([.position: .point(value: row.frame.origin), .size: .size(value: row.frame.size)]).values, actions: element.actions, window: row.number,
                        descriptions: element.descriptions, settable: element.settable, rows: element.rows)
                }
            }
            let tree = InterfaceTree(
                AccessibilitySnapshot(
                    elements: Array(elements.merging(framed.map { framed in [framed.id: framed] } ?? [:]) { _, framed in framed }.values), roots: [root.id], windows: windows(blocking: false),
                    documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular, focused: nil, truncated: truncated, extras: nil, full: [root.id]), sequence: sequence,
                under: opener.map { entry in [root.id: entry.control.opens.map { ref in handleStore.locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole))]
                } ?? [:], ref: intern)
            locate(tree)
            let drawn: Bool = row != nil || root.frame != nil
            _ = try tree.containers.map { container throws(DomainError<AutomationReason>) in
                let appeared: Bool = open.updateValue(container, forKey: container.ref) == nil
                openedBy[container.ref] = opener
                _ = (appeared && drawn ? container : nil).map { container in emit(InstanceEvent.Change(opened: container, secure: nil, activation: nil)) }
                try observe(container, opener: opener)
            }
            return tree
        }
    }

    // --- [PRESENTATION]

    nonisolated func presenting<Value>(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, clock: some Clock<Duration> & Sendable = SuspendingClock(),
        _ body: ([Container]) async throws(DomainError<AutomationReason>) -> Value
    ) async throws(DomainError<AutomationReason>) -> (value: Value, activation: ActivationState?, restored: DomainError<AutomationReason>?) {
        let process: pid_t = instance.process.pid
        let front: RunningApplication? = try RunningApplication.front
        let (levels, reached) = await reach(refs, by: opening, keeping: keeping, clock: clock)
        let containers: [Container] = levels.compactMap(\.container)
        let value: Result<Value, DomainError<AutomationReason>> = await Result { () async throws(DomainError<AutomationReason>) -> Value in
            try reached.get()
            return try await body(containers)
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let standing: Bool = kept || containers.contains { container in container.kind != .menu }
        let opened: Int? = kept && levels.last?.container?.kind == .menu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let back: RunningApplication? = front.flatMap { front in standing || front.process.pid == process ? nil : front }
        let closed: Result<Int?, DomainError<AutomationReason>> = await withTaskCancellationShield {
            await Result { () async throws(DomainError<AutomationReason>) -> Int? in try await self.cancel(opened, clock: clock) }
        }
        let restoring: Result<ActivationState?, DomainError<AutomationReason>> = await withTaskCancellationShield {
            await Result { () async throws(DomainError<AutomationReason>) -> ActivationState? in
                let activations = await self.messages()
                let receding: RunningApplication? = try back.flatMap { back throws(DomainError<AutomationReason>) in
                    try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() } == process ? back : nil
                }
                return switch (receding, receding.flatMap { back in back.application.activate() ? back : nil }) {
                case (nil, _): nil
                case (_?, nil): .restored(back: false)
                case (_?, _?):
                    try await self.next({ change in change[case: \.frontmost] == false ? ActivationState.restored(back: true) : nil }, in: activations, clock: clock) ?? .restored(back: false)
                }
            }
        }
        let restoration = DomainError<AutomationReason>.joined([restoring[case: \.failure], closed[case: \.failure]], subject: instance.displayName)
        let presented: Value = try value.mapError { failure in DomainError<AutomationReason>.joined([failure, restoration], subject: instance.displayName) ?? failure }.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let fronted: pid_t? = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }
        let stated: ActivationState? = (standing && !shown.isEmpty && front?.process.pid != process && fronted == process) || shown.contains(.foreground) ? .foreground : shown.first
        return (presented, restoring[case: \.success].flatMap(\.self) ?? stated, restoration)
    }

    private nonisolated func reach(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action?, keeping: Bool, clock: some Clock<Duration> & Sendable
    ) async -> (levels: [Level], reached: Result<Void, DomainError<AutomationReason>>) {
        await refs.async.flatMap { ref in await self.moves(toward: ref, by: opening).async }.reduce(([], .success(()))) { walked, move in
            switch walked.reached {
            case .success:
                switch await Result(catching: { () async throws(DomainError<AutomationReason>) in try await self.advance(move, by: opening, keeping: keeping, clock: clock) }) {
                case .success(let levels): (walked.levels + levels, .success(()))
                case .failure(let failure): (walked.levels, .failure(failure))
                }
            case .failure: walked
            }
        }
    }

    private func moves(toward ref: Int, by opening: NSAccessibility.Action?) -> [Move] {
        switch (open[ref].flatMap { held in usable(held) ? held : nil }, handleStore.locator(ref)) {
        case let (held?, _): [.held(held)]
        case let (nil, locator?) where locator.steps.indices.contains(where: { index in opener(along: locator.steps, at: index, by: opening) != nil }):
            locator.steps.indices.map { index in .step(ref: ref, index: index) }
        case (nil, _): [.unreachable(stale(ref))]
        }
    }

    private func advance(_ move: Move, by opening: NSAccessibility.Action?, keeping: Bool, clock: some Clock<Duration>) async throws(DomainError<AutomationReason>) -> [Level] {
        switch move {
        case .held(let held): [Level(container: held, activation: nil, keeping: true)]
        case .unreachable(let failure): throw failure
        case .step(let ref, let index):
            switch opener(along: handleStore.locators[ref].steps, at: index, by: opening).map({ opener in
                (opener, opener.terminal ? nil : open.values.first { held in held.anchored(under: opener.control) && usable(held) })
            }) {
            case nil: []
            case let (_, standing?)?: [Level(container: standing, activation: nil, keeping: false)]
            case let (opener, nil)?: [try await popUp(opener.control, by: opener.action, terminal: opener.terminal, keeping: keeping, clock: clock)]
            }
        }
    }

    private func popUp(_ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, clock: some Clock<Duration>) async throws(DomainError<AutomationReason>) -> Level {
        let element: AXUIElement = try await resolve(control.ref)
        let shown: AccessibilityElement =
            switch read(element) {
            case (.success, let shown): shown
            case (let answer, _): throw element.failure(answer, reading: control.named)
            }
        let action: NSAccessibility.Action = terminal ? requested : [requested, .showMenu, .press].first { candidate in shown.actions.contains(candidate) } ?? requested
        let subject = "\(action.rawValue) on \(element.diagnosticName)"
        let process: pid_t = instance.process.pid
        _ = try (bars.contains { bar in control.locator.steps.starts(with: bar.locator.steps) } && !instance.isActive ? instance : nil).flatMap { application throws(DomainError<AutomationReason>) in
            try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() } == process ? nil : application
        }?.application.activate()
        let events = live.stream()
        let before: Set<CGWindowID> = Set(InstanceState.Window.listed(in: connection, of: process) { row in row.onScreen && !row.desktop }.map(\.number))
        let existing: Set<Int> = Set(open.values.filter { held in !held.anchored(under: control) }.map(\.ref))
        let collapsed: Bool = shown.flag(.expanded) == false
        let (replies, reply) = AsyncStream<Result<AXError, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let hold = try await foregroundGrant.holding(excluding: { application in application.processIdentifier == process }) {
            () async throws(DomainError<AutomationReason>) -> (Opened?, Task<Result<AXError, DomainError<AutomationReason>>, Never>) in
            let pressed = Task {
                let answer = await Result { () async throws(DomainError<AutomationReason>) -> AXError in try await Self.press(element, action: action, within: self.policy.messagingTimeout) }
                reply.yield(answer)
                reply.finish()
                return answer
            }
            let readback: Opened? = try await Task.withTimeout(self.policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> Opened in
                let wakes = chain(
                    [Result<AXError, DomainError<AutomationReason>>?.none].async,
                    merge(events.filter { message in message.is(\.state) }.map { _ in Result<AXError, DomainError<AutomationReason>>?.none }, replies.map(Optional.some)))
                let settled: Result<Opened, DomainError<AutomationReason>>? = await wakes.compactMap { wake async -> Result<Opened, DomainError<AutomationReason>>? in
                    switch (
                        await Result(catching: { () async throws(DomainError<AutomationReason>) in try await self.opened(by: control, after: existing, windows: before, collapsed: collapsed) }), wake
                    ) {
                    case (.success(let opened?), _): .success(opened)
                    case (.failure(let failure), _), (.success(nil), .failure(let failure)): .failure(failure)
                    case (.success(nil), .success(let code)) where code != .success: .failure(DomainError<AutomationReason>(code, subject: subject, process: self.instance.process, call: .action))
                    case (.success(nil), .success), (.success(nil), nil): nil
                    }
                }.first { _ in true }
                return try (settled ?? .failure(DomainError<AutomationReason>(subject: subject, reason: .unanswered))).get()
            }
            return (readback, pressed)
        }
        let (readback, pressed) =
            switch (hold.released, hold.value) {
            case (let released?, _): throw released
            case (nil, .failure(let failure)): throw failure
            case (nil, .success(let held)): held
            }
        let activation: ActivationState = instance.isActive ? .foreground : .background
        let container: Container? =
            switch readback {
            case .container(let container): container
            case .window, nil: try await pressed.value.map { _ in Container?.none }.get()
            }
        return Level(container: container, activation: activation, keeping: keeping && terminal)
    }

    private func opened(by opener: Control, after existing: Set<Int>, windows: Set<CGWindowID>, collapsed: Bool) throws(DomainError<AutomationReason>) -> Opened? {
        let shown: AccessibilityElement? =
            switch handleStore.element(opener.ref).map({ element in (element, read(element)) }) {
            case let (element, (.apiDisabled, _))?: throw element.failure(.apiDisabled, reading: "attributes")
            case let (_, (.success, held))?: held
            case .some, nil: nil
            }
        let children: [AccessibilityElement.ID] = shown?.elementChildren ?? []
        let elements: [AXUIElement] = children.compactMap { child in handleStore.handles[child] }
        let related = Set(children + (shown?.values[.linkedUIElements]?.elements ?? []))
        let failures: [DomainError<AutomationReason>] = elements.compactMap { (child: AXUIElement) -> DomainError<AutomationReason>? in
            Result(catching: { () throws(DomainError<AutomationReason>) in try track(child, openedBy: opener) })[case: \.failure]
        }
        let (refused, unanswered) = failures.partitioned { (failure: DomainError<AutomationReason>) -> Bool in failure.reason == .unanswered }
        let ready: [Container] = open.values.filter { held in !existing.contains(held.ref) && usable(held) }
        let found: Container? = ready.first { held in handleStore.located[held.ref].map { id in held.anchored(under: opener) || related.contains(id) } == true } ?? ready.first
        let menu: AXUIElement? = collapsed && shown?.flag(.expanded) == true ? elements.first { child in child.role == .menu } : nil
        return switch (shown, refused.first, found, menu) {
        case (nil, _, _, _): nil
        case (_, let failure?, _, _): throw failure
        case (_, nil, let found?, _): .container(found)
        case (_, nil, nil, let menu?): .container(try track(menu, openedBy: opener)?.containers.first ?? open.values.first { held in handleStore.element(held.ref) == menu })
        case (_, nil, nil, nil):
            switch (InstanceState.Window.listed(in: connection, of: instance.process.pid, where: { row in row.onScreen && !row.desktop && !windows.contains(row.number) }).first, unanswered.first) {
            case (_?, _): .window
            case (nil, let failure?): throw failure
            case (nil, nil): nil
            }
        }
    }

    private func usable(_ container: Container) -> Bool {
        switch container.kind {
        case .menu: handleStore.element(container.ref)?.frame != nil
        case .window, .dialog, .panel, .sheet, .popover, .drawer, .prompt, .menuBar, .statusItem, .toolbar, .web:
            container.window.map { number in InstanceState.Window.described(number, in: connection)?.onScreen == true } ?? true
        }
    }

    private func opener(along steps: [Locator.Step], at index: Int, by opening: NSAccessibility.Action?) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? {
        let next: Locator.Step.Role? = steps.dropFirst(index + 1).first?.role
        return handleStore.locators.firstIndex(of: Locator(steps: Array(steps[...index]))).flatMap { ref in handleStore.controls[ref]?.control }.flatMap {
            (control: Control) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? in
            switch (next, opening, control.opens, control.opensPopup, control.role) {
            case let (nil, action?, _, _, _): (control, action, true)
            case (_?, _, _?, _, _), (_?, _, nil, true?, _), (_?, _, nil, _, .comboBox): (control, .press, false)
            case (.element(.menu), _, nil, _, _): (control, .showMenu, false)
            case (nil, nil, _, _, _), (_?, _, nil, _, _): nil
            }
        }
    }

    private func cancel(_ menu: Int?, clock: some Clock<Duration>) async throws(DomainError<AutomationReason>) -> Int? {
        let events = messages()
        return switch menu.flatMap({ menu in handleStore.element(menu).map { element in (menu, element, element.performAction(.cancel)) } }) {
        case nil: nil
        case let (menu, _, .success)?: try await next({ change in change[case: \.closed]?.container == menu ? menu : nil }, in: events, clock: clock)
        case let (_, element, answer)?: throw .init(answer, subject: "\(NSAccessibility.Action.cancel.rawValue) on \(element.diagnosticName)", process: instance.process, call: .action)
        }
    }

    // --- [REFERENCES]

    func resolve(_ ref: Int) async throws(DomainError<AutomationReason>) -> AXUIElement {
        let scope: InterfaceTree.ReadScope? =
            switch handleStore.locator(ref) {
            case let locator?:
                open.values.last { container in locator.steps.starts(with: container.locator.steps) }.map { container in .container(ref: container.ref) }
                    ?? (open.isEmpty && bars.isEmpty ? .application : nil)
            case nil: throw stale(ref)
            }
        let reread: AXUIElement? =
            switch (handleStore.element(ref), scope) {
            case let (element?, _): element
            case let (nil, scope?): try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
            case (nil, nil): nil
            }
        let reached: AXUIElement? =
            switch reread {
            case let element?: element
            case nil:
                switch await reach([ref], by: nil, keeping: false, clock: SuspendingClock()).reached {
                case .failure(let failure) where !failure.reason.is(\.notOpen): throw failure
                case .success, .failure: handleStore.element(ref)
                }
            }
        let row: Control? = handleStore.controls[ref].flatMap { (held: (control: Control, container: Int)) -> Control? in
            held.control.kind == .row ? held.control : held.control.parent.flatMap { (parent: Int) -> Control? in handleStore.controls[parent]?.control }
        }
        let listed: (index: Int, list: AXUIElement)? = row.flatMap { (row: Control) -> (index: Int, list: AXUIElement)? in
            row.index.flatMap { (index: Int) -> (index: Int, list: AXUIElement)? in
                handleStore.lists[row.ref].flatMap { (list: Int) -> AXUIElement? in handleStore.controls[list]?.control.role == .list ? nil : handleStore.element(list) }.map { list in (index, list) }
            }
        }
        let scrolled: AXUIElement? =
            switch (reached, listed) {
            case let (element?, _): element
            case let (nil, (index, list)?):
                switch try list.elements(.rows, in: index..<(index + 1)).first?.performAction(.scrollToVisibleAction) {
                case .success, nil: try await interface(.application).located[ref].flatMap { id in handleStore.handles[id] }
                case let answer?: throw list.failure(answer, reading: "rows")
                }
            case (nil, nil): nil
            }
        return switch scrolled {
        case let element?: element
        case nil: throw stale(ref)
        }
    }

    func frame(of ref: Int) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, frame: CGRect) {
        let placed: (window: CGWindowID?, frame: CGRect)? =
            switch handleStore.drawn[ref] {
            case let drawn?: (drawn.window, drawn.frame)
            case nil: try await Optional(resolve(ref)).flatMap { element in element.frame.map { frame in (element.drawingWindow(using: connection.windows()), frame) } }
            }
        return switch placed {
        case let placed?: placed
        case nil: throw stale(ref)
        }
    }

    func stale(_ ref: Int) -> DomainError<AutomationReason> {
        let steps: [Locator.Step] = handleStore.locator(ref)?.steps ?? []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        let subject: String = handleStore.controls[ref]?.control.named ?? (open[ref]?.title).map { title in "reference \(String(reflecting: title))" } ?? "reference"
        return DomainError<AutomationReason>(subject: subject, reason: .notOpen(nearest: reached.map { container in [container.title ?? container.kind.rawValue] } ?? []))
    }
}

extension Control {
    fileprivate var named: String {
        let kind: String = role.description(with: subrole) ?? role.rawValue
        let labelled: String = presentation.label.map { (label: Label) -> String in " \(String(reflecting: label.text))" } ?? ""
        return kind + labelled
    }
}

extension Container { fileprivate func anchored(under control: Control) -> Bool { kind == .menu && locator.steps.dropLast().elementsEqual(control.locator.steps) } }
