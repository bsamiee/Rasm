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

    @discardableResult func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(DomainError<AutomationReason>) -> InterfaceTree? {
        let head = read(menu)
        let root: AccessibilityElement? =
            switch (head.answer, head.element.role) {
            case (.apiDisabled, _), (.cannotComplete, _): throw menu.failure(head.answer, reading: "menu")
            case (.success, .menu): head.element
            case (_, _): nil
            }
        return try root.map { root throws(DomainError<AutomationReason>) -> InterfaceTree in
            let catalog = WindowCatalog(connection: connection)
            let row: InstanceState.Window? = menu.drawingWindow(using: catalog.allWindows(options: [.spaces])).flatMap { number in InstanceState.Window.described(number, in: catalog) }.flatMap {
                row in row.onScreen && row.owner == instance.process.pid ? row : nil
            }
            let listing: Int? = handleStore.owners[root.id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
            let opener: (control: Control, container: Int)? = [control?.ref, listing, root.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }].firstNonNil { ref in
                ref.flatMap { ref in handleStore.controls[ref] }
            }
            let (elements, truncated) = try walk([(id: root.id, reach: .menu, depth: 2)], page: nil)
            let shown: [AccessibilityElement] = elements.values.map { element in
                switch (element.id == root.id, row) {
                case let (true, row?):
                    AccessibilityElement(
                        id: element.id, values: element.values.merging([.position: .point(value: row.frame.origin), .size: .size(value: row.frame.size)]) { _, drawn in drawn },
                        actions: element.actions, window: row.number, descriptions: element.descriptions, settable: element.settable, rows: element.rows)
                case (_, _): element
                }
            }
            let tree = InterfaceTree(
                AccessibilitySnapshot(
                    elements: shown, roots: [root.id], windows: windows(blocking: false), documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular, focused: nil,
                    truncated: truncated, extras: nil, full: [root.id]), sequence: sequence,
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
        let front: RunningApplication? = try DomainError<AutomationReason>.catching {
            try ProcessSerial.frontProcess().flatMap { pid in try RunningApplication.all { application in application.processIdentifier == pid }.first }
        }
        let (levels, reached) = await reach(refs, by: opening, keeping: keeping, clock: clock)
        let value: Result<Value, DomainError<AutomationReason>> = await Result { () async throws(DomainError<AutomationReason>) -> Value in
            try reached.get()
            return try await body(levels.compactMap(\.container))
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let standing: Bool = kept || levels.contains { level in level.container.map { container in container.kind != .menu } == true }
        let opened: Int? = kept && levels.last?.container?.kind == .menu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let back: RunningApplication? = standing ? nil : front.flatMap { front in front.process.pid == process ? nil : front }
        let closed: Result<Int?, DomainError<AutomationReason>> = await withTaskCancellationShield {
            await Result { () async throws(DomainError<AutomationReason>) -> Int? in try await self.cancel(opened, clock: clock) }
        }
        let restoring: Result<Bool?, DomainError<AutomationReason>> = await withTaskCancellationShield {
            await Result { () async throws(DomainError<AutomationReason>) -> Bool? in
                let activations = self.live.stream()
                let receding: RunningApplication? = try back.flatMap { back throws(DomainError<AutomationReason>) in
                    try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() } == process ? back : nil
                }
                return switch (receding, receding.flatMap { back in back.application.activate() ? back : nil }) {
                case (nil, _): nil
                case (_?, nil): false
                case (_?, _?): try await self.next({ change in change[case: \.frontmost] == false ? true : nil }, in: activations, clock: clock) ?? false
                }
            }
        }
        let restoration = DomainError<AutomationReason>.joined([restoring[case: \.failure], closed[case: \.failure]], subject: instance.displayName)
        let presented: Value = try value.mapError { failure in DomainError<AutomationReason>.joined([failure, restoration], subject: instance.displayName) ?? failure }.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let fronted: pid_t? = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }
        let stated: ActivationState? = standing && !shown.isEmpty && front?.process.pid != process && fronted == process ? .foreground : shown.first { held in held == .foreground } ?? shown.first
        return (presented, restoring[case: \.success].flatMap(\.self).map(ActivationState.restored(back:)) ?? stated, restoration)
    }

    private nonisolated func reach(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action?, keeping: Bool, clock: some Clock<Duration> & Sendable
    ) async -> (levels: [(container: Container?, activation: ActivationState?, keeping: Bool)], reached: Result<Void, DomainError<AutomationReason>>) {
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

    private func advance(
        _ move: Move, by opening: NSAccessibility.Action?, keeping: Bool, clock: some Clock<Duration>
    ) async throws(DomainError<AutomationReason>) -> [(container: Container?, activation: ActivationState?, keeping: Bool)] {
        switch move {
        case .held(let held): [(held, nil, true)]
        case .unreachable(let failure): throw failure
        case .step(let ref, let index):
            switch opener(along: handleStore.locators[ref].steps, at: index, by: opening).map({ opener in
                (opener, opener.terminal ? nil : open.values.first { held in held.anchored(under: opener.control) && usable(held) })
            }) {
            case nil: []
            case let (_, standing?)?: [(standing, nil, false)]
            case let (opener, nil)?: [try await popUp(opener.control, by: opener.action, terminal: opener.terminal, keeping: keeping, clock: clock)]
            }
        }
    }

    private func popUp(
        _ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, clock: some Clock<Duration>
    ) async throws(DomainError<AutomationReason>) -> (container: Container?, activation: ActivationState?, keeping: Bool) {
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
        let before: Set<CGWindowID> = Set(InstanceState.Window.listed(in: WindowCatalog(connection: connection), of: process, where: \.onScreen).map(\.number))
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
                    case (.success(nil), .success(let code)) where code != .success: .failure(DomainError<AutomationReason>(code, subject: subject, process: process, call: .action))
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
        return (container, activation, keeping && terminal)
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
            switch (
                InstanceState.Window.listed(in: WindowCatalog(connection: connection), of: instance.process.pid, where: \.onScreen).contains { row in !windows.contains(row.number) }, unanswered.first
            ) {
            case (true, _): .window
            case (false, let failure?): throw failure
            case (false, nil): nil
            }
        }
    }

    private func usable(_ container: Container) -> Bool {
        switch (container.kind, container.window) {
        case (.menu, _): handleStore.element(container.ref)?.frame != nil
        case (_, nil): true
        case (_, let number?): InstanceState.Window.described(number, in: WindowCatalog(connection: connection))?.onScreen == true
        }
    }

    private func opener(along steps: [Locator.Step], at index: Int, by opening: NSAccessibility.Action?) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? {
        let control: Control? = handleStore.locators.firstIndex(of: Locator(steps: Array(steps[...index]))).flatMap { ref in handleStore.controls[ref]?.control }
        return switch (control, index + 1 < steps.count, opening) {
        case let (control?, false, action?): (control, action, true)
        case let (control?, true, _) where control.opens != nil || control.opensPopup == true || control.role == .comboBox: (control, .press, false)
        case let (control?, true, _) where steps[index + 1].role == .element(.menu): (control, .showMenu, false)
        case (_?, _, _), (nil, _, _): nil
        }
    }

    private func cancel(_ menu: Int?, clock: some Clock<Duration>) async throws(DomainError<AutomationReason>) -> Int? {
        let events = live.stream()
        return switch menu.flatMap({ menu in handleStore.element(menu).map { element in (menu, element, element.performAction(.cancel)) } }) {
        case nil: nil
        case let (menu, _, .success)?: try await next({ change in change[case: \.closed]?.container == menu ? menu : nil }, in: events, clock: clock)
        case let (_, element, answer)?: throw .init(answer, subject: "\(NSAccessibility.Action.cancel.rawValue) on \(element.diagnosticName)", process: instance.process.pid, call: .action)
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
        let row: (control: Control, container: Int)? = handleStore.controls[ref].flatMap { (held: (control: Control, container: Int)) -> (control: Control, container: Int)? in
            held.control.kind == .row ? held : held.control.parent.flatMap { (parent: Int) -> (control: Control, container: Int)? in handleStore.controls[parent] }
        }
        let listed: (index: Int, list: AXUIElement)? = row.flatMap { (row: (control: Control, container: Int)) -> (index: Int, list: AXUIElement)? in
            row.control.index.flatMap { (index: Int) -> (index: Int, list: AXUIElement)? in
                let list: AXUIElement? = handleStore.lists[row.control.ref].flatMap { list in handleStore.controls[list]?.control.role == .list ? nil : handleStore.element(list) }
                return list.map { (list: AXUIElement) -> (index: Int, list: AXUIElement) in (index, list) }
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
            case nil:
                try await Optional(resolve(ref)).flatMap { element in
                    element.frame.map { frame in (element.drawingWindow(using: WindowCatalog(connection: connection).allWindows(options: [.spaces])), frame) }
                }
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
