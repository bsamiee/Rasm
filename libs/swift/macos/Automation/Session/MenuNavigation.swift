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
        return switch menu {
        case let menu?:
            switch try await track(menu, openedBy: item) {
            case let tree?: tree
            case nil: throw stale(ref)
            }
        case nil: throw stale(ref)
        }
    }

    func track(_ menu: AXUIElement, openedBy control: Control? = nil) async throws(AutomationError) -> InterfaceTree? {
        let head = await read(menu, requesting: .menu)
        let root: AccessibilityElement? = try menu.answered(head.answer, head.element).flatMap { (element: AccessibilityElement) -> AccessibilityElement? in element.role == .menu ? element : nil }
        switch root {
        case nil: return nil
        case let root?:
            let row: InstanceState.Window? = menu.drawingWindow(using: connection.windows()).flatMap { number in InstanceState.Window.described(number, in: connection) }.flatMap { row in
                row.onScreen && row.owner == instance.process.pid ? row : nil
            }
            let listing: Int? = handleStore.owners[root.id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
            let opener: (control: Control, container: Int)? = [control?.ref, listing, root.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }].firstNonNil { ref in
                ref.flatMap { ref in handleStore.controls[ref] }
            }
            let (elements, truncated) = try await walk([(id: root.id, reach: .menu, depth: policy.menuWalkDepth)], page: nil)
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

    func tracked(_ menu: Container) async throws(AutomationError) -> InterfaceTree? {
        switch handleStore.element(menu.ref) {
        case let element?: try await track(element, openedBy: openedBy[menu.ref]?.control)
        case nil: nil
        }
    }

    func drawnMenus() async throws(AutomationError) -> [InterfaceTree] {
        let menus = open.values.filter { held in held.kind == .menu && held.parent == nil && drawn(held) }
        return try await Array(menus.async.map { menu in await Result { () async throws(AutomationError) in try await self.tracked(menu) } }).map { read throws(AutomationError) in try read.get() }
            .compactMap(\.self)
    }

    // --- [PRESENTATION]

    var hasTransientSurface: Bool {
        open.values.contains { container in
            container.kind != .menu && usable(container)
                && (container.kind == .popover || container.window.flatMap { number in connection.window(id: number, reading: [])?.isTransientSurface } == true)
        }
    }

    func restoreFront(to back: RunningApplication, clock: some Clock<Duration>) async throws(AutomationError) -> ActivationState? {
        let process = instance.process.pid
        switch try ProcessSerial.frontPID == process ? back : nil {
        case nil: return nil
        case let back?:
            activation.active = true
            let activations = messages()
            let backWindow = InstanceState.Window.listed(in: connection, of: back.process.pid).first { row in
                row.onScreen && row.kind != .menu && connection.window(id: row.number, reading: [])?.isTransientSurface != true
            }?.number
            let restored: Bool =
                switch ProcessSerial.of(back.process.pid).map({ target in
                    Result { () throws(WindowServerError) in
                        switch backWindow {
                        case let windowID?: try target.focusKeyWindow(windowID)
                        case nil: try target.setFront()
                        }
                    }
                }) {
                case .success?: true
                case .failure?, nil: back.application.activate()
                }
            switch restored ? activations : nil {
            case nil: return .restored(back: false)
            case let activations?:
                updates.continuation.yield()
                return switch try ProcessSerial.frontPID != process ? ActivationState.restored(back: true) : nil {
                case let restored?: restored
                case nil:
                    switch try await next({ change in change[case: \.frontmost] == false ? true : nil }, in: activations, clock: clock) {
                    case .some: .restored(back: true)
                    case nil: .restored(back: try ProcessSerial.frontPID != process)
                    }
                }
            }
        }
    }

    nonisolated func presenting<Value>(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, validating: Bool = false, retained: (Value) -> Bool = { _ in false },
        clock: some Clock<Duration> & Sendable = SuspendingClock(), _ body: ([Container]) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        let process: pid_t = instance.process.pid
        let previous: RunningApplication? = try RunningApplication.front.flatMap { front in front.process.pid == process ? nil : front }
        let presentedTransientWindows = { [connection] () -> Set<CGWindowID> in
            Set(
                connection.windows(reading: []).filter { record in
                    record.ownerPID == process && record.isVisible && record.isTransientSurface && record.level != CGWindowLevelForKey(.mainMenuWindow) && !record.tags.contains(.mergesWithMenuBar)
                }.map(\.id))
        }
        let before: Set<CGWindowID>? = previous.map { _ in presentedTransientWindows() }
        let (levels, reached) = await reach(refs, by: opening, keeping: keeping, validating: validating, clock: clock)
        let containers: [Container] = levels.compactMap(\.container)
        let menuTransient: Set<CGWindowID> = before != nil && !containers.contains(where: { container in container.kind != .menu }) ? presentedTransientWindows() : []
        let value: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
            try reached.get()
            return try await body(containers)
        }
        let kept: Bool = value.is(\.success) && (levels.contains(where: \.keeping) || value[case: \.success].map(retained) == true)
        let opened: Int? = kept && levels.last?.container?.kind == .menu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let closed: Result<Int?, AutomationError> = await withTaskCancellationShield { await Result { () async throws(AutomationError) -> Int? in try await self.cancel(opened, clock: clock) } }
        let menuWindows: Set<CGWindowID> = Set(containers.filter { container in container.kind == .menu }.compactMap(\.window))
        let appeared: Bool = before.map { held in !presentedTransientWindows().isSubset(of: held.union(menuTransient).union(menuWindows)) } ?? false
        let transientOpen: Bool = await hasTransientSurface
        let standing: Bool = kept || appeared || transientOpen || containers.contains { container in container.kind != .menu }
        let restoring: Result<ActivationState?, AutomationError> = await withTaskCancellationShield {
            await Result { () async throws(AutomationError) -> ActivationState? in
                switch standing ? nil : previous {
                case let back?: try await self.restoreFront(to: back, clock: clock)
                case nil: nil
                }
            }
        }
        let presented: Value = try value.mapError { failure in AutomationError.joined([failure, restoring[case: \.failure], closed[case: \.failure]]) ?? failure }.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let raised: Bool = try standing && previous != nil ? ProcessSerial.frontPID == process : false
        let holding: AutomationError? = raised && appeared && !kept ? AutomationError(.frontKept(previous?.localizedName)) : nil
        let stated: ActivationState? = raised || shown.contains(.foreground) ? .foreground : shown.first
        return (presented, restoring[case: \.success].flatMap(\.self) ?? stated, AutomationError.joined([restoring[case: \.failure], closed[case: \.failure], holding]))
    }

    private nonisolated func reach(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, clock: some Clock<Duration> & Sendable
    ) async -> (levels: [Level], reached: Result<Void, AutomationError>) {
        await refs.async.flatMap { ref in await self.moves(toward: ref, by: opening).async }.reduce(([], .success(()))) { walked, move in
            switch walked.reached {
            case .success:
                switch await Result(catching: { () async throws(AutomationError) in try await self.advance(move, by: opening, keeping: keeping, validating: validating, clock: clock) }) {
                case .success(let levels): (walked.levels + levels, .success(()))
                case .failure(let failure): (walked.levels, .failure(failure))
                }
            case .failure: walked
            }
        }
    }

    private func moves(toward ref: Int, by opening: NSAccessibility.Action?) async -> [Move] {
        switch (bars.isEmpty, handleStore.locator(ref)?.steps.first?.role) {
        case (true, .element(.menuBar)):
            switch await Result(catching: { () async throws(AutomationError) in _ = try await self.interface(.menus) }) {
            case .success: ()
            case .failure(let failure): return [.unreachable(failure)]
            }
        default: ()
        }
        return switch (open[ref].flatMap { held in usable(held) ? held : nil }, handleStore.locator(ref)) {
        case (let held?, _): [.held(held)]
        case (nil, let locator?) where locator.steps.indices.contains(where: { index in opener(along: locator.steps, at: index, by: opening) != nil }):
            locator.steps.indices.map { index in .step(ref: ref, index: index) }
        case (nil, _): [.unreachable(stale(ref))]
        }
    }

    private func advance(_ move: Move, by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, clock: some Clock<Duration>) async throws(AutomationError) -> [Level] {
        switch move {
        case .held(let held): return [Level(container: held, activation: nil, keeping: true)]
        case .unreachable(let failure): throw failure
        case .step(let ref, let index):
            let steps = handleStore.locators[ref].steps
            return
                switch opener(along: steps, at: index, by: opening).map({ opener in
                    (opener, open.values.first { held in held.anchored(under: opener.control) && (opener.terminal || validating ? drawn(held) : usable(held)) })
                })
            {
            case nil: []
            case (let opener, let standing?)? where opener.terminal:
                switch try await cancel(standing.ref, clock: clock) {
                case .some: []
                case nil: throw AutomationError(.unansweredMayHaveRun)
                }
            case (_, let standing?)?: [Level(container: standing, activation: nil, keeping: false)]
            case (let opener, nil)?:
                [
                    try await popUp(
                        opener.control, by: opener.action, terminal: opener.terminal, keeping: keeping, validating: validating,
                        seeking: steps.indices.contains(index + 2) ? Locator(steps: Array(steps[...(index + 2)])).stored : nil, clock: clock)
                ]
            }
        }
    }

    private func popUp(
        _ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, validating: Bool, seeking: Locator?, clock: some Clock<Duration>
    ) async throws(AutomationError) -> Level {
        let element: AXUIElement = try await resolve(control.ref)
        let barKind = bars.values.first { bar in control.locator.steps.starts(with: bar.locator.steps) }?.kind
        switch try !validating && barKind == .menuBar && !terminal ? element.elements(.children).first(where: { child in child.role == .menu }) : nil {
        case let menu?:
            switch try await track(menu, openedBy: control)?.containers.first {
            case let container?
            where seeking.map({ target in
                handleStore.locators.firstIndex(of: target).flatMap { ref in handleStore.located[ref] != nil && handleStore.controls[ref]?.control.enabled != false ? ref : nil } != nil
            }) ?? !container.controls.isEmpty: return Level(container: container, activation: nil, keeping: false)
            case .some, nil: ()
            }
        case nil: ()
        }
        let shown: AccessibilityElement =
            switch await read(element) {
            case (.success, let shown): shown
            case (let answer, _): throw element.failure(answer)
            }
        let action: NSAccessibility.Action = terminal ? requested : [requested, .showMenu, .press].first { candidate in shown.actions.contains(candidate) } ?? requested
        let process: pid_t = instance.process.pid
        let activating: Bool = try barKind == .menuBar ? ProcessSerial.frontPID != process : false
        let bypassHold = activating || barKind == .statusItem
        switch (activating, barKind == .statusItem) {
        case (true, _): _ = try await activate(clock: clock)
        case (false, true): try await foregroundGrant.permit(process)
        case (false, false): ()
        }
        let events = live.stream()
        let existing = Set(open.filter { _, held in drawn(held) }.keys)
        let collapsed: Bool = shown.flag(.expanded) == false
        let standing: Set<Int> = try await terminal ? Set(presented(by: control, collapsed: collapsed).filter { held in drawn(held) }.map(\.ref)) : []
        let (replies, reply) = AsyncStream<Result<AXError, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        func pressAndWait() async throws(AutomationError) -> ([Container]?, Result<AXError, AutomationError>) {
            async let pressed = { () async -> Result<AXError, AutomationError> in
                let answer = await Result { () async throws(AutomationError) -> AXError in try await self.press(element, action: action) }
                reply.yield(answer)
                reply.finish()
                return answer
            }()
            let readback: [Container]? = try await Task.withTimeout(self.policy.messagingTimeout, clock: clock) { () async throws(AutomationError) -> [Container] in
                let wakes = chain(
                    [Result<AXError, AutomationError>?.none].async,
                    merge(events.filter { message in message.is(\.state) || message.is(\.observation) }.map { _ in Result<AXError, AutomationError>?.none }, replies.map(Optional.some)))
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
        let (readback, pressed): ([Container]?, Result<AXError, AutomationError>)
        switch bypassHold
            ? nil : try await foregroundGrant.holding(excluding: { application in application.processIdentifier == process }, { () async throws(AutomationError) in try await pressAndWait() })
        {
        case nil: (readback, pressed) = try await pressAndWait()
        case let hold?:
            (readback, pressed) =
                switch (hold.released, hold.value) {
                case (let released?, _): throw released
                case (nil, .failure(let failure)): throw failure
                case (nil, .success(let held)): held
                }
        }
        let activation: ActivationState = ProcessSerial.currentFrontPID == process ? .foreground : .background
        let reached: [Container]? =
            switch readback {
            case let now?: now
            case nil: try await changed(by: control, from: standing, after: existing, collapsed: collapsed)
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

    private func presented(by opener: Control, collapsed: Bool) async throws(AutomationError) -> [Container] {
        let shown: AccessibilityElement? =
            switch handleStore.element(opener.ref) {
            case let element?:
                switch await read(element) {
                case (.apiDisabled, _): throw element.failure(.apiDisabled)
                case (.success, let held): held
                case (_, _): nil
                }
            case nil: nil
            }
        let children: [AccessibilityElement.ID] = shown?.elementChildren ?? []
        let related = OrderedSet(children + (shown?.values[.linkedUIElements]?.elements ?? []))
        let menus = related.compactMap { id in handleStore.handles[id] }.filter { element in element.role == .menu || (collapsed && shown?.flag(.expanded) == true && element.role == .popover) }
        try await menus.async.forEach { menu async throws(AutomationError) in _ = try await track(menu, openedBy: opener) }
        let presenting: Bool = bars.values.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        return open.values.filter { held in
            usable(held) && (held.anchored(under: opener) || handleStore.located[held.ref].map(related.contains) == true || (presenting && held.kind != .menu && held.parent == nil))
        }
    }

    private func changed(by opener: Control, from standing: Set<Int>, after existing: Set<Int>, collapsed: Bool) async throws(AutomationError) -> [Container]? {
        let shown = try await presented(by: opener, collapsed: collapsed)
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

    func resolve(_ ref: Int, opening: Bool = true) async throws(AutomationError) -> AXUIElement {
        switch ref {
        case ..<0: try element(ElementReference(session: referenceScope, slot: ~ref))
        default: try await resolveLocator(ref, opening: opening)
        }
    }

    private func resolveLocator(_ ref: Int, opening: Bool) async throws(AutomationError) -> AXUIElement {
        let locator: Locator? = handleStore.locator(ref)
        switch (bars.isEmpty, handleStore.element(ref), locator?.steps.first?.role) {
        case (true, nil, .element(.menuBar)): _ = try await interface(.menus)
        default: ()
        }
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
            switch (locator, handleStore.located[ref], handleStore.element(ref), listed, opening) {
            case (nil, _, _, _, _): throw stale(ref)
            case (_?, _, let element?, _, _): element
            case (_?, _?, nil, (let index, let list)?, _):
                switch try list.elements(.rows, in: index..<(index + 1)).first?.performAction(.scrollToVisibleAction) {
                case .success, nil: try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
                case let answer?: throw list.failure(answer)
                }
            case (_?, _?, nil, nil, _): try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
            case (_?, nil, nil, _, false): throw stale(ref)
            case (_?, nil, nil, _, true):
                switch await reach([ref], by: nil, keeping: false, validating: false, clock: SuspendingClock()).reached {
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
