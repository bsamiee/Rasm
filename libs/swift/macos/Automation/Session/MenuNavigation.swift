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
internal import Tagged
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
        let menu: AXUIElement? = try await menu(of: resolve(ref))
        return switch menu {
        case let menu?:
            switch try await track(menu, openedBy: item) {
            case let tree?: tree
            case nil: throw stale(ref)
            }
        case nil: throw stale(ref)
        }
    }

    private func menu(of element: AXUIElement) async throws(AutomationError) -> AXUIElement? {
        let worker = try worker(for: element)
        let found: (menu: AXElementHandle?, children: [AXElementHandle]) = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await worker.access(element) { target throws(WindowServerError) in
                let batch = target.attributeBatch([.role, .children])
                let values = try batch.answer.answered(batch.values, process: target.process)
                let role = values?[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
                let children = (values?[.children]?.elements ?? []).map { id in batch.handles[id.rawValue] }
                return switch (role, children.count) {
                case (.menu?, _): (AXElementHandle(target), [])
                case (_, 1): (children[0].role == .menu ? AXElementHandle(children[0]) : nil, [])
                default: (nil, children.map(AXElementHandle.init))
                }
            }
        }
        switch (found.menu, found.children.isEmpty) {
        case (let menu?, _): return menu.element
        case (nil, true): return nil
        case (nil, false):
            let roles = await axWorkers.readAttributes(of: found.children.map(\.element), attributes: [.role])
            let menus = try zip(found.children, roles).map { handle, outcome throws(AutomationError) -> AXUIElement? in
                switch outcome {
                case .success(let read): read.values[.role]?.text == NSAccessibility.Role.menu.rawValue ? handle.element : nil
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
                case .failure(let failure): throw AutomationError(failure)
                }
            }
            return menus.lazy.compactMap(\.self).first
        }
    }

    func track(_ menu: AXUIElement, openedBy control: Control? = nil) async throws(AutomationError) -> InterfaceTree? {
        let root: AccessibilityElement? =
            switch await read(menu, requesting: .menu) {
            case .success(let element): element.role == .menu ? element : nil
            case .failure(let failure) where failure.reason.isAbsent: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        switch root {
        case nil: return nil
        case let root?:
            let records = root.window != nil && menu.isRemoteWebContent ? connection.windows() : []
            let windowID: CGWindowID?
            switch (root.window, records.isEmpty) {
            case (let number?, true): windowID = number
            case (_?, false):
                let worker = try worker(for: menu)
                windowID = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                    try await worker.access(menu) { target in target.drawingWindow(using: records) }
                }
            case (nil, _): windowID = nil
            }
            let row: InstanceState.Window? = windowID.flatMap { number in InstanceState.Window.described(number, in: connection) }.flatMap { row in
                row.onScreen && row.owner == instance.process.pid ? row : nil
            }
            switch row.map({ row in reconciliation.rows.contains { held in held.number == row.number } }) {
            case false?: refresh()
            case true?, nil: ()
            }
            let listing: Int? = handleStore.owners[root.id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
            let opener: (control: Control, container: Int)? = [control?.ref, listing, root.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }].firstNonNil { ref in
                ref.flatMap { ref in handleStore.controls[ref] }
            }
            let childStarts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)] =
                policy.menuWalkDepth > 0 ? root.elementChildren.map { child in (id: child, reach: .menu, depth: policy.menuWalkDepth - 1) } : []
            let walked = try await walk(childStarts, page: nil)
            reconciliation.walked[root.id] = .now
            let headed: AccessibilityElement =
                row.map { row in
                    AccessibilityElement(
                        id: root.id, values: root.merging([.position: .point(value: row.frame.origin), .size: .size(value: row.frame.size)]).values, actions: root.actions, window: row.number,
                        descriptions: root.descriptions, settable: root.settable, rows: root.rows)
                } ?? root
            let elements = walked.elements.merging([headed.id: headed]) { _, latest in latest }
            let tree = InterfaceTree(
                AccessibilitySnapshot(
                    elements: Array(elements.values), roots: [root.id], windows: windows(blocking: false), documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular,
                    focused: nil, truncated: walked.truncated, bars: [:], full: [root.id],
                    anchors: opener.map { entry in
                        [
                            root.id: AccessibilitySnapshot.Anchor(
                                locator: entry.control.opens.map { ref in handleStore.locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole)),
                                parent: entry.container, window: nil, title: entry.control.label?.text)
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
        let candidates = open.values.filter { held in held.kind == .menu && held.parent == nil }
        let frames = await menuFrames(for: candidates)
        let menus = candidates.filter { held in frames[held.ref]?.isEmpty == false }
        return try await Array(menus.async.map { menu in await Result { () async throws(AutomationError) in try await self.tracked(menu) } }).map { read throws(AutomationError) in try read.get() }
            .compactMap(\.self)
    }

    // --- [PRESENTATION]

    var hasTransientSurface: Bool {
        open.values.contains { container in
            container.kind != .menu && (container.window.map { number in InstanceState.Window.described(number, in: connection)?.onScreen == true } ?? true)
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
            let frontChanges = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in
                try connection.notifications(for: [.frontmostApplicationChanged])
            }
            let backWindow = InstanceState.Window.front(among: InstanceState.Window.listed(in: connection, of: back.process.pid), in: connection)
            let restored: Bool =
                switch ProcessSerial.of(back.process.pid).map({ target in Result { () throws(WindowServerError) in try target.bringForward(showing: backWindow) } }) {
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
                    switch try await Task.race(
                        { () async throws(AutomationError) -> Bool? in
                            try await self.next({ change in change[case: \.frontmost] == false ? true : nil }, in: activations, clock: clock)
                        },
                        until: { () async -> Result<Bool?, AutomationError>? in
                            var others = frontChanges.filter { event in
                                switch event {
                                case .frontmostApplicationChanged(let active): active != process
                                default: false
                                }
                            }.makeAsyncIterator()
                            return switch await Result(catching: { () async throws(WindowServerError) -> WindowServerEvent? in try await others.next(isolation: #isolation) }) {
                            case .success(.some): .success(true)
                            case .success(nil), .failure: nil
                            }
                        })
                    {
                    case .some: .restored(back: true)
                    case nil: .restored(back: try ProcessSerial.frontPID != process)
                    }
                }
            }
        }
    }

    nonisolated func presenting<Value>(
        _ refs: some Collection<Int> & Sendable, foreground: ForegroundConsent?, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, validating: Bool = false,
        retained: (Value) -> Bool = { _ in false }, clock: some Clock<Duration> & Sendable = SuspendingClock(), _ body: ([Container]) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        let process: pid_t = instance.process.pid
        let previous: RunningApplication? = try RunningApplication.front.flatMap { front in front.process.pid == process ? nil : front }
        let before: Set<CGWindowID>? = previous.map { _ in connection.transientWindows(of: process) }
        let (levels, reached) = await reach(refs, by: opening, keeping: keeping, validating: validating, foreground: foreground, clock: clock)
        let containers: [Container] = levels.compactMap(\.container)
        let menuTransient: Set<CGWindowID> = before != nil && !containers.contains(where: { container in container.kind != .menu }) ? connection.transientWindows(of: process) : []
        let value: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
            try reached.get()
            return try await body(containers)
        }
        let kept: Bool = value.is(\.success) && (levels.contains(where: \.keeping) || value[case: \.success].map(retained) == true)
        let opened: Int? = kept && levels.last?.container?.kind == .menu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let closed: Result<Int?, AutomationError> = await withTaskCancellationShield { await Result { () async throws(AutomationError) -> Int? in try await self.cancel(opened, clock: clock) } }
        let menuWindows: Set<CGWindowID> = Set(containers.filter { container in container.kind == .menu }.compactMap(\.window))
        let appeared: Bool = before.map { held in !connection.transientWindows(of: process).isSubset(of: held.union(menuTransient).union(menuWindows)) } ?? false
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
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, foreground: ForegroundConsent?, clock: some Clock<Duration> & Sendable
    ) async -> (levels: [Level], reached: Result<Void, AutomationError>) {
        await refs.async.flatMap { ref in await self.moves(toward: ref, by: opening).async }.reduce(([], .success(()))) { walked, move in
            switch walked.reached {
            case .success:
                switch await Result(catching: { () async throws(AutomationError) in
                    try await self.advance(move, by: opening, keeping: keeping, validating: validating, foreground: foreground, clock: clock)
                }) {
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
        let held: Container? =
            switch open[ref] {
            case let container?: await usable(container, frames: menuFrames(for: [container])) ? container : nil
            case nil: nil
            }
        return switch (held, handleStore.locator(ref)) {
        case (let held?, _): [.held(held)]
        case (nil, let locator?) where locator.steps.indices.contains(where: { index in opener(along: locator.steps, at: index, by: opening) != nil }):
            locator.steps.indices.map { index in .step(ref: ref, index: index) }
        case (nil, _): [.unreachable(stale(ref))]
        }
    }

    private func advance(
        _ move: Move, by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, foreground: ForegroundConsent?, clock: some Clock<Duration>
    ) async throws(AutomationError) -> [Level] {
        switch move {
        case .held(let held): return [Level(container: held, activation: nil, keeping: true)]
        case .unreachable(let failure): throw failure
        case .step(let ref, let index):
            let steps = handleStore.locators[ref].steps
            let matchedOpener = opener(along: steps, at: index, by: opening)
            let anchored = matchedOpener.map { opener in open.values.filter { held in held.anchored(under: opener.control) } } ?? []
            let frames = await menuFrames(for: anchored)
            return
                switch matchedOpener.map({ opener in
                    (opener, anchored.first { held in opener.terminal || validating ? drawn(held, frames: frames) : usable(held, frames: frames) })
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
                        seeking: steps.indices.contains(index + 2) ? Locator(steps: Array(steps[...(index + 2)])).stored : nil, foreground: foreground, clock: clock)
                ]
            }
        }
    }

    private func popUp(
        _ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, validating: Bool, seeking: Locator?, foreground: ForegroundConsent?, clock: some Clock<Duration>
    ) async throws(AutomationError) -> Level {
        let element: AXUIElement = try await resolve(control.ref)
        let barKind = bars.values.first { bar in control.locator.steps.starts(with: bar.locator.steps) }?.kind
        switch try await !validating && barKind == .menuBar && !terminal ? menu(of: element) : nil {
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
        let shown: AccessibilityElement = try await read(element).mapError(AutomationError.init).get()
        let action: NSAccessibility.Action = terminal ? requested : [requested, .showMenu, .press].first { candidate in shown.actions.contains(candidate) } ?? requested
        let process: pid_t = instance.process.pid
        let activating: Bool = try barKind == .menuBar ? ProcessSerial.frontPID != process : false
        let bypassHold = activating || barKind == .statusItem
        switch (activating, barKind == .statusItem, foreground) {
        case (true, _, let consent?): _ = try await activate(consent, clock: clock)
        case (true, _, nil): throw AutomationError(.foregroundRequired)
        case (false, true, let consent?): try await foregroundGrant.permit(process, consent)
        case (false, true, nil), (false, false, _): ()
        }
        let events = live.stream()
        let existingFrames = await menuFrames(for: open.values)
        let existing = Set(open.filter { _, held in drawn(held, frames: existingFrames) }.keys)
        let collapsed: Bool = shown.flag(.expanded) == false
        let standing: Set<Int>
        switch terminal {
        case false: standing = []
        case true:
            let shownNow = try await presented(by: control, collapsed: collapsed)
            let standingFrames = await menuFrames(for: shownNow)
            standing = Set(shownNow.filter { held in drawn(held, frames: standingFrames) }.map(\.ref))
        }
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
        let (readback, pressed): ([Container]?, Result<AXError, AutomationError>) =
            switch bypassHold
                ? nil : try await foregroundGrant.holding(excluding: { application in application.processIdentifier == process }, { () async throws(AutomationError) in try await pressAndWait() })
            {
            case nil: try await pressAndWait()
            case let hold?:
                switch (hold.released, hold.value) {
                case (let released?, _): throw released
                case (nil, .failure(let failure)): throw failure
                case (nil, .success(let held)): held
                }
            }
        let activation: ActivationState = try ProcessSerial.frontPID == process ? .foreground : .background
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
                case .success(let held): held
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent || failure.reason.isUnanswered: nil
                case .failure(let failure): throw AutomationError(failure)
                }
            case nil: nil
            }
        let children: [AccessibilityElement.ID] = shown?.elementChildren ?? []
        let related = OrderedSet(children + (shown?.values[.linkedUIElements]?.elements ?? []))
        let relatedElements = related.compactMap { id in handleStore.handles[id] }
        let relatedRoles = relatedElements.isEmpty ? [] : await axWorkers.readAttributes(of: relatedElements, attributes: [.role])
        let expandedPopover = collapsed && shown?.flag(.expanded) == true
        let menus: [AXUIElement] = zip(relatedElements, relatedRoles).compactMap { element, outcome in
            switch outcome[case: \.success]?.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)) {
            case .menu?: element
            case .popover? where expandedPopover: element
            default: nil
            }
        }
        try await menus.async.forEach { menu async throws(AutomationError) in _ = try await track(menu, openedBy: opener) }
        let presenting: Bool = bars.values.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let frames = await menuFrames(for: open.values)
        return open.values.filter { held in
            usable(held, frames: frames) && (held.anchored(under: opener) || handleStore.located[held.ref].map(related.contains) == true || (presenting && held.kind != .menu && held.parent == nil))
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

    private func menuFrames(for containers: some Collection<Container>) async -> [Int: CGRect] {
        let entries = containers.compactMap { container in container.kind == .menu ? handleStore.element(container.ref).map { element in (ref: container.ref, element: element) } : nil }
        let reads = entries.isEmpty ? [] : await axWorkers.readAttributes(of: entries.map(\.element), attributes: [.position, .size])
        return Dictionary(zip(entries, reads).compactMap { entry, read in read[case: \.success]?.values.frame.map { frame in (entry.ref, frame) } }) { first, _ in first }
    }

    private func usable(_ container: Container, frames: [Int: CGRect]) -> Bool {
        switch container.kind {
        case .menu: frames[container.ref] != nil
        case .window, .dialog, .panel, .sheet, .popover, .drawer, .prompt, .menuBar, .statusItem, .toolbar, .web:
            container.window.map { number in InstanceState.Window.described(number, in: connection)?.onScreen == true } ?? true
        }
    }

    private func drawn(_ container: Container, frames: [Int: CGRect]) -> Bool { container.kind == .menu ? frames[container.ref]?.isEmpty == false : usable(container, frames: frames) }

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
        switch menu.flatMap({ menu in handleStore.element(menu).map { element in (menu, element) } }) {
        case nil: return nil
        case (let menu, let element)?:
            return switch try await press(element, action: .cancel) {
            case .success: try await next({ change in change[case: \.closed]?.container == menu ? menu : nil }, in: events, clock: clock)
            case let answer: throw .init(answer, process: instance.process, call: .action)
            }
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
        let reached: AXUIElement?
        switch (locator, handleStore.located[ref], handleStore.element(ref), listed, opening) {
        case (nil, _, _, _, _): throw stale(ref)
        case (_?, _, let element?, _, _): reached = element
        case (_?, _?, nil, (let index, let list)?, _):
            let worker = try worker(for: list)
            let scrolled: AXError? = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                try await worker.access(list) { target throws(WindowServerError) in
                    let page: (answer: AXError, elements: [AXUIElement]) = target.elements(.rows, in: index..<(index + 1))
                    return try page.answer.answered(page.elements, process: target.process)?.first?.performAction(.scrollToVisibleAction)
                }
            }
            switch scrolled {
            case .success, nil: reached = try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
            case let answer?: throw list.failure(answer)
            }
        case (_?, _?, nil, nil, _): reached = try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
        case (_?, nil, nil, _, false): throw stale(ref)
        case (_?, nil, nil, _, true):
            switch await reach([ref], by: nil, keeping: false, validating: false, foreground: nil, clock: SuspendingClock()).reached {
            case .failure(let failure) where !failure.reason.is(\.notOpen): throw failure
            case .success, .failure: reached = handleStore.element(ref)
            }
        }
        return switch reached {
        case let element?: element
        case nil: throw stale(ref)
        }
    }

    func frame(of ref: Int) async throws(AutomationError) -> (window: CGWindowID?, frame: CGRect) {
        let placed: (window: CGWindowID?, frame: CGRect)?
        switch handleStore.drawn[ref] {
        case let drawn?: placed = (drawn.window, drawn.frame)
        case nil:
            let element = try await resolve(ref)
            let worker = try worker(for: element)
            let records = connection.windows()
            placed = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                try await worker.access(element) { target in target.frame.map { frame in (target.drawingWindow(using: records), frame) } }
            }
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
