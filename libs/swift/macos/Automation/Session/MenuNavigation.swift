internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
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
        case unreachable(AutomationError)
    }

    // --- [MENUS]

    func level(of ref: Int) async throws(AutomationError) -> InterfaceTree {
        let item: Control? = handleStore.controls[ref]?.control
        let menu: AXUIElement? = try await resolve(ref).elements(.children).first { child in child.role == .menu }
        return switch try menu.flatMap({ menu throws(AutomationError) in try track(menu, openedBy: item) }) {
        case let tree?: tree
        case nil: throw stale(ref)
        }
    }

    func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(AutomationError) -> InterfaceTree? {
        let head = read(menu)
        let root: AccessibilityElement? = try menu.answered(head.answer, head.element).flatMap { (element: AccessibilityElement) -> AccessibilityElement? in element.role == .menu ? element : nil }
        return try root.map { root throws(AutomationError) -> InterfaceTree in
            let row: InstanceState.Window? = menu.drawingWindow(using: connection.windows()).flatMap { number in InstanceState.Window.described(number, in: connection) }.flatMap { row in
                row.onScreen && row.owner == instance.process.pid ? row : nil
            }
            let listing: Int? = handleStore.owners[root.id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
            let opener: (control: Control, container: Int)? = [control?.ref, listing, root.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }].firstNonNil { ref in
                ref.flatMap { ref in handleStore.controls[ref] }
            }
            let (elements, truncated) = try walk([(id: root.id, reach: .menu, depth: policy.menuWalkDepth)], page: nil)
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
                    documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular, focused: nil, truncated: truncated, bars: [:], full: [root.id],
                    anchors: opener.map { entry in
                        [
                            root.id: (
                                locator: entry.control.opens.map { ref in handleStore.locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole)),
                                parent: entry.container, window: nil, title: entry.control.label?.text
                            )
                        ]
                    } ?? [:]), sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            _ = try tree.containers.map { container throws(AutomationError) in
                let held: Container? = open.updateValue(container, forKey: container.ref)
                openedBy[container.ref] = opener
                switch !container.closed && (held?.closed ?? true) ? container : nil {
                case let container?: emit(InstanceEvent.Change(opened: container, active: instance.isActive))
                case nil: ()
                }
                try observe(container)
            }
            return tree
        }
    }

    func tracked(_ menu: Container) throws(AutomationError) -> InterfaceTree? {
        try handleStore.element(menu.ref).flatMap { element throws(AutomationError) in try track(element, openedBy: openedBy[menu.ref]?.control) }
    }

    func drawnMenus() throws(AutomationError) -> [InterfaceTree] {
        try open.values.filter { held in held.kind == .menu && held.parent == nil && drawn(held) }.map { menu throws(AutomationError) in try tracked(menu) }.compactMap(\.self)
    }

    // --- [PRESENTATION]

    nonisolated func presenting<Value>(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, clock: some Clock<Duration> & Sendable = SuspendingClock(),
        _ body: ([Container]) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        let process: pid_t = instance.process.pid
        let front: RunningApplication? = try RunningApplication.front
        let presentedWindows = { [connection] () -> Set<CGWindowID> in
            Set(InstanceState.Window.listed(in: connection, of: process) { row in row.onScreen && row.layer < CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number))
        }
        let before: Set<CGWindowID>? = front.flatMap { front in front.process.pid == process ? nil : presentedWindows() }
        let (levels, reached) = await reach(refs, by: opening, keeping: keeping, clock: clock)
        let containers: [Container] = levels.compactMap(\.container)
        let value: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
            try reached.get()
            return try await body(containers)
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let appeared: Bool = before.map { held in !presentedWindows().isSubset(of: held) } ?? false
        let standing: Bool = kept || appeared || containers.contains { container in container.kind != .menu }
        let opened: Int? = kept && levels.last?.container?.kind == .menu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let back: RunningApplication? = front.flatMap { front in standing || front.process.pid == process ? nil : front }
        let closed: Result<Int?, AutomationError> = await withTaskCancellationShield { await Result { () async throws(AutomationError) -> Int? in try await self.cancel(opened, clock: clock) } }
        let restoring: Result<ActivationState?, AutomationError> = await withTaskCancellationShield {
            await Result { () async throws(AutomationError) -> ActivationState? in
                let receding: RunningApplication? = try back.flatMap { back throws(AutomationError) in
                    try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess) == process ? back : nil
                }
                let activations: AsyncStream<Message>? =
                    switch receding {
                    case .some: await self.messages()
                    case nil: nil
                    }
                return switch (receding, activations, receding.flatMap { back in back.application.activate() ? back : nil }) {
                case (nil, _, _), (_, nil, _): nil
                case (_?, _?, nil): .restored(back: false)
                case (_?, let activations?, _?):
                    try await self.next({ change in change[case: \.frontmost] == false ? ActivationState.restored(back: true) : nil }, in: activations, clock: clock) ?? .restored(back: false)
                }
            }
        }
        let presented: Value = try value.mapError { failure in AutomationError.joined([failure, restoring[case: \.failure], closed[case: \.failure]]) ?? failure }.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let fronted: pid_t? = try front.flatMap { front in front.process.pid == process ? nil : front }.flatMap { _ throws(AutomationError) in
            try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess)
        }
        let raised: Bool = standing && fronted == process
        let holding: AutomationError? = raised && appeared ? AutomationError(.frontKept(front?.localizedName)) : nil
        let stated: ActivationState? = raised || shown.contains(.foreground) ? .foreground : shown.first
        return (presented, restoring[case: \.success].flatMap(\.self) ?? stated, AutomationError.joined([restoring[case: \.failure], closed[case: \.failure], holding]))
    }

    private nonisolated func reach(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action?, keeping: Bool, clock: some Clock<Duration> & Sendable
    ) async -> (levels: [Level], reached: Result<Void, AutomationError>) {
        await refs.async.flatMap { ref in await self.moves(toward: ref, by: opening).async }.reduce(([], .success(()))) { walked, move in
            switch walked.reached {
            case .success:
                switch await Result(catching: { () async throws(AutomationError) in try await self.advance(move, by: opening, keeping: keeping, clock: clock) }) {
                case .success(let levels): (walked.levels + levels, .success(()))
                case .failure(let failure): (walked.levels, .failure(failure))
                }
            case .failure: walked
            }
        }
    }

    private func moves(toward ref: Int, by opening: NSAccessibility.Action?) -> [Move] {
        switch (open[ref].flatMap { held in usable(held) ? held : nil }, handleStore.locator(ref)) {
        case (let held?, _): [.held(held)]
        case (nil, let locator?) where locator.steps.indices.contains(where: { index in opener(along: locator.steps, at: index, by: opening) != nil }):
            locator.steps.indices.map { index in .step(ref: ref, index: index) }
        case (nil, _): [.unreachable(stale(ref))]
        }
    }

    private func advance(_ move: Move, by opening: NSAccessibility.Action?, keeping: Bool, clock: some Clock<Duration>) async throws(AutomationError) -> [Level] {
        switch move {
        case .held(let held): [Level(container: held, activation: nil, keeping: true)]
        case .unreachable(let failure): throw failure
        case .step(let ref, let index):
            switch opener(along: handleStore.locators[ref].steps, at: index, by: opening).map({ opener in
                (opener, open.values.first { held in held.anchored(under: opener.control) && (opener.terminal ? drawn(held) : usable(held)) })
            }) {
            case nil: []
            case (let opener, let standing?)? where opener.terminal:
                switch try await cancel(standing.ref, clock: clock) {
                case .some: []
                case nil: throw AutomationError(.unansweredMayHaveRun)
                }
            case (_, let standing?)?: [Level(container: standing, activation: nil, keeping: false)]
            case (let opener, nil)?: [try await popUp(opener.control, by: opener.action, terminal: opener.terminal, keeping: keeping, clock: clock)]
            }
        }
    }

    private func popUp(_ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, clock: some Clock<Duration>) async throws(AutomationError) -> Level {
        let element: AXUIElement = try await resolve(control.ref)
        let barred: Bool = bars.values.contains { bar in bar.kind == .menuBar && control.locator.steps.starts(with: bar.locator.steps) }
        let unopened: Container? = try (barred && !terminal && !instance.isActive ? element.elements(.children).first(where: { child in child.role == .menu }) : nil).flatMap { menu throws(AutomationError) in
            try track(menu, openedBy: control)?.containers.first
        }
        switch unopened {
        case let container?: return Level(container: container, activation: nil, keeping: false)
        case nil: ()
        }
        let shown: AccessibilityElement =
            switch read(element) {
            case (.success, let shown): shown
            case (let answer, _): throw element.failure(answer)
            }
        let action: NSAccessibility.Action = terminal ? requested : [requested, .showMenu, .press].first { candidate in shown.actions.contains(candidate) } ?? requested
        let process: pid_t = instance.process.pid
        let activating: RunningApplication? = try (barred && !instance.isActive ? instance : nil)
            .flatMap { application throws(AutomationError) in try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess) == process ? nil : application }
        switch activating {
        case let application?: _ = application.application.activate()
        case nil: ()
        }
        let events = live.stream()
        let existing = Set(open.filter { _, held in drawn(held) }.keys)
        let collapsed: Bool = shown.flag(.expanded) == false
        let standing: Set<Int> = try terminal ? Set(presented(by: control, collapsed: collapsed).filter { held in drawn(held) }.map(\.ref)) : []
        let (replies, reply) = AsyncStream<Result<AXError, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let excluding: @Sendable (NSRunningApplication) -> Bool = { application in application.processIdentifier == process }
        let hold = try await foregroundGrant.holding(excluding: excluding) { () async throws(AutomationError) -> ([Container]?, Result<AXError, AutomationError>) in
            async let pressed = { () async -> Result<AXError, AutomationError> in
                let answer = await Result { () async throws(AutomationError) -> AXError in try await self.press(element, action: action) }
                reply.yield(answer)
                reply.finish()
                return answer
            }()
            let readback: [Container]? = try await Task.withTimeout(self.policy.messagingTimeout, clock: clock) { () async throws(AutomationError) -> [Container] in
                let wakes = chain(
                    [Result<AXError, AutomationError>?.none].async,
                    merge(events.filter { message in message.is(\.state) }.map { _ in Result<AXError, AutomationError>?.none }, replies.map(Optional.some)))
                let settled: Result<[Container], AutomationError>? = await wakes.compactMap { wake async -> Result<[Container], AutomationError>? in
                    switch (await Result(catching: { () async throws(AutomationError) in try await self.changed(by: control, from: standing, after: existing, collapsed: collapsed) }), wake) {
                    case (.success(let now?), _): .success(now)
                    case (.failure(let failure), _), (.success(nil), .failure(let failure)): .failure(failure)
                    case (.success(nil), .success(let code)) where code != .success && code != .cannotComplete: .failure(AutomationError(code, process: self.instance.process, call: .action))
                    case (.success(nil), .success), (.success(nil), nil): nil
                    }
                }.first { _ in true }
                return try (settled ?? .failure(AutomationError(.unanswered))).get()
            }
            return await (readback, pressed)
        }
        let (readback, pressed) =
            switch (hold.released, hold.value) {
            case (let released?, _): throw released
            case (nil, .failure(let failure)): throw failure
            case (nil, .success(let held)): held
            }
        let activation: ActivationState = instance.isActive ? .foreground : .background
        let reached: [Container]? =
            switch readback {
            case let now?: now
            case nil: try changed(by: control, from: standing, after: existing, collapsed: collapsed)
            }
        let container: Container? =
            switch reached {
            case let now?: now.first
            case nil:
                throw try pressed.map { answer in
                    switch answer {
                    case .success, .cannotComplete: AutomationError(.unansweredMayHaveRun)
                    case let refused: AutomationError(refused, process: instance.process, call: .action)
                    }
                }.get()
            }
        return Level(container: container, activation: activation, keeping: keeping && terminal && container != nil)
    }

    private func presented(by opener: Control, collapsed: Bool) throws(AutomationError) -> [Container] {
        let shown: AccessibilityElement? =
            switch handleStore.element(opener.ref).map({ element in (element, read(element)) }) {
            case (let element, (.apiDisabled, _))?: throw element.failure(.apiDisabled)
            case (_, (.success, let held))?: held
            case .some, nil: nil
            }
        let children: [AccessibilityElement.ID] = shown?.elementChildren ?? []
        let related = OrderedSet(children + (shown?.values[.linkedUIElements]?.elements ?? []))
        let menus = related.compactMap { id in handleStore.handles[id] }.filter { element in element.role == .menu || (collapsed && shown?.flag(.expanded) == true && element.role == .popover) }
        _ = try menus.map { menu throws(AutomationError) in try track(menu, openedBy: opener) }
        let presenting: Bool = bars.values.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        return open.values.filter { held in
            usable(held) && (held.anchored(under: opener) || handleStore.located[held.ref].map(related.contains) == true || (presenting && held.kind != .menu && held.parent == nil))
        }
    }

    private func changed(by opener: Control, from standing: Set<Int>, after existing: Set<Int>, collapsed: Bool) throws(AutomationError) -> [Container]? {
        let shown = try presented(by: opener, collapsed: collapsed)
        let ready = shown.filter { held in !existing.contains(held.ref) }
        return switch (ready.count, standing.isSubset(of: shown.map(\.ref))) {
        case (0, true): nil
        case (0, false), (1, _): ready
        default: throw .init(.refused)
        }
    }

    private func usable(_ container: Container) -> Bool {
        switch container.kind {
        case .menu: handleStore.element(container.ref)?.frame != nil
        case .window, .dialog, .panel, .sheet, .popover, .drawer, .prompt, .menuBar, .statusItem, .toolbar, .web:
            container.window.map { number in InstanceState.Window.described(number, in: connection)?.onScreen == true } ?? true
        }
    }

    private func drawn(_ container: Container) -> Bool { container.kind == .menu ? handleStore.element(container.ref)?.frame?.isEmpty == false : usable(container) }

    private func opener(along steps: [Locator.Step], at index: Int, by opening: NSAccessibility.Action?) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? {
        let next: Locator.Step.Role? = steps.dropFirst(index + 1).first?.role
        return handleStore.locators.firstIndex(of: Locator(steps: Array(steps[...index]))).flatMap { ref in handleStore.controls[ref]?.control }.flatMap {
            (control: Control) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? in
            switch (next, opening, control.opens, control.opensPopup, control.role) {
            case (nil, let action?, _, _, _): (control, action, true)
            case (_?, _, _?, _, _), (_?, _, nil, true?, _), (_?, _, nil, _, .comboBox): (control, .press, false)
            case (.element(.menu), _, nil, _, _): (control, .showMenu, false)
            case (nil, nil, _, _, _), (_?, _, nil, _, _): nil
            }
        }
    }

    private func cancel(_ menu: Int?, clock: some Clock<Duration>) async throws(AutomationError) -> Int? {
        let events = messages()
        return switch menu.flatMap({ menu in handleStore.element(menu).map { element in (menu, element, element.performAction(.cancel)) } }) {
        case nil: nil
        case (let menu, _, .success)?: try await next({ change in change[case: \.closed]?.container == menu ? menu : nil }, in: events, clock: clock)
        case (_, _, let answer)?: throw .init(answer, process: instance.process, call: .action)
        }
    }

    // --- [REFERENCES]

    func resolve(_ ref: Int) async throws(AutomationError) -> AXUIElement {
        switch ref {
        case ..<0: try element(ElementReference(session: referenceScope, slot: ~ref))
        default: try await resolveLocator(ref)
        }
    }

    private func resolveLocator(_ ref: Int) async throws(AutomationError) -> AXUIElement {
        let locator: Locator? = handleStore.locator(ref)
        let scope: InterfaceTree.ReadScope =
            switch locator.map({ locator in (locator, open.values.last { container in locator.steps.starts(with: container.locator.steps) }) }) {
            case (_, let container?)?: .container(ref: container.ref)
            case (let locator, nil)? where bars.values.contains(where: { bar in locator.steps.starts(with: bar.locator.steps) }): .menus
            case (_, nil)?, nil: .application
            }
        let row: Control? = handleStore.controls[ref].flatMap { (held: (control: Control, container: Int)) -> Control? in
            held.control.kind == .row ? held.control : held.control.parent.flatMap { (parent: Int) -> Control? in handleStore.controls[parent]?.control }
        }
        let listed: (index: Int, list: AXUIElement)? = row.flatMap { (row: Control) -> (index: Int, list: AXUIElement)? in
            row.index.flatMap { (index: Int) -> (index: Int, list: AXUIElement)? in
                handleStore.lists[row.ref].flatMap { (list: Int) -> AXUIElement? in handleStore.controls[list]?.control.role == .list ? nil : handleStore.element(list) }.map { list in (index, list) }
            }
        }
        let reached: AXUIElement? =
            switch (locator, handleStore.located[ref], handleStore.element(ref), listed) {
            case (nil, _, _, _): throw stale(ref)
            case (_?, _, let element?, _): element
            case (_?, _?, nil, (let index, let list)?):
                switch try list.elements(.rows, in: index..<(index + 1)).first?.performAction(.scrollToVisibleAction) {
                case .success, nil: try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
                case let answer?: throw list.failure(answer)
                }
            case (_?, _?, nil, nil): try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
            case (_?, nil, nil, _):
                switch await reach([ref], by: nil, keeping: false, clock: SuspendingClock()).reached {
                case .failure(let failure) where !failure.reason.is(\.notOpen): throw failure
                case .success, .failure: handleStore.element(ref)
                }
            }
        return switch reached {
        case let element?: element
        case nil: throw stale(ref)
        }
    }

    func frame(of ref: Int) async throws(AutomationError) -> (window: CGWindowID?, frame: CGRect) {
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

    func stale(_ ref: Int) -> AutomationError {
        let steps: [Locator.Step] = handleStore.locator(ref)?.steps ?? []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        return AutomationError(.notOpen(nearest: reached.map { container in NearestContainer(kind: container.kind, title: container.title) }))
    }
}

extension Container { fileprivate func anchored(under control: Control) -> Bool { kind == .menu && locator.steps.dropLast().elementsEqual(control.locator.steps) } }
