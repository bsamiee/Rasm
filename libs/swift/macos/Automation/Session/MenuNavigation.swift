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
        let (asked, revision) = (accessibility.currentInstant(), sequence)
        let reached = try await menu(of: root).map { [($0, elementReferences.controls[ref]?.control)] } ?? []
        try requireOpen(at: revision, since: asked)
        return try AutomationError.require(await track(reached), or: stale(ref))
    }

    private func menu(of root: Element) async throws(AutomationError) -> AXUIElement? { try await menus(of: [root.element])[0] }

    func menus(of elements: [AXUIElement]) async throws(AutomationError) -> [AXUIElement?] {
        let budget = policy.limits.nodes
        let roots = try await accessibility.access(elements) { root throws(AccessibilityError) -> (menu: AXUIElement?, children: [AXUIElement], truncated: Bool) in
            let head = try root.attributes([.role, .shownMenu], required: [.role]).answered()
            let role = try AccessibilityError.require(head.value(.role)?.text.map(NSAccessibility.Role.init(rawValue:)), or: .unanswered)
            let shown = try role == .menu ? root : head.element(.shownMenu)
            let children = try shown == nil ? root.elements(.children, limit: budget) : (elements: [], truncated: false)
            return (shown, children.elements, children.truncated)
        }.map { outcome throws(AutomationError) in try outcome.available(as: AutomationError.init) }
        let candidates = OrderedSet(roots.lazy.compactMap { $0?.children }.joined().uniqued().prefix(budget))
        let roles = try await menuRoles(of: candidates)
        return try roots.map { root throws(AutomationError) -> AXUIElement? in
            let children = root?.children ?? []
            return switch (root?.menu ?? children.first { roles[$0] == .success(.menu) }, children.firstNonNil { roles[$0]?.failure }) {
            case (let menu?, _): menu
            case (nil, let error?): throw error.isAbsent ? .unanswered : AutomationError(error)
            case (nil, nil) where root?.truncated == true || children.contains { roles[$0] == nil }: throw .unanswered
            case (nil, nil): nil
            }
        }
    }

    private func menuRoles(of elements: OrderedSet<AXUIElement>) async throws(AutomationError) -> [AXUIElement: Result<NSAccessibility.Role, AccessibilityError>] {
        let roles = await accessibility.access(elements.elements) { raw throws(AccessibilityError) in try raw.role.required(or: .absent) }
        try AutomationError.checkCancellation()
        return Dictionary(uniqueKeysWithValues: zip(elements, roles))
    }

    func track(_ menus: [(menu: AXUIElement, opener: Control?)]) async throws(AutomationError) -> InterfaceTree? {
        let menus = Array(menus.uniqued(on: \.menu))
        let (asked, revision) = (accessibility.currentInstant(), sequence)
        let reads = await menus.isEmpty ? [] : readBatch(menus.map { entry in (element: entry.menu, request: ElementSnapshotRequest.menu) }, startingAt: asked)
        try requireOpen(at: revision, since: asked)
        let shown: [(root: ElementSnapshot<ElementID>, menu: AXUIElement, control: Control?)] = try zip(menus, reads).map {
            entry, read throws(AutomationError) -> (root: ElementSnapshot<ElementID>, menu: AXUIElement, control: Control?)? in
            switch try read.available(as: AutomationError.init) {
            case let root? where root.role == .menu || root.role == .popover: (root, entry.menu, entry.opener)
            case let root? where root.role == nil: throw .unanswered
            case .some, nil: nil
            }
        }.compactMap(\.self)
        return try await shown.isEmpty ? nil : tree(of: shown, asked: asked, revision: revision)
    }

    private func tree(
        of shown: [(root: ElementSnapshot<ElementID>, menu: AXUIElement, control: Control?)], asked: ContinuousClock.Instant, revision: Int
    ) async throws(AutomationError) -> InterfaceTree {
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
        let depth = max(0, policy.limits.menuDepth) - 1
        let starts: [(id: ElementID, scope: TraversalScope, depth: Int)] = shown.lazy.filter { depth >= 0 && $0.root.canDisclose }.flatMap(\.root.elementChildren).map { child in (child, .menu, depth)
        }
        let traversal = try await traverse(starts, page: nil, trees: shown.count)
        try requireOpen(at: revision, since: asked)
        let drawn = try rows(drawing: shown.map { entry in (root: entry.root, menu: entry.menu) })
        let listed = refreshedWindows(showing: Set(drawn.values.map(\.number)))
        let headed = shown.map { entry in
            let root = entry.root
            return drawn[root.id].map { row in
                let placed = root.merging([.position: .point(value: row.frame.origin), .size: .size(value: row.frame.size)])
                var metadata = placed.metadata
                metadata.window = .success(row.number)
                return ElementSnapshot(id: root.id, observations: placed.observations, metadata: metadata, referenceFailures: placed.unpositionedReferenceFailures)
            } ?? root
        }
        let roots = headed.map(\.id)
        let anchors: [ElementID: AccessibilitySnapshot.Anchor] = openers.mapValues { opener in
            AccessibilitySnapshot.Anchor(
                locator: opener.control.opens.map { ref in elementReferences.locators[ref] } ?? opener.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole)),
                parent: opener.container, window: nil, title: opener.control.label?.text)
        }
        let full = Set(roots)
        let elements = headed + traversal.elements.values.filter { !full.contains($0.id) }.sorted { first, second in first.id.rawValue < second.id.rawValue }
        let tree = try project(
            AccessibilitySnapshot(
                asked: asked, sequence: revision, elements: elements, roots: roots, windows: windows(listed, blocking: false), documents: Array(publication.openCommandDocuments),
                regular: instance.activationPolicy == .regular, focused: nil, truncated: traversal.truncated, bars: [:], full: full, anchors: anchors))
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
                emit(!container.closed && held?.closed != false ? InstanceEvent.Change(opened: container, active: instance.isActive) : nil)
                try observe(container)
            }
        }
        return published(tree, accepting: scopes, readAt: traversal.readAt.merging(roots.map { ($0, asked) }, uniquingKeysWith: max))
    }

    private func rows(drawing menus: [(root: ElementSnapshot<ElementID>, menu: AXUIElement)]) throws(AutomationError) -> [ElementID: InstanceState.Window] {
        let remote = Set(menus.lazy.filter { $0.root.window != nil && $0.menu.hasRemoteAccessibilityProvider }.map(\.root.id))
        let records: IdentifiedArrayOf<WindowRecord> = try remote.isEmpty ? [] : AutomationError.catching { try connection.windows() }
        return Dictionary(
            menus.compactMap { entry -> (ElementID, InstanceState.Window)? in
                let root = entry.root
                let peer = remote.contains(root.id) ? elementReferences.bindings[root.id].flatMap(SessionElement.init) : nil
                let projected = peer.flatMap { peer in root.window.flatMap { number in records.projected(number, receiver: peer.receiver.pid, owner: peer.owner.pid)?.id } }
                let row = (projected ?? root.window).flatMap { InstanceState.Window.described($0, in: connection) }
                return row.flatMap { $0.onScreen && $0.owner == instance.process.pid ? (root.id, $0) : nil }
            }
        ) { first, _ in first }
    }

    func tracked(_ menus: some Collection<Container>) async throws(AutomationError) -> InterfaceTree? {
        try await track(menus.compactMap { menu in elementReferences.element(menu.ref).map { element in (menu: element, opener: openedBy[menu.ref]?.control) } })
    }

    func drawnMenus() async throws(AutomationError) -> InterfaceTree? {
        let candidates = open.values.filter { held in held.kind == .menu && held.parent == nil }
        let frames = try await menuFrames(for: candidates)
        return try await tracked(candidates.filter { held in frames[held.ref]?.isFiniteNonEmpty == true && open[held.ref] == held })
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

    nonisolated func returnFront(to back: RunningApplication?, clock: some Clock<Duration>) async -> Result<ActivationState?, AutomationError> {
        await withTaskCancellationShield {
            await Result { () async throws(AutomationError) -> ActivationState? in
                switch back {
                case let back?: try await restoreFront(to: back, clock: clock)
                case nil: nil
                }
            }
        }
    }

    private func restoreFront<C: Clock<Duration>>(to back: RunningApplication, clock: C) async throws(AutomationError) -> ActivationState? {
        let holder = instance.process
        let expiry = clock.now.advanced(by: policy.requests.messagingTimeout)
        try requireOpen()
        try AutomationError.catching(back.requireLive)
        switch try RunningApplication.front?.process {
        case holder?:
            activation.active = true
            let backWindow = try InstanceState.Window.front(among: InstanceState.Window.listed(in: connection, of: back.process.pid, reading: []))
            try await changingFront(to: false, clock: clock, until: expiry) { () async throws(AutomationError) in
                try await back.bringForward(showing: backWindow, replacing: holder) { [instance] () throws(AutomationError) in
                    try AutomationError.catching(instance.requireLive)
                    try AutomationError.require(clock.now < expiry, .unanswered)
                }
            }
            return try .restored(back: RunningApplication.front?.process == back.process)
        case .some, nil: return nil
        }
    }

    nonisolated func presenting<Value>(
        _ refs: some Collection<Int> & Sendable, foreground: ForegroundConsent?, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, validating: Bool = false,
        retained: (Value) -> Bool = { _ in false }, clock: some Clock<Duration> & Sendable = SuspendingClock(), _ body: ([Container], ActivationState?) async throws(AutomationError) -> Value
    ) async throws(AutomationError) -> (value: Value, activation: ActivationState?, restored: AutomationError?) {
        let process: pid_t = instance.process.pid
        let front = try RunningApplication.front
        let previous = front?.process == instance.process ? nil : front
        let before = try previous.map { _ throws(AutomationError) in try connection.transientWindows(of: process) }
        let (levels, failure) = await reach(refs, by: opening, keeping: keeping, validating: validating, foreground: foreground, clock: clock)
        let containers: [Container] = levels.compactMap(\.container)
        let (menus, others) = containers.partitioned { container in container.kind != .menu }
        let activations = levels.compactMap(\.activation)
        let summoned = activations.contains(.foreground) ? .foreground : activations.first
        let presentedWindows = Result { () throws(AutomationError) in try before != nil && others.isEmpty ? connection.transientWindows(of: process) : [] }
        let value: Result<Value, AutomationError> = await Result { () async throws(AutomationError) -> Value in
            try failure?.raise()
            return try await body(containers, summoned)
        }
        let kept = value.success.map { levels.contains(where: \.keeping) || retained($0) } ?? false
        let isRetainedMenu = kept && levels.last?.container?.kind == .menu
        let closing = await isRetainedMenu ? nil : dismiss(levels, clock: clock)
        let appeared = Result { () throws(AutomationError) -> Bool in
            let known = try presentedWindows.get().union(menus.compactMap(\.window))
            return try before.map { held throws(AutomationError) in try !connection.transientWindows(of: process).isSubset(of: held.union(known)) } == true
        }
        let transientOpen: Bool = await hasTransientSurface
        let isStanding = appeared.map { $0 || kept || transientOpen || !others.isEmpty }
        let back = isStanding == .success(false) ? previous : nil
        let restoring = await returnFront(to: back, clock: clock)
        let failures = [restoring.failure, closing, appeared.failure]
        let presented = try value.mapError { $0.adding(failures) }.get()
        let foreground = Result { () throws(AutomationError) -> Bool in try back == nil && previous != nil ? RunningApplication.front?.process == instance.process : false }
        let isRaised = foreground == .success(true)
        let holding: AutomationError? = isRaised && appeared == .success(true) && !kept ? .frontKept(previous?.localizedName) : nil
        let activation = restoring.success.flatMap(\.self) ?? (isRaised ? .foreground : summoned)
        return (presented, activation, AutomationError(failures + [foreground.failure, holding]))
    }

    private func reach(
        _ refs: some Collection<Int> & Sendable, by opening: NSAccessibility.Action? = nil, keeping: Bool = false, validating: Bool = false, foreground: ForegroundConsent? = nil,
        clock: some Clock<Duration>
    ) async -> (levels: [MenuLevel], failure: AutomationError?) {
        var levels: [MenuLevel] = []
        let failure = await AutomationError.failure { () async throws(AutomationError) in
            try await refs.async.forEach { ref async throws(AutomationError) in
                let steps = elementReferences.locator(ref)?.steps ?? []
                try await readMenuBars(for: steps)
                switch open[ref] {
                case let held? where try await usable(held, frames: menuFrames(for: [held]), requiringVisible: validating): levels.append(MenuLevel(container: held, activation: nil, keeping: true))
                case .some, nil:
                    let first = try AutomationError.require(steps.indices.first { opener(along: steps, at: $0, by: opening) != nil }, or: stale(ref))
                    let openers = steps.indices[first...].async.compactMap { index in await self.opener(along: steps, at: index, by: opening).map { (index: index, menu: $0) } }
                    try await openers.forEach { index, opener async throws(AutomationError) in
                        let anchored = open.values.filter { $0.anchored(under: opener.control) }
                        let frames = try await menuFrames(for: anchored)
                        switch anchored.first(where: { usable($0, frames: frames, requiringVisible: opener.terminal || validating) }) {
                        case let standing? where opener.terminal: try await cancel(standing.ref, clock: clock)
                        case let standing?: levels.append(MenuLevel(container: standing, activation: nil, keeping: false))
                        case nil:
                            let seeking = steps.indices.contains(index + 2) ? Locator(steps: Array(steps[...(index + 2)])).stored : nil
                            let (level, failure) = try await popUp(
                                opener.control, by: opener.action, terminal: opener.terminal, keeping: keeping, validating: validating, seeking: seeking, foreground: foreground, clock: clock)
                            levels.append(level)
                            try failure?.raise()
                        }
                    }
                }
            }
            try AutomationError.checkCancellation()
        }
        return (levels, failure)
    }

    private func popUp(
        _ control: Control, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, validating: Bool, seeking: Locator?, foreground: ForegroundConsent?, clock: some Clock<Duration>
    ) async throws(AutomationError) -> (level: MenuLevel, failure: AutomationError?) {
        let target = try await resolveTarget(.control(control.ref)).bound(to: accessibility)
        let barKind = bars.values.first { bar in control.locator.steps.starts(with: bar.locator.steps) }?.kind
        let drawn = try await barKind == .menuBar && !validating && !terminal ? drawnMenu(of: target, opener: control, seeking: seeking) : nil
        return switch drawn {
        case let menu?: (MenuLevel(container: menu, activation: nil, keeping: false), nil)
        case nil: try await press(target, opening: control, in: barKind, by: requested, terminal: terminal, keeping: keeping, foreground: foreground, clock: clock)
        }
    }

    private func drawnMenu(of target: Element, opener control: Control, seeking: Locator?) async throws(AutomationError) -> Container? {
        let (asked, revision) = (accessibility.currentInstant(), sequence)
        let menu = try await menu(of: target)
        try requireOpen(at: revision, since: asked)
        return try await track(menu.map { [($0, control)] } ?? [])?.containers.first.flatMap { container in
            let isReachable = seeking.map { locator in
                elementReferences.locators.firstIndex(of: locator).map { elementReferences.located[$0] != nil && elementReferences.controls[$0]?.control.enabled != false } == true
            }
            return isReachable ?? !container.controls.isEmpty ? container : nil
        }
    }

    private func press(
        _ target: Element, opening control: Control, in barKind: Container.Kind?, by requested: NSAccessibility.Action, terminal: Bool, keeping: Bool, foreground: ForegroundConsent?,
        clock: some Clock<Duration>
    ) async throws(AutomationError) -> (level: MenuLevel, failure: AutomationError?) {
        let request = ElementSnapshotRequest(attributes: [.expanded], details: terminal ? [] : [.actions])
        let shown = try await AutomationError.catching { try await target.snapshot(request) }
        let actions = try shown.metadata.actions?.available(as: AutomationError.init) ?? []
        let action = [requested, .showMenu, .press].first(where: actions.contains) ?? requested
        let expanded = try AutomationError.catching { try shown.observations.first?.observation.value() }
        let collapsed = expanded?.flag == false
        let isActivating = try barKind == .menuBar ? RunningApplication.front?.process != instance.process : false
        let activated = try await isActivating ? activate(AutomationError.require(foreground, or: .foregroundRequired), clock: clock) : nil
        try await foregroundPermit.permit(barKind == .statusItem ? [instance] : [], with: foreground)
        let events = merge(channels.live.stream(), channels.termination)
        let visible = try await presented(by: control, collapsed: collapsed)
        let existing = Set(visible.surfaces.map(\.ref))
        let standing = Set(visible.containers.map(\.ref))
        func pressAndWait() async throws(AutomationError) -> [Container]? {
            try requireOpen()
            try AutomationError.require(elementReferences.element(control.ref) == target.element, stale(control.ref))
            let end = clock.now.advanced(by: policy.requests.messagingTimeout)
            let (replies, reply) = AsyncStream<Result<Void, AutomationError>>.makeStream(bufferingPolicy: .bufferingNewest(1))
            async let pressed = { () async -> Result<Void, AutomationError> in
                let answer = await Result { () async throws(AutomationError) in try await self.press(target, action: action) }
                reply.yield(answer)
                reply.finish()
                return answer
            }()
            let readback: [Container]? = try await Task.withDeadline(at: end, clock: clock) { () async throws(AutomationError) -> [Container] in
                let changes = events.compactMap { message -> Result<Void, AutomationError>? in
                    switch message {
                    case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                    case .state(.exited): .failure(.system(.noSuchProcess))
                    case .observation, .state: .success(())
                    case .signal(.expanded(let ref)) where ref == control.ref: .success(())
                    case .event, .signal: nil
                    }
                }
                let wakes = chain([Result<Void, AutomationError>.success(())].async, merge(changes, replies))
                let settled = await wakes.compactMap { wake async -> Result<[Container], AutomationError>? in
                    switch wake {
                    case .failure(let failure) where failure != .unansweredMayHaveRun: return .failure(failure)
                    case .failure, .success:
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
            case .failure, .success: readback
            }
        }
        let hold = try await activated != nil || barKind == .statusItem ? (value: Result(catching: pressAndWait), released: nil) : foregroundPermit.holding(excluding: instance.matches, pressAndWait)
        let reached = await withTaskCancellationShield {
            await Result { () async throws(AutomationError) -> [Container] in
                switch try hold.value.get() {
                case let menus?: menus
                case nil: try AutomationError.require(await self.changed(by: control, from: standing, after: existing, collapsed: collapsed), or: .unansweredMayHaveRun)
                }
            }
        }
        let front = Result { () throws(AutomationError) in try RunningApplication.front?.process == instance.process }
        let failures = [hold.released, front.failure, Result(catching: AutomationError.checkCancellation).failure]
        let menus = try reached.mapError { $0.adding(failures) }.get()
        return (MenuLevel(container: menus.first, activation: front == .success(true) ? .foreground : .background, keeping: keeping && terminal && !menus.isEmpty), AutomationError(failures))
    }

    private func presented(by opener: Control, collapsed: Bool) async throws(AutomationError) -> (containers: [Container], surfaces: [Container]) {
        let budget = policy.limits.nodes
        let (asked, revision) = (accessibility.currentInstant(), sequence)
        let shown = await Result { () async throws(AccessibilityError) -> (OrderedSet<AXUIElement>, Bool) in
            switch elementReferences.element(opener.ref) {
            case nil: return ([], false)
            case let element?:
                return try await accessibility.element(element).access { target throws(AccessibilityError) in
                    let state = try target.attributes([.shownMenu, .expanded]).answered()
                    let direct: [AXUIElement] = try state.element(.shownMenu).map { [$0] } ?? []
                    let children = try target.elements(.children, limit: budget)
                    let linked = try target.elements(.linkedUIElements, limit: budget - children.elements.count)
                    let count = children.elements.count
                    let navigation = try count > 1 ? target.elements(.childrenInNavigationOrderAttribute, in: 0..<count).elements : []
                    let ordered = navigation.count == count && Set(navigation) == Set(children.elements) ? navigation : children.elements
                    let related = OrderedSet(direct + ordered + linked.elements)
                    try AccessibilityError.require(!children.truncated && !linked.truncated && related.count <= budget, .unanswered)
                    let isExpanded = try collapsed ? state.value(.expanded)?.flag : nil
                    return (related, isExpanded == true)
                }
            }
        }
        let (related, expandedPopover) = try shown.available(as: AutomationError.init) ?? ([], false)
        let roles = try await menuRoles(of: related)
        try requireOpen(at: revision, since: asked)
        let menus = try related.elements.map { element throws(AutomationError) -> AXUIElement? in
            switch try roles[element]?.available(as: AutomationError.init) {
            case .menu?: element
            case .popover? where expandedPopover: element
            case nil: throw .unanswered
            case .some: nil
            }
        }.compactMap(\.self)
        let opened = menus.map { menu in (menu: menu, opener: Optional(opener)) }
        _ = try await track(opened)
        let presenting: Bool = bars.values.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let frames = try await menuFrames(for: open.values)
        let surfaces = open.values.filter { usable($0, frames: frames, requiringVisible: true) }
        let containers = surfaces.filter { held in
            let isRelated = elementReferences.element(held.ref).map { element in related.contains(element) } == true
            let isPresented = presenting && held.kind != .menu && held.parent == nil
            return isRelated || isPresented || held.anchored(under: opener)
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
        case (_, _): throw .refused
        }
    }

    private func menuFrames(for containers: some Collection<Container>) async throws(AutomationError) -> [Int: CGRect] {
        let entries = containers.filter { $0.kind == .menu }.compactMap { container in elementReferences.element(container.ref).map { (ref: container.ref, element: $0) } }
        let (asked, revision) = (accessibility.currentInstant(), sequence)
        let reads = await accessibility.access(entries.map(\.element)) { raw throws(AccessibilityError) in try raw.frame }
        try requireOpen(at: revision, since: asked)
        let frames = try zip(entries, reads).map { entry, read throws(AutomationError) -> (Int, CGRect)? in
            try AutomationError.require(elementReferences.element(entry.ref) == entry.element, .unanswered)
            return try read == .failure(.notOpen) ? nil : read.mapError(AutomationError.init).get().map { (entry.ref, $0) }
        }
        return Dictionary(frames.compactMap(\.self)) { first, _ in first }
    }

    private func usable(_ container: Container, frames: [Int: CGRect], requiringVisible: Bool) -> Bool {
        let frame = frames[container.ref]
        let isDrawn = requiringVisible ? !container.closed && frame?.isFiniteNonEmpty == true : frame != nil
        return container.kind == .menu ? isDrawn : container.window.map { InstanceState.Window.described($0, in: connection)?.onScreen == true } != false
    }

    private func opener(along steps: [Locator.Step], at index: Int, by opening: NSAccessibility.Action?) -> (control: Control, action: NSAccessibility.Action, terminal: Bool)? {
        let prefix = Locator(steps: Array(steps[...index]))
        let control = elementReferences.locators.firstIndex(of: prefix).flatMap { elementReferences.controls[$0]?.control }
        return control.flatMap { control in
            switch (steps.dropFirst(index + 1).first?.role, opening) {
            case (nil, let action?): (control, action, true)
            case (.some, _) where control.opens != nil || control.opensPopup == true || control.role == .comboBox: (control, .press, false)
            case (.element(.menu), _): (control, .showMenu, false)
            case (.some, _), (nil, nil): nil
            }
        }
    }

    private func dismiss(_ levels: [MenuLevel], clock: some Clock<Duration>) async -> AutomationError? {
        let presented = levels.lazy.filter { $0.activation != nil }.compactMap(\.container)
        switch presented.first(where: { $0.kind == .menu && open[$0.ref]?.closed == false }) {
        case nil: return nil
        case let menu?: return await withTaskCancellationShield { await AutomationError.failure { () async throws(AutomationError) in try await cancel(menu.ref, clock: clock) } }
        }
    }

    private func cancel(_ menu: Int, clock: some Clock<Duration>) async throws(AutomationError) {
        try requireOpen()
        let events = merge(messages(), channels.termination)
        do throws(AutomationError) { try await press(scopedElement(.control(menu)).bound(to: accessibility), action: .cancel) } catch .notOpen {
            try requireOpen()
            return
        } catch .unansweredMayHaveRun {}
        let closed = try await policy.next({ message in message.event?.change.closed?.container == menu ? menu : nil }, in: events, clock: clock).flatMap(\.self)
        try requireOpen()
        try AutomationError.require(closed != nil, .unansweredMayHaveRun)
    }

    // --- [REFERENCES]

    func resolveTarget(_ reference: ElementReference, opening: Bool = true) async throws(AutomationError) -> SessionElement {
        switch reference {
        case .bound: return try scopedElement(reference)
        case .control(let ref):
            _ = try await resolve(ref, opening: opening)
            return try scopedElement(reference)
        }
    }

    func resolve(_ ref: Int, opening: Bool = true) async throws(AutomationError) -> AXUIElement {
        let locator: Locator? = elementReferences.locator(ref)
        try await readMenuBars(for: elementReferences.element(ref) == nil ? locator?.steps ?? [] : [])
        switch (locator, elementReferences.located[ref], elementReferences.element(ref), opening) {
        case (nil, _, _, _): throw stale(ref)
        case (_?, _, let element?, _): return element
        case (let locator?, _?, nil, _):
            try await revealRow(containing: ref)
            let scope: InterfaceTree.ReadScope =
                switch locator.nearest(in: open.values) {
                case let container?: .container(ref: container.ref)
                case nil where bars.values.contains(where: { locator.steps.starts(with: $0.locator.steps) }): .menus
                case nil: .application
                }
            let reached = try await interface(scope).located[ref].flatMap { id in elementReferences.handles[id] }
            return try AutomationError.require(reached, or: stale(ref))
        case (_?, nil, nil, false): throw stale(ref)
        case (_?, nil, nil, true):
            let clock = SuspendingClock()
            let (levels, failure) = await reach([ref], clock: clock)
            let refusal = failure.flatMap { $0.is(\.notOpen) ? nil : $0 }
            switch elementReferences.element(ref) {
            case let element? where refusal == nil: return element
            case .some, nil:
                let cleanup = await dismiss(levels, clock: clock)
                throw (refusal ?? stale(ref)).adding([cleanup])
            }
        }
    }

    @discardableResult private func revealRow(containing ref: Int) async throws(AutomationError) -> Bool {
        switch elementReferences.row(containing: ref) {
        case (let index, let collection)? where collection.role != .list && elementReferences.element(collection.ref) != nil:
            let target = try scopedElement(.control(collection.ref)).bound(to: accessibility)
            return try await AutomationError.catching {
                let row = await Result { () async throws(AccessibilityError) in try await target.rows(at: index) }
                return try await row.available()?.perform(.scrollToVisibleAction) ?? false
            }
        case .some, nil: return false
        }
    }

    func requiresMenuPresentation(for ref: Int) -> Bool {
        let isClosed = open[container(of: .control(ref)) ?? ref]?.closed == true
        let isInMenu = elementReferences.element(ref) == nil && elementReferences.locator(ref)?.steps.contains { $0.role == .element(.menu) } == true
        return elementReferences.drawn[ref] == nil && (isClosed || isInMenu)
    }

    func frame(of reference: ElementReference, revealing: Bool = true) async throws(AutomationError) -> (window: CGWindowID?, frame: CGRect) {
        switch reference.control.flatMap({ elementReferences.drawn[$0] }) {
        case let drawn?: return (drawn.window, drawn.frame)
        case nil:
            let target = try await revealing ? resolveTarget(reference, opening: false) : scopedElement(reference)
            let records = try AutomationError.catching { try connection.windows() }
            let placed = try await AutomationError.catching {
                try await target.read(in: instance.process, via: accessibility) { raw throws(AccessibilityError) in
                    try raw.frame.map { frame throws(AccessibilityError) in (window: try raw.drawingWindow(using: records), frame: frame) }
                }
            }
            return try AutomationError.require(placed, or: stale(reference.control))
        }
    }

    func stale(_ ref: Int?) -> AutomationError { .notOpen(near: ref.flatMap { elementReferences.locator($0) }.flatMap { $0.nearest(in: open.values) }) }
}

extension Container { fileprivate func anchored(under control: Control) -> Bool { kind == .menu && locator.steps.dropLast().elementsEqual(control.locator.steps) } }
