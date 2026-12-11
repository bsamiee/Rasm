internal import Errors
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

    private enum Opening: Sendable {
        case container(Container)
        case menu(AXUIElement)
        case window(CGWindowID)
    }

    // --- [MENUS]

    func level(of ref: Int) throws(DomainError<AutomationReason>) -> InterfaceTree {
        guard let opens = handleStore.controls[ref]?.control.opens,
            let id = handleStore.located[ref],
            let item = handleStore.handles[id]
        else { throw stale(ref) }
        let (answer, itemElement) = try read(item)
        guard answer == .success else { throw item.failure(answer, reading: "menu item") }
        let children: [Int] = itemElement.values[.children]?.elements ?? []
        guard let menuID = children.first(where: { child in handleStore.handles[child]?.role == .menu }) else { throw stale(ref) }
        let (elements, truncated) = try walk([(id: menuID, reach: .menu, depth: 2)], page: nil)
        let snap = AccessibilitySnapshot(
            elements: Array(elements.values),
            roots: [menuID],
            windows: self.windows(blocking: false),
            documents: Array(openCommandDocuments),
            regular: instance.activationPolicy == .regular,
            focused: nil,
            truncated: truncated,
            extras: nil,
            full: [menuID],
        )
        let tree = InterfaceTree(snap, sequence: sequence, under: [menuID: handleStore.locators[opens]], ref: intern)
        locate(tree)
        for container in tree.containers {
            open[container.ref] = container
            try observe(container, opener: handleStore.controls[ref])
        }
        return tree
    }

    func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(DomainError<AutomationReason>) {
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        let head = try read(menu)
        if head.answer == .apiDisabled || head.answer == .cannotComplete { throw menu.failure(head.answer, reading: "menu") }
        guard head.answer == .success, head.element.role == .menu else { return }
        let id = head.element.id
        let row: InstanceState.Window? = try InstanceState.Window.all(.optionOnScreenOnly, catalog: catalog, of: instance.process.pid, remote: true)
            .first { row in row.number == menu.drawingWindow(using: windowRecords) }
        let listing: Int? = handleStore.owners[id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
        let parent: Int? = head.element.values[.parent]?.element.flatMap { parentID in handleStore.owners[parentID] }
        let opener: (control: Control, container: Int)? = [control?.ref, listing, parent].compactMap { ref in ref.flatMap { ref in handleStore.controls[ref] } }.first
        let (elements, truncated) = try walk([(id: id, reach: .menu, depth: 2)], page: nil)
        let shown: [AccessibilityElement] = elements.values.map { element in
            guard element.id == id, let row else { return element }
            return AccessibilityElement(
                id: element.id,
                values: element.values.merging([
                    .position: .point(value: row.frame.origin),
                    .size: .size(value: row.frame.size),
                ]) { _, pos in pos },
                actions: element.actions,
                window: row.number,
                descriptions: element.descriptions,
                settable: element.settable,
                rows: element.rows,
            )
        }
        let snap = AccessibilitySnapshot(
            elements: shown,
            roots: [id],
            windows: self.windows(blocking: false),
            documents: Array(openCommandDocuments),
            regular: instance.activationPolicy == .regular,
            focused: nil,
            truncated: truncated,
            extras: nil,
            full: [id],
        )
        let address: Locator? = opener.map { entry in
            entry.control.opens.map { ref in handleStore.locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole))
        }
        let tree = InterfaceTree(snap, sequence: sequence, under: address.map { locator in [id: locator] } ?? [:], ref: intern)
        locate(tree)
        for container in tree.containers {
            let appeared = open[container.ref] == nil
            open[container.ref] = container
            openedBy[container.ref] = opener
            if appeared { emit(InstanceEvent.Change(opened: container, secure: nil, activation: nil)) }
            try observe(container, opener: opener)
        }
    }

    nonisolated func presenting<References: Collection<Int>, Value>(
        _ refs: References,
        by opening: NSAccessibility.Action? = nil,
        keeping: Bool = false,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(DomainError<AutomationReason>) -> Value,
    ) async throws(DomainError<AutomationReason>) -> (value: Value, activation: ActivationState?, restored: DomainError<AutomationReason>?) {
        let process: pid_t = instance.process.pid
        let frontPID: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
        let front: RunningApplication? =
            switch Result(catching: { () throws(DomainError<ApplicationReason>) -> RunningApplication? in
                guard let frontPID else { return nil }
                return try RunningApplication.all { app in app.processIdentifier == frontPID }.first
            }) {
                case .success(let app): app
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        var levels: [(container: Container?, activation: ActivationState?, keeping: Bool)] = []
        let value = await Result { () async throws(DomainError<AutomationReason>) -> Value in
            for ref in refs {
                levels.append(try await popUp(ref, opening: opening, keeping: keeping, clock: clock))
            }
            return try await body(levels.compactMap(\.container))
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let keptMenu: Bool = kept && levels.last?.container?.kind == .menu
        let opened: Int? = keptMenu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let closed: Result<Void, DomainError<AutomationReason>> = await withTaskCancellationShield {
            await Result { () async throws(DomainError<AutomationReason>) in try await self.cancel(opened, clock: clock) }
        }
        let standing: Bool = kept || levels.contains { level in level.container.map { container in container.kind != .menu } == true }
        let restoring: Result<Bool?, DomainError<AutomationReason>> = await withTaskCancellationShield {
            await Result { () async throws(DomainError<AutomationReason>) -> Bool? in
                guard !standing else { return nil }
                let fronted: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
                guard fronted == process, let front, front.process.pid != process else { return nil }
                let activations = await self.messages()
                guard front.activate() else { return false }
                let receded: Void? = try await self.next({ change in change[case: \.frontmost] == false ? () : nil }, in: activations, clock: clock)
                return receded != nil
            }
        }
        let (back, unrestored): (Bool?, DomainError<AutomationReason>?) =
            switch restoring {
                case .success(let restored): (restored, nil)
                case .failure(let error): (nil, error)
            }
        let unclosed: DomainError<AutomationReason>? =
            switch closed {
                case .success: nil
                case .failure(let error): error
            }
        let restoration: DomainError<AutomationReason>? =
            switch (unrestored, unclosed) {
                case (let first?, let second?): DomainError<AutomationReason>(subject: instance.displayName, reason: .attempts([first, second]))
                case (let single?, nil), (nil, let single?): single
                case (nil, nil): nil
            }
        let presented: Value =
            switch (value, restoration) {
                case (.success(let presented), _): presented
                case (.failure(let error), nil): throw error
                case (.failure(let error), let restoration?):
                    throw DomainError<AutomationReason>(subject: instance.displayName, reason: .attempts([error, restoration]))
            }
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let fronted: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
        let ahead: Bool = standing && !shown.isEmpty && front?.process.pid != process && fronted == process
        let stated: ActivationState? = ahead ? .foreground : shown.first { held in held == .foreground } ?? shown.first
        let activation: ActivationState? = back.map(ActivationState.restored(back:)) ?? stated
        return (presented, activation, restoration)
    }

    nonisolated func presenting<Value>(
        _ ref: Int?,
        by opening: NSAccessibility.Action? = nil,
        keeping: Bool = false,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(DomainError<AutomationReason>) -> Value,
    ) async throws(DomainError<AutomationReason>) -> (value: Value, activation: ActivationState?, restored: DomainError<AutomationReason>?) {
        try await presenting(ref.map { ref in [ref] } ?? [], by: opening, keeping: keeping, clock: clock, body)
    }

    nonisolated func presenting<Value>(
        _ ref: Int?,
        by opening: NSAccessibility.Action? = nil,
        keeping: Bool = false,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: () async throws(DomainError<AutomationReason>) -> Value,
    ) async throws(DomainError<AutomationReason>) -> (value: Value, activation: ActivationState?, restored: DomainError<AutomationReason>?) {
        try await presenting(ref, by: opening, keeping: keeping, clock: clock) { _ async throws(DomainError<AutomationReason>) in try await body() }
    }

    private func popUp(
        _ ref: Int,
        opening: NSAccessibility.Action? = nil,
        keeping: Bool = false,
        clock: some Clock<Duration> = SuspendingClock(),
    ) async throws(DomainError<AutomationReason>) -> (container: Container?, activation: ActivationState?, keeping: Bool) {
        if let held = open[ref], try usable(held) {
            return (held, nil, true)
        }
        guard handleStore.locators.indices.contains(ref) else { throw stale(ref) }
        let openers = openers(along: handleStore.locators[ref].steps, by: opening)
        guard !openers.isEmpty else { throw stale(ref) }
        return try await step(openers: openers, index: 0, targetRef: ref, opening: opening, keeping: keeping, clock: clock)
    }

    private func step(
        openers: [(control: Control, action: NSAccessibility.Action)],
        index: Int,
        targetRef: Int,
        opening: NSAccessibility.Action?,
        keeping: Bool,
        clock: some Clock<Duration>,
    ) async throws(DomainError<AutomationReason>) -> (container: Container?, activation: ActivationState?, keeping: Bool) {
        let (opener, requested) = openers[index]
        let terminal: Bool = opener.ref == targetRef && opening != nil
        let kept: Bool = keeping && terminal
        let extra: Bool = bars.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let native: Bool = bars.contains { bar in bar.kind == .menuBar && opener.locator.steps.starts(with: bar.locator.steps) }
        let anchored: [Container] = open.values.filter { held in
            held.kind == .menu && held.locator.steps.dropLast().elementsEqual(opener.locator.steps)
        }
        if !terminal {
            for standing in anchored where try usable(standing) {
                if index + 1 < openers.count {
                    return try await step(openers: openers, index: index + 1, targetRef: targetRef, opening: opening, keeping: keeping, clock: clock)
                }
                return (standing, nil, kept)
            }
        }
        let element: AXUIElement = try await resolve(opener.ref)
        let (answer, shown) = try read(element)
        if answer != .success { throw element.failure(answer, reading: opener.controlDescription) }
        let action: NSAccessibility.Action = !terminal && !shown.actions.contains(requested) && shown.actions.contains(.showMenu) ? .showMenu : requested
        let subject = "\(action.rawValue) on \(element.diagnosticName)"
        let process: pid_t = instance.process.pid
        if native || extra, !instance.isActive {
            let owner = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
            if owner != process { _ = instance.activate() }
        }
        let events = messages(replaying: false)
        let catalog = WindowCatalog(connection: connection)
        let before: Set<CGWindowID> = try Set(InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], catalog: catalog, of: process).map(\.number))
        let existing: Set<Int> = Set(open.values.filter { held in held.kind != .menu || !held.locator.steps.dropLast().elementsEqual(opener.locator.steps) }.map(\.ref))
        let collapsed: Bool = shown.flag(.expanded) == false
        let (replies, reply) = AsyncStream<Result<AXError, DomainError<AutomationReason>>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let hold = try await foregroundGrant.holding(
            excluding: { application in application.processIdentifier == process },
            { () async throws(DomainError<AutomationReason>) -> (Opening?, Task<Result<AXError, DomainError<AutomationReason>>, Never>) in
                let pressed = Task {
                    let answer = await Result { () async throws(DomainError<AutomationReason>) -> AXError in try await Self.press(element, action: action, within: self.policy.messagingTimeout) }
                    reply.yield(answer)
                    reply.finish()
                    return answer
                }
                let readback: Opening? = try await Task.withTimeout(self.policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> Opening in
                    let states = events.filter { message in message.is(\.state) }.map { _ in Result<AXError, DomainError<AutomationReason>>?.none }
                    for await wake in chain([Result<AXError, DomainError<AutomationReason>>?.none].async, merge(states, replies.map(Optional.some))) {
                        if let resolved = try await self.opening(of: opener, after: existing, windows: before, collapsed: collapsed) {
                            return resolved
                        }
                        if case .some(.failure(let error)) = wake { throw error }
                        if case .some(.success(let code)) = wake, code != .success {
                            throw DomainError<AutomationReason>(code, subject: subject, process: process, call: .action)
                        }
                    }
                    throw DomainError<AutomationReason>(subject: subject, reason: .unanswered)
                }
                return (readback, pressed)
            },
        )
        if let released = hold.released { throw released }
        let (readback, pressedTask) = try hold.value.get()
        let activation: ActivationState = instance.isActive ? .foreground : .background
        let container: Container? = try await resolveOpenedContainer(readback, opener: opener, pressedTask: pressedTask)
        if index + 1 < openers.count {
            return try await step(openers: openers, index: index + 1, targetRef: targetRef, opening: opening, keeping: keeping, clock: clock)
        }
        return (container, activation, kept)
    }

    private func resolveOpenedContainer(
        _ readback: Opening?,
        opener: Control,
        pressedTask: Task<Result<AXError, DomainError<AutomationReason>>, Never>,
    ) async throws(DomainError<AutomationReason>) -> Container? {
        switch readback {
            case .container(let opened):
                return opened
            case .menu(let menu):
                try track(menu, openedBy: opener)
                return open.values.first { held in handleStore.located[held.ref].flatMap { id in handleStore.handles[id] } == menu }
            case .window, nil:
                _ = try await pressedTask.value.get()
                return nil
        }
    }

    private func opening(of opener: Control, after existing: Set<Int>, windows: Set<CGWindowID>, collapsed: Bool) throws(DomainError<AutomationReason>) -> Opening? {
        guard let id = handleStore.located[opener.ref], let element = handleStore.handles[id] else { return nil }
        let (answer, shown) = try read(element)
        if answer == .apiDisabled { throw element.failure(answer, reading: "attributes") }
        guard answer == .success else { return nil }
        let children = Set(shown.elementChildren)
        let linked = Set(shown.values[.linkedUIElements]?.elements ?? [])
        let trackResults: [Result<Void, DomainError<AutomationReason>>] = children.compactMap { childID in handleStore.handles[childID] }.map { child in
            Result { () throws(DomainError<AutomationReason>) in try track(child, openedBy: opener) }
        }
        let trackFailures: [DomainError<AutomationReason>] = trackResults.compactMap { result in
            if case .failure(let error) = result { error } else { nil }
        }
        if let nonTimeoutError = trackFailures.first(where: { error in error.reason != .unanswered }) {
            throw nonTimeoutError
        }
        let fresh = open.values.filter { held in !existing.contains(held.ref) }
        let attached: [Container] = fresh.filter { held in
            guard let id = handleStore.located[held.ref] else { return false }
            let addressed: Bool = held.kind == .menu && held.locator.steps.dropLast().elementsEqual(opener.locator.steps)
            return addressed || children.contains(id) || linked.contains(id)
        }
        for scope in attached where try usable(scope) {
            return .container(scope)
        }
        for held in fresh where try usable(held) {
            return .container(held)
        }
        let expanded: Bool? = shown.flag(.expanded)
        if collapsed, expanded == true, let menuID = children.first(where: { child in handleStore.handles[child]?.role == .menu }), let menu = handleStore.handles[menuID] {
            return .menu(menu)
        }
        let catalog = WindowCatalog(connection: connection)
        let currentWindows = try InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], catalog: catalog, of: instance.process.pid)
        if let opened = currentWindows.first(where: { row in !windows.contains(row.number) }) {
            return .window(opened.number)
        }
        if let timeoutError = trackFailures.first(where: { error in error.reason == .unanswered }) {
            throw timeoutError
        }
        return nil
    }

    private func usable(_ container: Container) throws(DomainError<AutomationReason>) -> Bool {
        if container.kind == .menu {
            guard let element = handleStore.located[container.ref].flatMap({ id in handleStore.handles[id] }),
                element.frame != nil
            else { return false }
            return true
        }
        guard let number = container.window else { return true }
        let catalog = WindowCatalog(connection: connection)
        let row: InstanceState.Window? = try InstanceState.Window.all(.optionIncludingWindow, catalog: catalog, relativeTo: number).first { row in row.number == number }
        return row?.onScreen == true
    }

    private func openers(along steps: [Locator.Step], by opening: NSAccessibility.Action?) -> [(control: Control, action: NSAccessibility.Action)] {
        steps.indices.compactMap { index in
            let prefix = Locator(steps: Array(steps[...index]))
            guard let ref = handleStore.locators.firstIndex(of: prefix), let control = handleStore.controls[ref]?.control else { return nil }
            let action: NSAccessibility.Action =
                control.opens != nil || control.opensPopup == true || control.role == .comboBox
                ? (opening ?? .press)
                : .press
            return (control, action)
        }
    }

    private func cancel(_ level: Int?, clock: some Clock<Duration>) async throws(DomainError<AutomationReason>) {
        guard let level, let id = handleStore.located[level], let element = handleStore.handles[id] else { return }
        let events = messages()
        let answer = element.performAction(.cancel)
        if answer != .success {
            let subject = "\(NSAccessibility.Action.cancel.rawValue) on \(element.diagnosticName)"
            throw DomainError<AutomationReason>(answer, subject: subject, process: instance.process.pid, call: .action)
        }
        _ = try await next(
            { change in
                if case .closed(let container, _, _, _) = change, container == level { () } else { nil }
            },
            in: events,
            clock: clock,
        )
    }

    func resolve(_ ref: Int) async throws(DomainError<AutomationReason>) -> AXUIElement {
        guard handleStore.locators.indices.contains(ref) else { throw stale(ref) }
        let live: () -> AXUIElement? = { self.handleStore.located[ref].flatMap { id in self.handleStore.handles[id] } }
        if let element = live() { return element }
        let steps: [Locator.Step] = handleStore.locators[ref].steps
        let within: InterfaceTree.ReadScope? = open.values.last { container in steps.starts(with: container.locator.steps) }.map { container in .container(ref: container.ref) }
        let scope: InterfaceTree.ReadScope? = within ?? (open.isEmpty && bars.isEmpty ? .application : nil)
        if let scope { _ = try await interface(scope) }
        if let element = live() { return element }
        for (opener, _) in openers(along: handleStore.locators[ref].steps, by: nil) {
            do throws(DomainError<AutomationReason>) {
                _ = try await popUp(opener.ref)
            } catch  where error.reason.is(\.notOpen) {
                continue
            }
            if let element = live() { return element }
        }
        let rowRef: Int? = handleStore.controls[ref].flatMap { held in held.control.kind == .row ? ref : held.control.parent }
        let row: (control: Control, container: Int)? = rowRef.flatMap { rowRef in handleStore.controls[rowRef] }
        let collection: Int? = row.flatMap { row in self.handleStore.lists[row.control.ref] }.flatMap { list in self.handleStore.controls[list]?.control.role == .list ? nil : list }
        let list: AXUIElement? = collection.flatMap { list in self.handleStore.located[list] }.flatMap { id in self.handleStore.handles[id] }
        if let row, let index = row.control.index, let list {
            let fetched: AXUIElement? = try list.elements(.rows, in: index..<(index + 1)).first
            let shown: AXError? = fetched.map { rowElement in rowElement.performAction(.scrollToVisibleAction) }
            if let shown, shown != .success { throw list.failure(shown, reading: "rows") }
            _ = try await interface(.application)
            if let element = live() { return element }
        }
        throw stale(ref)
    }

    func frame(of ref: Int) async throws(DomainError<AutomationReason>) -> (window: CGWindowID?, frame: CGRect) {
        if let drawn = handleStore.drawn[ref] { return (drawn.window, drawn.frame) }
        let element = try await resolve(ref)
        let catalog = WindowCatalog(connection: connection)
        let records = catalog.allWindows(options: [.spaces])
        guard let frame = element.frame else { throw stale(ref) }
        return (element.drawingWindow(using: records), frame)
    }

    func stale(_ ref: Int) -> DomainError<AutomationReason> {
        let steps: [Locator.Step] = handleStore.locators.indices.contains(ref) ? handleStore.locators[ref].steps : []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        let control: Control? = handleStore.controls[ref]?.control
        let role: String = control.flatMap { control in control.role.description(with: control.subrole) } ?? "reference"
        let subject: String = (control?.label?.text ?? open[ref]?.title).map { label in "\(role) \(String(reflecting: label))" } ?? role
        return DomainError<AutomationReason>(subject: subject, reason: .notOpen(nearest: reached.map { container in [container.title ?? container.kind.rawValue] } ?? []))
    }
}

extension Control {
    fileprivate var controlDescription: String {
        let roleName = role.description(with: subrole) ?? role.rawValue
        return self.label.map { text in "\(roleName) \(String(reflecting: text.text))" } ?? roleName
    }
}
