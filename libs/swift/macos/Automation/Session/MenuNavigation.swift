internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    private struct MenuLevel: Sendable {
        let container: Container?
        let activation: ActivationState?
        let keeping: Bool
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {

    // --- [MENUS]

    func level(of ref: Int) async throws(AutomationError) -> InterfaceTree {
        let root = try await resolveTarget(.control(ref)).bound(to: accessibility)
        let reached = try await menu(of: root).map { [($0, elementReferences.controls[ref]?.control)] } ?? []
        return switch try await track(reached) {
        case let tree?: tree
        case nil: throw stale(ref)
        }
    }

    private func menu(of root: Element) async throws(AutomationError) -> AXUIElement? {
        do throws(AccessibilityError) {
            let (role, shown) = try await root.observations(\.role, \.shownMenu)
            switch try role.get() {
            case .menu: return root.element
            default:
                return switch try shown.available() {
                case let menu?: menu.element
                case nil: try await root.firstChild(withRole: .menu, budget: min(policy.walkBudget, Int.max - 1) + 1)?.element
                }
            }
        } catch where error.cause == .notOpen { return nil } catch where error.cause.is(\.incomplete) || error.isAbsent { throw .unanswered } catch { throw AutomationError(error) }
    }

    func menus(of elements: [AXUIElement]) async throws(AutomationError) -> [AXUIElement?] {
        let budget = policy.walkBudget
        let roots = try await accessibility.access(elements) { root throws(AccessibilityError) -> (menu: AXUIElement?, children: [AXUIElement], truncated: Bool) in
            let head = try root.attributes([.role, .shownMenu], required: [.role]).answered()
            switch try head.value(.role)?.text.map(NSAccessibility.Role.init(rawValue:)) {
            case .menu?: return (root, [], false)
            case nil: throw .unanswered
            default:
                switch try head.element(.shownMenu) {
                case let shown?: return (shown, [], false)
                case nil:
                    let children = try root.elements(.children, limit: budget)
                    return (nil, children.elements, children.truncated)
                }
            }
        }.map { outcome throws(AutomationError) in try outcome.available(as: AutomationError.init) }
        let candidates = OrderedSet(roots.lazy.compactMap { $0?.children }.joined().uniqued().prefix(budget))
        let roles = try await menuRoles(of: candidates)
        return try roots.map { root throws(AutomationError) -> AXUIElement? in
            let children = root?.children ?? []
            switch root?.menu ?? children.first(where: { roles[$0] == .success(.menu) }) {
            case let menu?: return menu
            case nil:
                return switch children.firstNonNil({ roles[$0]?[case: \.failure] }) {
                case let error? where error.isAbsent: throw .unanswered
                case let error?: throw AutomationError(error)
                case nil where root?.truncated == true || children.contains(where: { roles[$0] == nil }): throw .unanswered
                case nil: nil
                }
            }
        }
    }

    private func menuRoles(of elements: OrderedSet<AXUIElement>) async throws(AutomationError) -> [AXUIElement: Result<NSAccessibility.Role, AccessibilityError>] {
        let targets = elements.map { element in Result { () throws(AccessibilityError) in try accessibility.element(element) } }
        let roles = await targets.concurrentMap(maxConcurrent: max(1, accessibility.policy.maxConcurrentRequests)) { target in
            await Result { () async throws(AccessibilityError) in try await target.get().role() }
        }
        try AutomationError.checkCancellation()
        return Dictionary(uniqueKeysWithValues: zip(elements, roles))
    }

    func track(_ menus: [(menu: AXUIElement, opener: Control?)]) async throws(AutomationError) -> InterfaceTree? {
        switch menus.isEmpty {
        case true: return nil
        case false: break
        }
        let menus = Array(menus.uniqued(on: \.menu))
        let asked = ContinuousClock.now
        let reads = await readBatch(menus.map { entry in (element: entry.menu, request: ElementSnapshotRequest.menu) })
        try requireOpen()
        let shown: [(root: ElementSnapshot<ElementID>, menu: AXUIElement, control: Control?)] = try zip(menus, reads).map {
            entry, read throws(AutomationError) -> (root: ElementSnapshot<ElementID>, menu: AXUIElement, control: Control?)? in
            switch try read.available(as: AutomationError.init) {
            case let root? where root.role == .menu || root.role == .popover: (root, entry.menu, entry.opener)
            case let root? where root.role == nil: throw .unanswered
            default: nil
            }
        }.compactMap(\.self)
        return switch shown.isEmpty {
        case true: nil
        case false: try await tree(of: shown, asked: asked)
        }
    }

    private func tree(of shown: [(root: ElementSnapshot<ElementID>, menu: AXUIElement, control: Control?)], asked: ContinuousClock.Instant) async throws(AutomationError) -> InterfaceTree {
        let rows = try await rows(drawing: shown.map { entry in (root: entry.root, menu: entry.menu) })
        switch Set(rows.values.map(\.number)).isSubset(of: reconciliation.rows.map(\.number)) {
        case true: break
        case false: refresh()
        }
        let owners = elementReferences.referencesByElement()
        let locators = elementReferences.locators
        let controls = elementReferences.controls
        let entries: [(ElementID, (control: Control, container: Int))] = shown.compactMap { entry in
            let listing = owners[entry.root.id].flatMap { ref in locators.firstIndex(of: Locator(steps: Array(locators[ref].steps.dropLast()))) }
            let parent = entry.root.values[.parent]?.element.flatMap { owners[$0] }
            let opener = [entry.control?.ref, listing, parent].firstNonNil { ref in ref.flatMap { controls[$0] } }
            return opener.map { (entry.root.id, $0) }
        }
        let openers = Dictionary(entries) { first, _ in first }
        let depth: Int = policy.menuWalkDepth - 1
        let starts: [(id: ElementID, reach: Reach, depth: Int)] = shown.filter { _ in depth >= 0 }.flatMap(\.root.elementChildren).map { child in (id: child, reach: .menu, depth: depth) }
        let walked = try await walk(starts, page: nil, trees: shown.count)
        let headed = shown.map { entry in
            let root = entry.root
            return rows[root.id].map { row in
                let placed = root.merging([.position: .point(value: row.frame.origin), .size: .size(value: row.frame.size)])
                var metadata = placed.metadata
                metadata.window = .success(row.number)
                return ElementSnapshot(id: root.id, observations: placed.observations, metadata: metadata, referenceFailures: placed.referenceFailures)
            } ?? root
        }
        let roots = headed.map(\.id)
        reconciliation.walked.merge(roots.map { ($0, asked) }, uniquingKeysWith: max)
        let anchors: [ElementID: AccessibilitySnapshot.Anchor] = openers.mapValues { opener in
            AccessibilitySnapshot.Anchor(
                locator: opener.control.opens.map { ref in elementReferences.locators[ref] } ?? opener.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole)),
                parent: opener.container, window: nil, title: opener.control.label?.text)
        }
        let full = Set(roots)
        let elements = headed + walked.elements.values.filter { !full.contains($0.id) }.sorted { first, second in first.id.rawValue < second.id.rawValue }
        let tree = InterfaceTree(
            AccessibilitySnapshot(
                elements: elements, roots: roots, windows: windows(blocking: false), documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular, focused: nil,
                truncated: walked.truncated, bars: [:], full: full, anchors: anchors), sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
        try requireOpen(since: asked)
        let accepted = tree.containers.filter { !$0.truncated }
        let scopes = Set(accepted.map(\.ref))
        let changed = accepted.filter { differs($0, in: tree) }
        locate(tree, replacing: scopes)
        let parents: [Int: Int] = Dictionary(tree.containers.compactMap { container in container.parent.map { parent in (container.ref, parent) } }) { first, _ in first }
        sequence += changed.count
        try AutomationError.catching {
            try changed.forEach { container in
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
        }
        return published(tree, accepting: scopes)
    }

    private func rows(drawing menus: [(root: ElementSnapshot<ElementID>, menu: AXUIElement)]) async throws(AutomationError) -> [ElementID: InstanceState.Window] {
        let remote = menus.filter { entry in entry.root.window != nil && entry.menu.hasRemoteAccessibilityProvider }
        let records: IdentifiedArrayOf<WindowRecord> =
            switch remote.isEmpty {
            case true: []
            case false: try AutomationError.catching { try connection.windows() }
            }
        let targets = remote.filter { _ in !records.isEmpty }
        let answers = await accessibility.access(targets.map(\.menu)) { target throws(AccessibilityError) -> CGWindowID? in target.drawingWindow(using: records) }
        let drawing = try answers.map { answer throws(AutomationError) in try answer.mapError(AutomationError.init).get() }
        let numbers = Dictionary(zip(targets.map(\.root.id), drawing)) { first, _ in first }
        return Dictionary(
            menus.compactMap { entry -> (ElementID, InstanceState.Window)? in
                let number: CGWindowID? = numbers[entry.root.id] ?? entry.root.window
                let row: InstanceState.Window? = number.flatMap { number in InstanceState.Window.described(number, in: connection) }
                return switch row {
                case let row? where row.onScreen && row.owner == instance.process.pid: (entry.root.id, row)
                default: nil
                }
            }
        ) { first, _ in first }
    }

    func tracked(_ menus: some Collection<Container>) async throws(AutomationError) -> InterfaceTree? {
        try await track(menus.compactMap { menu in elementReferences.element(menu.ref).map { element in (menu: element, opener: openedBy[menu.ref]?.control) } })
    }

    func drawnMenus() async throws(AutomationError) -> InterfaceTree? {
        let candidates = open.values.filter { held in held.kind == .menu && held.parent == nil }
        let frames = try await menuFrames(for: candidates)
        return try await tracked(candidates.filter { held in frames[held.ref]?.isFiniteNonEmpty == true })
    }

    // --- [PRESENTATION]

    var hasTransientSurface: Bool {
        open.values.contains { container in
            switch (container.kind, container.window) {
            case (.menu, _): false
            case (let kind, nil): kind == .popover
            case (let kind, let number?): InstanceState.Window.described(number, in: connection).map { $0.onScreen && (kind == .popover || $0.isTransientSurface) } == true
            }
        }
    }

    func restoreFront(to back: RunningApplication, clock: some Clock<Duration>) async throws(AutomationError) -> ActivationState? {
        let process = instance.process.pid
        func front() throws(AutomationError) -> pid_t? {
            let active = try ProcessSerial.frontPID
            try requireOpen()
            return switch (instance.isAlive, back.isAlive) {
            case (true, true): active
            default: throw .system(.noSuchProcess)
            }
        }
        switch try front() {
        case process?:
            activation.active = true
            let signals = try activationMessages(frontmost: false)
            let backWindow = try InstanceState.Window.front(among: InstanceState.Window.listed(in: connection, of: back.process.pid))
            let target = ProcessSerial.of(back.process.pid)
            let delivery: Result<Void, WindowServerError>? =
                switch try front() {
                case process?: target.map { serial in Result { () throws(WindowServerError) in try serial.bringForward(showing: backWindow) } }
                default: nil
                }
            let restored: Bool? =
                switch delivery {
                case .success?: true
                case _ where try front() == process: back.application.activate()
                default: nil
                }
            updates.continuation.yield()
            switch (try front(), restored) {
            case (_, nil): return nil
            case (process?, true?):
                _ = try await next({ $0.signal?.frontmost }, in: signals, clock: clock)
                return .restored(back: try front() == back.process.pid)
            case (let active, _): return .restored(back: active == back.process.pid)
            }
        default: return nil
        }
    }

    nonisolated func presenting<Value>(
        _ refs: some Collection<Int> & Sendable, foreground: ForegroundConsent?, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, validating: Bool = false,
        retained: (Value) -> Bool = { _ in false }, clock: some Clock<Duration> & Sendable = SuspendingClock(), _ body: ([Container]) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        let process: pid_t = instance.process.pid
        let previous: RunningApplication? =
            switch try await RunningApplication.front {
            case let front? where front.process.pid != process: front
            default: nil
            }
        let before: Set<CGWindowID>? = previous.map { _ in connection.transientWindows(of: process) }
        let (levels, reached) = await reach(refs, by: opening, keeping: keeping, validating: validating, foreground: foreground, clock: clock)
        let containers: [Container] = levels.compactMap(\.container)
        let menuTransient: Set<CGWindowID> =
            switch before {
            case .some where containers.allSatisfy({ $0.kind == .menu }): connection.transientWindows(of: process)
            default: []
            }
        let value: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
            try reached.get()
            return try await body(containers)
        }
        let kept = value[case: \.success].map { levels.contains(where: \.keeping) || retained($0) } ?? false
        let opened: Int? =
            switch (kept, levels.last?.container?.kind) {
            case (true, .menu?): nil
            default: levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
            }
        let closeFailure: AutomationError? = await withTaskCancellationShield {
            do throws(AutomationError) {
                try await self.cancel(opened, clock: clock)
                return nil
            } catch { return error }
        }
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
        let failures = [restoring[case: \.failure], closeFailure]
        let presented = try value.mapError { $0.adding(failures) }.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let foreground: Result<Bool, AutomationError> =
            switch (standing, previous) {
            case (true, .some): Result { () throws(AutomationError) in try ProcessSerial.frontPID == process }
            default: .success(false)
            }
        let raised = foreground[case: \.success] == true
        let holding: AutomationError? =
            switch (raised, appeared, kept) {
            case (true, true, false): .frontKept(previous?.localizedName)
            default: nil
            }
        let activation: ActivationState? =
            switch restoring[case: \.success].flatMap(\.self) {
            case let restored?: restored
            case nil where raised || shown.contains(.foreground): .foreground
            case nil: shown.first
            }
        return (presented, activation, AutomationError(failures + [foreground[case: \.failure], holding]))
    }

    private nonisolated func reach(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, foreground: ForegroundConsent?, clock: some Clock<Duration> & Sendable
    ) async -> (levels: [MenuLevel], reached: Result<Void, AutomationError>) {
        let start: (levels: [MenuLevel], reached: Result<Void, AutomationError>) = ([], .success(()))
        let path = await refs.async.reduce(start) { path, ref in
            switch path.reached {
            case .failure: path
            case .success: await self.follow(ref, from: path.levels, by: opening, keeping: keeping, validating: validating, foreground: foreground, clock: clock)
            }
        }
        return (path.levels, path.reached.flatMap { Result(catching: AutomationError.checkCancellation) })
    }

    private func follow(
        _ ref: Int, from levels: [MenuLevel], by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, foreground: ForegroundConsent?, clock: some Clock<Duration>
    ) async -> (levels: [MenuLevel], reached: Result<Void, AutomationError>) {
        do throws(AutomationError) {
            let steps = elementReferences.locator(ref)?.steps ?? []
            switch (bars.isEmpty, steps.first?.role) {
            case (true, .element(.menuBar)): _ = try await interface(.menus)
            default: ()
            }
            let first = steps.indices.first { opener(along: steps, at: $0, by: opening) != nil }
            switch (open[ref], first) {
            case (let held?, _) where try await usable(held, frames: menuFrames(for: [held]), requiringVisible: validating):
                return (levels + [MenuLevel(container: held, activation: nil, keeping: true)], .success(()))
            case (_, nil): throw stale(ref)
            case (_, let first?):
                let start = (levels: levels, reached: Result<Void, AutomationError>.success(()))
                return await steps.indices[first...].async.reduce(start) { @Sendable walked, index in
                    switch walked.reached {
                    case .failure: return walked
                    case .success:
                        let step = await Result { () async throws(AutomationError) in
                            try await self.advance(along: steps, at: index, by: opening, keeping: keeping, validating: validating, foreground: foreground, clock: clock)
                        }
                        return switch step {
                        case .success(let levels): (walked.levels + levels, .success(()))
                        case .failure(let error): (walked.levels, .failure(error))
                        }
                    }
                }
            }
        } catch { return (levels, .failure(error)) }
    }

    private func advance(
        along steps: [Locator.Step], at index: Int, by opening: NSAccessibility.Action?, keeping: Bool, validating: Bool, foreground: ForegroundConsent?, clock: some Clock<Duration>
    ) async throws(AutomationError) -> [MenuLevel] {
        switch opener(along: steps, at: index, by: opening) {
        case nil: return []
        case let opener?:
            let anchored = open.values.filter { $0.anchored(under: opener.control) }
            let frames = try await menuFrames(for: anchored)
            switch anchored.first(where: { usable($0, frames: frames, requiringVisible: opener.terminal || validating) }) {
            case let standing? where opener.terminal:
                try await cancel(standing.ref, clock: clock)
                return []
            case let standing?: return [MenuLevel(container: standing, activation: nil, keeping: false)]
            case nil:
                let seeking: Locator? =
                    switch steps.indices.contains(index + 2) {
                    case true: Locator(steps: Array(steps[...(index + 2)])).stored
                    case false: nil
                    }
                return [try await popUp(opener.control, by: opener.action, terminal: opener.terminal, keeping: keeping, validating: validating, seeking: seeking, foreground: foreground, clock: clock)]
            }
        }
    }

    private func popUp(
        _ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, validating: Bool, seeking: Locator?, foreground: ForegroundConsent?, clock: some Clock<Duration>
    ) async throws(AutomationError) -> MenuLevel {
        let target = try await resolveTarget(.control(control.ref)).bound(to: accessibility)
        let barKind = bars.values.first { bar in control.locator.steps.starts(with: bar.locator.steps) }?.kind
        let existingMenu: AXUIElement? =
            switch (validating, barKind, terminal) {
            case (false, .menuBar?, false): try await menu(of: target)
            default: nil
            }
        switch try await track(existingMenu.map { [($0, control)] } ?? [])?.containers.first {
        case let container?
        where seeking.map({ locator in
            elementReferences.locators.firstIndex(of: locator).map { elementReferences.located[$0] != nil && elementReferences.controls[$0]?.control.enabled != false } == true
        }) ?? !container.controls.isEmpty: return MenuLevel(container: container, activation: nil, keeping: false)
        default: ()
        }
        let details: ElementSnapshotRequest.Details =
            switch terminal {
            case true: []
            case false: .actions
            }
        let request = ElementSnapshotRequest(attributes: [.expanded], details: details)
        let shown = try await AutomationError.catching { try await target.snapshot(request) }
        let actions = try shown.metadata.actions?.available(as: AutomationError.init) ?? []
        let action = [requested, .showMenu, .press].first(where: actions.contains) ?? requested
        let expanded = try AutomationError.catching { try shown.observations.first?.observation.value(process: target.process?.pid) }
        let collapsed = expanded?.flag == false
        let process: pid_t = instance.process.pid
        let activating: Bool =
            switch barKind {
            case .menuBar?: try ProcessSerial.frontPID != process
            default: false
            }
        let bypassHold = activating || barKind == .statusItem
        switch (activating, barKind == .statusItem, foreground) {
        case (true, _, let consent?): _ = try await activate(consent, clock: clock)
        case (true, _, nil): throw AutomationError.foregroundRequired
        case (false, true, let consent?): try await foregroundGrant.permit(process, consent)
        case (false, true, nil), (false, false, _): ()
        }
        let events = live.stream()
        let visible = try await presented(by: control, collapsed: collapsed)
        let existing = Set(visible.surfaces.map(\.ref))
        let standing = Set(visible.containers.map(\.ref))
        func pressAndWait() async throws(AutomationError) -> [Container]? {
            try requireOpen()
            let (replies, reply) = AsyncStream<Result<Void, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
            async let pressed = { () async -> Result<Void, AutomationError> in
                let answer = await Result { () async throws(AutomationError) in try await self.press(target, action: action) }
                reply.yield(answer)
                reply.finish()
                return answer
            }()
            let readback: [Container]? = try await Task.withDeadline(in: self.policy.messagingTimeout, clock: clock) { () async throws(AutomationError) -> [Container] in
                let changes = events.compactMap { message -> Result<Void, AutomationError>? in
                    switch message {
                    case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                    case .state(.exited): .failure(.system(.noSuchProcess))
                    case .observation, .state: .success(())
                    case .event, .signal: nil
                    }
                }
                let wakes = chain([Result<Void, AutomationError>.success(())].async, merge(changes, replies))
                let settled = await wakes.compactMap { wake async -> Result<[Container], AutomationError>? in
                    switch wake {
                    case .failure(let failure) where failure != .unansweredMayHaveRun: return .failure(failure)
                    default:
                        do throws(AutomationError) { return try await self.changed(by: control, from: standing, after: existing, collapsed: collapsed).map(Result.success) } catch
                            where error.isUnanswered
                        { return nil } catch { return .failure(error) }
                    }
                }.first { _ in true }
                return switch settled {
                case let outcome?: try outcome.get()
                case nil where Task.isCancelled: throw .cancelled
                case nil: throw .unanswered
                }
            }
            let answer = await pressed
            return switch answer {
            case .failure(let failure) where failure != .unansweredMayHaveRun: throw failure
            default: readback
            }
        }
        let hold =
            switch bypassHold {
            case true: (value: await Result(catching: pressAndWait), released: AutomationError?.none)
            case false: try await foregroundGrant.holding(excluding: { $0.processIdentifier == process }, pressAndWait)
            }
        let readback: [Container]? =
            switch (hold.value, hold.released) {
            case (.failure(let failure), let released): throw failure.adding([released])
            case (.success, let released?): throw released
            case (.success(let result), nil): result
            }
        let activation: ActivationState =
            switch try ProcessSerial.frontPID {
            case process?: .foreground
            default: .background
            }
        let reached: [Container]? =
            switch readback {
            case let now?: now
            case nil: try await changed(by: control, from: standing, after: existing, collapsed: collapsed)
            }
        return switch reached {
        case let menus?: MenuLevel(container: menus.first, activation: activation, keeping: keeping && terminal && !menus.isEmpty)
        case nil: throw .unansweredMayHaveRun
        }
    }

    private func presented(by opener: Control, collapsed: Bool) async throws(AutomationError) -> (containers: [Container], surfaces: [Container]) {
        let budget = policy.walkBudget
        let shown = await Result { () async throws(AccessibilityError) -> (OrderedSet<AXUIElement>, Bool) in
            switch elementReferences.element(opener.ref) {
            case nil: return ([], false)
            case let element?:
                return try await accessibility.access(element) { target throws(AccessibilityError) in
                    let state = try target.attributes([.shownMenu, .expanded]).answered()
                    let direct: [AXUIElement] = try state.element(.shownMenu).map { [$0] } ?? []
                    let children = try target.elements(.children, limit: budget)
                    let linked = try target.elements(.linkedUIElements, limit: budget - children.elements.count)
                    let navigation: [AXUIElement] =
                        switch children.elements.count {
                        case 2...: try target.elements(.childrenInNavigationOrderAttribute, in: 0..<children.elements.count)
                        default: []
                        }
                    let ordered =
                        switch (navigation.count, children.elements.count) {
                        case (let left, let right) where left == right && Set(navigation) == Set(children.elements): navigation
                        default: children.elements
                        }
                    let related = OrderedSet(direct + ordered + linked.elements)
                    switch (children.truncated, linked.truncated, related.count) {
                    case (false, false, ...budget):
                        let expanded = try state.value(.expanded)
                        return (related, collapsed && expanded?.flag == true)
                    default: throw .unanswered
                    }
                }
            }
        }
        let (related, expandedPopover) = try shown.available(as: AutomationError.init) ?? ([], false)
        let roles = try await menuRoles(of: related)
        let menus = try related.elements.map { element throws(AutomationError) -> AXUIElement? in
            switch try roles[element]?.available(as: AutomationError.init) {
            case .menu?: element
            case .popover? where expandedPopover: element
            case nil: throw .unanswered
            default: nil
            }
        }.compactMap(\.self)
        _ = try await track(menus.map { menu in (menu: menu, opener: opener) })
        let presenting: Bool = bars.values.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let frames = try await menuFrames(for: open.values)
        let surfaces = open.values.filter { usable($0, frames: frames, requiringVisible: true) }
        let containers = surfaces.filter { held in
            held.anchored(under: opener) || elementReferences.element(held.ref).map(related.contains) == true || (presenting && held.kind != .menu && held.parent == nil)
        }
        return (containers, surfaces)
    }

    private func changed(by opener: Control, from standing: Set<Int>, after existing: Set<Int>, collapsed: Bool) async throws(AutomationError) -> [Container]? {
        try requireOpen()
        let shown = try await presented(by: opener, collapsed: collapsed).containers
        let ready = shown.filter { held in !existing.contains(held.ref) }
        return switch (ready.count, standing.isSubset(of: shown.map(\.ref))) {
        case (0, true): nil
        case (0, false), (1, _): ready
        default: throw .refused
        }
    }

    private func menuFrames(for containers: some Collection<Container>) async throws(AutomationError) -> [Int: CGRect] {
        let entries = containers.filter { $0.kind == .menu }.compactMap { container in elementReferences.element(container.ref).map { (ref: container.ref, element: $0) } }
        let reads = await accessibility.access(entries.map(\.element), Self.bounds)
        try AutomationError.checkCancellation()
        let frames = try reads.map { read throws(AutomationError) -> CGRect? in
            switch read {
            case .failure(let error) where error.cause == .notOpen: nil
            default: try read.mapError(AutomationError.init).get()
            }
        }
        return Dictionary(zip(entries.map(\.ref), frames)) { first, _ in first }.compactMapValues(\.self)
    }

    private static func bounds(_ element: AXUIElement) throws(AccessibilityError) -> CGRect? {
        let reply = try element.attributes([.position, .size]).answered()
        return switch try (reply.value(.position), reply.value(.size)) {
        case (.point(let origin)?, .size(let size)?): CGRect(origin: origin, size: size)
        case (nil, _), (_, nil): nil
        default: throw .malformed
        }
    }

    private func usable(_ container: Container, frames: [Int: CGRect], requiringVisible: Bool) -> Bool {
        switch container.kind {
        case .menu where requiringVisible: !container.closed && frames[container.ref]?.isFiniteNonEmpty == true
        case .menu: frames[container.ref] != nil
        default: container.window.map { InstanceState.Window.described($0, in: connection)?.onScreen == true } ?? true
        }
    }

    private func opener(along steps: [Locator.Step], at index: Int, by opening: NSAccessibility.Action?) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? {
        let prefix = Locator(steps: Array(steps[...index]))
        let control = elementReferences.locators.firstIndex(of: prefix).flatMap { elementReferences.controls[$0]?.control }
        return control.flatMap { control in
            switch (steps.dropFirst(index + 1).first?.role, opening) {
            case (nil, let action?): (control, action, true)
            case (.some, _) where control.opens != nil || control.opensPopup == true || control.role == .comboBox: (control, .press, false)
            case (.element(.menu), _): (control, .showMenu, false)
            default: nil
            }
        }
    }

    private func cancel(_ menu: Int?, clock: some Clock<Duration>) async throws(AutomationError) {
        switch menu {
        case nil: ()
        case let menu?:
            let target = try scopedElement(.control(menu)).bound(to: accessibility)
            let events = messages()
            let delivery = await Result { () async throws(AutomationError) in try await press(target, action: .cancel) }
            switch delivery {
            case .failure(let error) where error != .unansweredMayHaveRun: throw error
            default:
                let closed = try await next(
                    { message in
                        switch message.event?.change.closed?.container {
                        case menu?: menu
                        default: nil
                        }
                    }, in: events, clock: clock)
                try requireOpen()
                switch closed {
                case .some: ()
                case nil: throw .unansweredMayHaveRun
                }
            }
        }
    }

    // --- [REFERENCES]

    func resolveTarget(_ reference: ElementReference, opening: Bool = true) async throws(AutomationError) -> SessionElement {
        switch reference {
        case .bound: ()
        case .control(let ref): _ = try await resolve(ref, opening: opening)
        }
        return try scopedElement(reference)
    }

    func resolve(_ reference: ElementReference, opening: Bool = true) async throws(AutomationError) -> AXUIElement { try await resolveTarget(reference, opening: opening).element }

    func resolve(_ ref: Int, opening: Bool = true) async throws(AutomationError) -> AXUIElement {
        let locator: Locator? = elementReferences.locator(ref)
        switch (bars.isEmpty, elementReferences.element(ref), locator?.steps.first?.role) {
        case (true, nil, .element(.menuBar)): _ = try await interface(.menus)
        default: ()
        }
        let reached: AXUIElement?
        switch (locator, elementReferences.located[ref], elementReferences.element(ref), opening) {
        case (nil, _, _, _): throw stale(ref)
        case (_?, _, let element?, _): return element
        case (let locator?, _?, nil, _):
            switch elementReferences.row(containing: ref) {
            case (let index, let collection)? where collection.role != .list && elementReferences.element(collection.ref) != nil:
                let target = try scopedElement(.control(collection.ref)).bound(to: accessibility)
                try await AutomationError.catching {
                    let row = await Result { () async throws(AccessibilityError) in try await target.rows[index] }
                    try await row.available()?.scrollToVisible()
                }
            default: ()
            }
            let scope: InterfaceTree.ReadScope =
                switch nearest(to: locator.steps) {
                case let container?: .container(ref: container.ref)
                case nil where bars.values.contains(where: { locator.steps.starts(with: $0.locator.steps) }): .menus
                case nil: .application
                }
            reached = try await interface(scope).located[ref].flatMap { id in elementReferences.handles[id] }
        case (_?, nil, nil, false): throw stale(ref)
        case (_?, nil, nil, true):
            switch await reach([ref], by: nil, keeping: false, validating: false, foreground: nil, clock: SuspendingClock()).reached {
            case .failure(let failure) where !failure.is(\.notOpen): throw failure
            case .success, .failure: reached = elementReferences.element(ref)
            }
        }
        return switch reached {
        case let element?: element
        case nil: throw stale(ref)
        }
    }

    func requiresMenuPresentation(for ref: Int) -> Bool {
        let owner = container(of: .control(ref)) ?? ref
        return switch (elementReferences.drawn[ref], open[owner]?.closed) {
        case (.some, _): false
        case (nil, true?): true
        default: elementReferences.element(ref) == nil && elementReferences.locator(ref)?.steps.contains { $0.role == .element(.menu) } == true
        }
    }

    func frame(of reference: ElementReference) async throws(AutomationError) -> (window: CGWindowID?, frame: CGRect) {
        let drawn = reference.control.flatMap { elementReferences.drawn[$0] }
        switch drawn {
        case let drawn?: return (drawn.window, drawn.frame)
        case nil:
            let target = try await resolveTarget(reference, opening: false)
            let records = try AutomationError.catching { try connection.windows() }
            let placed = try await AutomationError.catching {
                try await target.read(in: instance.process, via: accessibility) { raw throws(AccessibilityError) in
                    try Self.bounds(raw).map { frame in (window: raw.drawingWindow(using: records), frame: frame) }
                }
            }
            return switch placed {
            case let placed?: placed
            case nil: throw stale(reference.control)
            }
        }
    }

    private func nearest(to steps: [Locator.Step]) -> Container? {
        open.values.lazy.filter { steps.starts(with: $0.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
    }

    func stale(_ ref: Int?) -> AutomationError {
        let reached = ref.flatMap { elementReferences.locator($0) }.flatMap { nearest(to: $0.steps) }
        return .notOpen(nearest: reached.map { NearestContainer(kind: $0.kind, title: $0.title) })
    }
}

extension Container { fileprivate func anchored(under control: Control) -> Bool { kind == .menu && locator.steps.dropLast().elementsEqual(control.locator.steps) } }
