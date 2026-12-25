internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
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
            switch try await track([(menu: menu, opener: item)]) {
            case let tree?: tree
            case nil: throw stale(ref)
            }
        case nil: throw stale(ref)
        }
    }

    private func menu(of element: AXUIElement) async throws(AutomationError) -> AXUIElement? {
        let worker = try worker(for: element)
        let read = try await AutomationError.catching { try await worker.access(element) { target throws(WindowServerError) in try target.attributes([.role, .children]).answered() } }
        let children = read.values.role == .menu ? [] : read.elements(.children)
        let roles = await accessibility.attributes([.role], of: children)
        let menus = try zip(children, roles).map { child, outcome throws(AutomationError) -> AXUIElement? in try outcome.available(as: AutomationError.init)?.values.role == .menu ? child : nil }
        return read.values.role == .menu ? element : menus.lazy.compactMap(\.self).first
    }

    func track(_ menus: [(menu: AXUIElement, opener: Control?)]) async throws(AutomationError) -> InterfaceTree? {
        let reads = await readBatch(menus.map { entry in (element: entry.menu, request: AccessibilityElement.Request.menu) })
        let shown: [(root: AccessibilityElement, menu: AXUIElement, control: Control?)] = try zip(menus, reads).map {
            entry, read throws(AutomationError) -> (root: AccessibilityElement, menu: AXUIElement, control: Control?)? in
            try read.available(as: AutomationError.init).flatMap { root in root.role == .menu ? (root: root, menu: entry.menu, control: entry.opener) : nil }
        }.compactMap(\.self)
        switch shown.isEmpty {
        case true: return nil
        case false:
            let rows = try await rows(drawing: shown.map { entry in (root: entry.root, menu: entry.menu) })
            _ = Set(rows.values.map(\.number)).isSubset(of: reconciliation.rows.map(\.number)) ? nil : refresh()
            let openers: [AccessibilityElement.ID: (control: Control, container: Int)] = Dictionary(
                shown.compactMap { entry -> (AccessibilityElement.ID, (control: Control, container: Int))? in
                    let listing: Int? = handleStore.owners[entry.root.id].flatMap { ref in handleStore.locators.firstIndex(of: Locator(steps: Array(handleStore.locators[ref].steps.dropLast()))) }
                    let parent: Int? = entry.root.values[.parent]?.element.flatMap { parent in handleStore.owners[parent] }
                    return [entry.control?.ref, listing, parent].firstNonNil { ref in ref.flatMap { ref in handleStore.controls[ref] } }.map { opener in (entry.root.id, opener) }
                }
            ) { first, _ in first }
            let depth: Int = policy.menuWalkDepth - 1
            let starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)] = depth < 0 ? [] : shown.flatMap(\.root.elementChildren).map { child in (id: child, reach: .menu, depth: depth) }
            let walked = try await walk(starts, page: nil, trees: shown.count)
            let headed: [AccessibilityElement] = shown.map(\.root).map { (root: AccessibilityElement) -> AccessibilityElement in
                rows[root.id].map { row in
                    AccessibilityElement(
                        id: root.id, values: root.merging([.position: .point(value: row.frame.origin), .size: .size(value: row.frame.size)]).values, actions: root.actions, window: row.number,
                        descriptions: root.descriptions, settable: root.settable, rows: root.rows)
                } ?? root
            }
            reconciliation.walked.merge(headed.map { root in (root.id, ContinuousClock.now) }) { _, latest in latest }
            let anchors: [AccessibilityElement.ID: AccessibilitySnapshot.Anchor] = openers.mapValues { opener in
                AccessibilitySnapshot.Anchor(
                    locator: opener.control.opens.map { ref in handleStore.locators[ref] } ?? opener.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole)),
                    parent: opener.container, window: nil, title: opener.control.label?.text)
            }
            let elements = walked.elements.merging(headed.map { root in (root.id, root) }) { _, latest in latest }
            let tree = InterfaceTree(
                AccessibilitySnapshot(
                    elements: Array(elements.values), roots: headed.map(\.id), windows: windows(blocking: false), documents: Array(openCommandDocuments),
                    regular: instance.activationPolicy == .regular, focused: nil, truncated: walked.truncated, bars: [:], full: Set(headed.map(\.id)), anchors: anchors), sequence: sequence,
                windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            let parents: [Int: Int] = Dictionary(tree.containers.compactMap { container in container.parent.map { parent in (container.ref, parent) } }) { first, _ in first }
            _ = try tree.containers.map { container throws(AutomationError) in
                let held: Container? = open.updateValue(container, forKey: container.ref)
                openedBy[container.ref] = Swift.sequence(first: container.ref) { ref in parents[ref] }.prefix(tree.containers.count).firstNonNil { ref in
                    tree.located[ref].flatMap { root in openers[root] }
                }
                switch !container.closed && (held?.closed ?? true) {
                case true: emit(InstanceEvent.Change(opened: container, active: instance.isActive))
                case false: ()
                }
                try observe(container)
            }
            return tree
        }
    }

    private func rows(drawing menus: [(root: AccessibilityElement, menu: AXUIElement)]) async throws(AutomationError) -> [AccessibilityElement.ID: InstanceState.Window] {
        let remote = menus.filter { entry in entry.root.window != nil && entry.menu.isRemoteWebContent }
        let records: IdentifiedArrayOf<WindowRecord> = remote.isEmpty ? [] : connection.windows()
        let answers = await accessibility.access(records.isEmpty ? [] : remote.map(\.menu)) { target throws(WindowServerError) -> CGWindowID? in target.drawingWindow(using: records) }
        let drawing: [(AccessibilityElement.ID, CGWindowID?)] = try zip(remote, answers).map { entry, answer throws(AutomationError) -> (AccessibilityElement.ID, CGWindowID?) in
            try (entry.root.id, answer.mapError(AutomationError.init).get())
        }
        let numbers: [AccessibilityElement.ID: CGWindowID?] = Dictionary(drawing) { first, _ in first }
        return Dictionary(
            menus.compactMap { entry -> (AccessibilityElement.ID, InstanceState.Window)? in
                let number: CGWindowID? = numbers[entry.root.id] ?? entry.root.window
                let row: InstanceState.Window? = number.flatMap { number in InstanceState.Window.described(number, in: connection) }
                return row.flatMap { row in row.onScreen && row.owner == instance.process.pid ? (entry.root.id, row) : nil }
            }
        ) { first, _ in first }
    }

    func tracked(_ menus: some Collection<Container>) async throws(AutomationError) -> InterfaceTree? {
        try await track(menus.compactMap { menu in handleStore.element(menu.ref).map { element in (menu: element, opener: openedBy[menu.ref]?.control) } })
    }

    func drawnMenus() async throws(AutomationError) -> InterfaceTree? {
        let candidates = open.values.filter { held in held.kind == .menu && held.parent == nil }
        let frames = await menuFrames(for: candidates)
        return try await tracked(candidates.filter { held in frames[held.ref]?.isEmpty == false })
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
        switch try ProcessSerial.frontPID {
        case process:
            activation.active = true
            let activations = messages()
            let frontChanges = try AutomationError.catching { try connection.notifications(for: [.frontmostApplicationChanged]) }
            let backWindow = InstanceState.Window.front(among: InstanceState.Window.listed(in: connection, of: back.process.pid), in: connection)
            let restored: Bool =
                switch ProcessSerial.of(back.process.pid).map({ target in Result { () throws(WindowServerError) in try target.bringForward(showing: backWindow) } }) {
                case .success?: true
                case .failure?, nil: back.application.activate()
                }
            updates.continuation.yield()
            return switch restored {
            case false: .restored(back: false)
            case true:
                switch try ProcessSerial.frontPID != process ? ActivationState.restored(back: true) : nil {
                case let restored?: restored
                case nil:
                    switch try await Task.race(
                        { () async throws(AutomationError) -> Bool? in try await self.next({ message in message.signal?.frontmost == false ? true : nil }, in: activations, clock: clock) },
                        against: { () async -> Result<Bool?, AutomationError>? in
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
        default: return nil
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
                switch (standing, previous) {
                case (false, let back?): try await self.restoreFront(to: back, clock: clock)
                default: nil
                }
            }
        }
        let presented: Value = try value.mapError { failure in failure.adding([restoring[case: \.failure], closed[case: \.failure]]) }.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let raised: Bool = try standing && previous != nil ? ProcessSerial.frontPID == process : false
        let holding: AutomationError? = raised && appeared && !kept ? AutomationError.frontKept(previous?.localizedName) : nil
        let stated: ActivationState? = raised || shown.contains(.foreground) ? .foreground : shown.first
        return (presented, restoring[case: \.success].flatMap(\.self) ?? stated, AutomationError([restoring[case: \.failure], closed[case: \.failure], holding]))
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
            return switch matchedOpener.map({ opener in (opener, anchored.first { held in opener.terminal || validating ? drawn(held, frames: frames) : usable(held, frames: frames) }) }) {
            case nil: []
            case (let opener, let standing?)? where opener.terminal:
                switch try await cancel(standing.ref, clock: clock) {
                case .some: []
                case nil: throw AutomationError.unansweredMayHaveRun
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
            switch try await track([(menu: menu, opener: control)])?.containers.first {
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
        case (true, _, nil): throw AutomationError.foregroundRequired
        case (false, true, let consent?): try await foregroundGrant.permit(process, consent)
        case (false, true, nil), (false, false, _): ()
        }
        let events = live.stream()
        let existingFrames = await menuFrames(for: open.values)
        let existing = Set(open.filter { _, held in drawn(held, frames: existingFrames) }.keys)
        let collapsed: Bool = shown.flag(.expanded) == false
        let shownNow: (containers: [Container], frames: [Int: CGRect]) = try await terminal ? presented(by: control, collapsed: collapsed) : ([], [:])
        let standing = Set(shownNow.containers.filter { held in drawn(held, frames: shownNow.frames) }.map(\.ref))
        let (replies, reply) = AsyncStream<Result<AXError, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        func pressAndWait() async throws(AutomationError) -> ([Container]?, Result<AXError, AutomationError>) {
            async let pressed = { () async -> Result<AXError, AutomationError> in
                let answer = await Result { () async throws(AutomationError) -> AXError in try await self.press(element, action: action) }
                reply.yield(answer)
                reply.finish()
                return answer
            }()
            let readback: [Container]? = try await Task.withDeadline(in: self.policy.messagingTimeout, clock: clock) { () async throws(AutomationError) -> [Container] in
                let wakes = chain(
                    [Result<AXError, AutomationError>?.none].async,
                    merge(events.filter { message in message.state != nil || message.observation != nil }.map { _ in Result<AXError, AutomationError>?.none }, replies.map(Optional.some)))
                let settled: Result<[Container], AutomationError>? = await wakes.compactMap { wake async -> Result<[Container], AutomationError>? in
                    switch (await Result(catching: { () async throws(AutomationError) in try await self.changed(by: control, from: standing, after: existing, collapsed: collapsed) }), wake) {
                    case (.success(let now?), _): .success(now)
                    case (.failure(let failure), _), (.success(nil), .failure(let failure)): .failure(failure)
                    case (.success(nil), .success(let code)) where code != .success && code != .cannotComplete: .failure(AutomationError(code, process: self.instance.process, call: .action))
                    case (.success(nil), .success), (.success(nil), nil): nil
                    }
                }.first { _ in true }
                return try (settled ?? .failure(AutomationError.unanswered)).get()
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
                    case .success, .cannotComplete: AutomationError.unansweredMayHaveRun
                    case let refused: AutomationError(refused, process: instance.process, call: .action)
                    }
                }.get()
            }
        return Level(container: container, activation: activation, keeping: keeping && terminal && container != nil)
    }

    private func presented(by opener: Control, collapsed: Bool) async throws(AutomationError) -> (containers: [Container], frames: [Int: CGRect]) {
        let shown: AccessibilityElement? =
            switch handleStore.element(opener.ref) {
            case let element?:
                switch await read(element) {
                case .success(let held): held
                case .failure(let failure) where failure == .notOpen || failure.isAbsent || failure.isUnanswered: nil
                case .failure(let failure): throw AutomationError(failure)
                }
            case nil: nil
            }
        let children: [AccessibilityElement.ID] = shown?.elementChildren ?? []
        let related = OrderedSet(children + (shown?.values[.linkedUIElements]?.elements ?? []))
        let relatedElements = related.compactMap { id in handleStore.handles[id] }
        let relatedRoles = await accessibility.attributes([.role], of: relatedElements)
        let expandedPopover = collapsed && shown?.flag(.expanded) == true
        let menus: [AXUIElement] = zip(relatedElements, relatedRoles).compactMap { element, outcome in
            switch outcome[case: \.success]?.values.role {
            case .menu?: element
            case .popover? where expandedPopover: element
            default: nil
            }
        }
        _ = try await track(menus.map { menu in (menu: menu, opener: opener) })
        let presenting: Bool = bars.values.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let frames = await menuFrames(for: open.values)
        return (
            open.values.filter { held in
                usable(held, frames: frames)
                    && (held.anchored(under: opener) || handleStore.located[held.ref].map(related.contains) == true || (presenting && held.kind != .menu && held.parent == nil))
            }, frames
        )
    }

    private func changed(by opener: Control, from standing: Set<Int>, after existing: Set<Int>, collapsed: Bool) async throws(AutomationError) -> [Container]? {
        let shown = try await presented(by: opener, collapsed: collapsed).containers
        let ready = shown.filter { held in !existing.contains(held.ref) }
        return switch (ready.count, standing.isSubset(of: shown.map(\.ref))) {
        case (0, true): nil
        case (0, false), (1, _): ready
        default: throw .refused
        }
    }

    private func menuFrames(for containers: some Collection<Container>) async -> [Int: CGRect] {
        let entries = containers.compactMap { container in container.kind == .menu ? handleStore.element(container.ref).map { element in (ref: container.ref, element: element) } : nil }
        let reads = await accessibility.attributes([.position, .size], of: entries.map(\.element))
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
            case .success: try await next({ message in message.event?.change.closed?.container == menu ? menu : nil }, in: events, clock: clock)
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
            let scrolled: AXError? = try await AutomationError.catching {
                try await worker.access(list) { target throws(WindowServerError) in try target.WindowServer::elements(.rows, in: index..<(index + 1)).first?.performAction(.scrollToVisibleAction) }
            }
            switch scrolled {
            case .success, nil: reached = try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
            case let answer?: throw AutomationError(answer, process: list.process, call: .action)
            }
        case (_?, _?, nil, nil, _): reached = try await interface(scope).located[ref].flatMap { id in handleStore.handles[id] }
        case (_?, nil, nil, _, false): throw stale(ref)
        case (_?, nil, nil, _, true):
            switch await reach([ref], by: nil, keeping: false, validating: false, foreground: nil, clock: SuspendingClock()).reached {
            case .failure(let failure) where !failure.is(\.notOpen): throw failure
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
            placed = try await AutomationError.catching { try await worker.access(element) { target in target.frame.map { frame in (target.drawingWindow(using: records), frame) } } }
        }
        return switch placed {
        case let placed?: placed
        case nil: throw stale(ref)
        }
    }

    func stale(_ ref: Int) -> AutomationError {
        let steps: [Locator.Step] = handleStore.locator(ref)?.steps ?? []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        return AutomationError.notOpen(nearest: reached.map { container in NearestContainer(kind: container.kind, title: container.title) })
    }
}

extension Container { fileprivate func anchored(under control: Control) -> Bool { kind == .menu && locator.steps.dropLast().elementsEqual(control.locator.steps) } }
