internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]
private let textRoles: Set<NSAccessibility.Role> = [.textField, .textArea]

// --- [MODELS] --------------------------------------------------------------------------

extension AccessibilityElement {
    var menuBars: OrderedDictionary<ID, NSAccessibility.Attribute> {
        OrderedDictionary([NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in values[attribute]?.element.map { bar in (bar, attribute) } }) { first, _ in first }
    }

    func merging(_ patch: [NSAccessibility.Attribute: AttributeValue]) -> Self {
        var patched = self
        patched.values.merge(patch) { _, replaced in replaced }
        return patched
    }
}

extension InterfaceTree {
    fileprivate func filter(_ isIncluded: (Container) -> Bool, controls shown: (Control) -> Bool = { _ in true }) -> Self {
        InterfaceTree(
            sequence: sequence,
            containers: containers.filter(isIncluded).map { container in
                var kept = container
                kept.controls = container.controls.filter(shown)
                return kept
            }, located: located, drawn: drawn, pointer: pointer)
    }

    fileprivate func appending(_ trees: [Self]) -> Self {
        InterfaceTree(
            sequence: sequence, containers: containers + trees.flatMap(\.containers), located: trees.reduce(located) { held, tree in held.merging(tree.located) { _, read in read } },
            drawn: trees.reduce(drawn) { held, tree in held.merging(tree.drawn) { _, read in read } }, pointer: pointer)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    enum Reach {
        case application
        case window
        case menu
    }

    // --- [SNAPSHOTS]

    func read(_ element: AXUIElement) -> (answer: AXError, element: AccessibilityElement) {
        let asked: ContinuousClock.Instant = .now
        let id = intern(element)
        let (answer, read): (AXError, AccessibilityElement) =
            switch Result(catching: { () throws(AutomationError) in try worker(for: element) }) {
            case .success(let worker):
                switch worker.readElementSync(of: element) {
                case .success(let observation): remap(observation.element, source: observation.handles, to: id)
                case .failed(let failure):
                    switch failure.reason {
                    case .accessibility(let status): (status.code, AccessibilityElement(id: id))
                    case .privacy: (.apiDisabled, AccessibilityElement(id: id))
                    case .notOpen, .noSuchProcess: (.invalidUIElement, AccessibilityElement(id: id))
                    case .unanswered, .unansweredMayHaveRun, .unresponsive: (.cannotComplete, AccessibilityElement(id: id))
                    default: (.failure, AccessibilityElement(id: id))
                    }
                case .unresponsive, .circuitOpen: (.cannotComplete, AccessibilityElement(id: id))
                }
            case .failure: (.invalidUIElement, AccessibilityElement(id: id))
            }
        reconciliation.unanswered = answer == .cannotComplete ? reconciliation.unanswered ?? asked : nil
        let text: String? = answer == .success && read.role.map(textRoles.contains) == true ? read.values[.value]?.text : nil
        let visible: String? = text.flatMap { value in
            read.values[.visibleCharacterRange]?.range.flatMap { range in Range(NSRange(location: range.location, length: range.length), in: value) }.map { shown in String(value[shown]) }
        }
        return (answer, visible.map { visible in read.merging([.value: .text(value: visible)]) } ?? read)
    }

    private func remap(_ node: AccessibilityElement, source: [AXUIElement], to id: AccessibilityElement.ID) -> (AXError, AccessibilityElement) {
        let mapped = Dictionary(uniqueKeysWithValues: source.enumerated().map { slot, element in (AccessibilityElement.ID(rawValue: slot), intern(element).rawValue) })
        return (
            .success,
            AccessibilityElement(
                id: id, values: node.values.compactMapValues { value in value.referring(to: mapped) }, actions: node.actions, window: node.window, descriptions: node.descriptions,
                settable: node.settable, rows: node.rows)
        )
    }

    func readAvailable(_ element: AXUIElement) throws(AutomationError) -> AccessibilityElement? {
        let (answer, shown) = read(element)
        return answer == .invalidUIElement ? nil : try element.answered(answer, shown)
    }

    func application() throws(AutomationError) -> AccessibilityElement {
        let (answer, app) = read(applicationElement)
        return switch answer {
        case .success:
            app.merging([
                .windows: .list(values: OrderedSet((app.values[.windows]?.elements ?? []) + reconciliation.notifiedWindows.values.map { element in intern(element) }).map(AttributeValue.element(id:)))
            ])
        case let refused: throw applicationElement.failure(refused)
        }
    }

    func hasOpenMenus() -> Bool { open.values.contains { container in container.kind == .menu } }

    func walk(
        _ starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?, scoped: Set<AccessibilityElement.ID> = []
    ) throws(AutomationError) -> (elements: [AccessibilityElement.ID: AccessibilityElement], truncated: [AccessibilityElement.ID]) {
        let top: AccessibilityElement.ID = intern(applicationElement)
        let shared: Set<CGWindowID> = Set(reconciliation.rows.filter(\.shared).map(\.number))
        let pending = starts.reversed().map { start in (id: start.id, parent: AccessibilityElement.ID?.none, reach: start.reach, depth: start.depth) }
        let visits = Swift.sequence(state: (read: Set<AccessibilityElement.ID>(), expanded: [AccessibilityElement.ID: Int](), pending: pending)) {
            [self] state -> Result<(node: AccessibilityElement?, cut: [AccessibilityElement.ID]), AutomationError>? in
            state.pending.popLast().map { next -> Result<(node: AccessibilityElement?, cut: [AccessibilityElement.ID]), AutomationError> in
                let asked: ContinuousClock.Instant = .now
                let room: Bool = state.read.count < policy.walkBudget && !Task.isCancelled
                let element: AXUIElement? =
                    room && (!state.read.contains(next.id) || (next.reach != .application && (state.expanded[next.id].map { $0 < next.depth } ?? true))) ? handleStore.handles[next.id] : nil
                let shown: (answer: AXError, element: AccessibilityElement)? = element.map { element in read(element) }
                let node: AccessibilityElement? = shown.flatMap { shown in shown.answer == .success ? shown.element : nil }
                let (reach, depth): (Reach, Int) =
                    switch (next.reach, node?.role) {
                    case (.menu, let role?) where !menuRoles.contains(role): (.window, .max)
                    case (.menu, _), (.window, _), (.application, _): (next.reach, next.depth)
                    }
                let capacity = max(0, policy.walkBudget - state.read.count - state.pending.count - 1)
                let remote = node.flatMap { node in
                    element.flatMap { element in
                        node.window.map(shared.contains) == true && element.isRemoteWebContent && reach == .window ? element.nativeSearch([.anyTypeSearchKey], limit: capacity, visibleOnly: true) : nil
                    }
                }
                let expansion: (node: AccessibilityElement, children: [AccessibilityElement.ID], below: Reach)? =
                    switch (element, node, reach) {
                    case (_, let node?, .window) where next.parent != nil && node.role == .menu: nil
                    case (_, let node?, .application): (node, [], .application)
                    case (_, let node?, .window) where node.role == .menuBar || node.role == .menuBarItem: (node, node.elementChildren, .menu)
                    case (_, let node?, .window) where remote?.answer == .success: (node, (remote?.elements ?? []).map { child in intern(child) }, .window)
                    case (_, let node?, .window): (node, node.children(paging: page), .window)
                    case (_, let node?, .menu) where depth > 0: (node, node.elementChildren, .menu)
                    case (_, let node?, .menu): (node, [], .menu)
                    case (_, nil, _): nil
                    }
                switch expansion {
                case (let node, let children, let below)?:
                    state.read.insert(node.id)
                    _ = reach != .application ? state.expanded.updateValue(max(state.expanded[node.id] ?? -1, depth), forKey: node.id) : nil
                    _ = reach != .application ? reconciliation.walked.updateValue(asked, forKey: node.id) : nil
                    let climb = (node.values[.parent]?.elements ?? []).filter { parent in
                        reach != .menu && !scoped.contains(node.id) && node.role != .window && parent != top && !state.read.contains(parent)
                    }.map { parent in
                        (id: parent, parent: AccessibilityElement.ID?.none, reach: Reach.window, depth: 0)
                    }
                    state.pending.append(contentsOf: climb + children.reversed().map { child in (id: child, parent: Optional(next.id), reach: below, depth: depth - 1) })
                case nil: ()
                }
                return switch (element, shown?.answer, expansion?.node) {
                case _ where !room, (_, .cannotComplete, _): .success((nil, ([next] + exchange(&state.pending, with: [])).map { entry in entry.parent ?? entry.id }))
                case (let element?, .apiDisabled?, _): .failure(element.failure(.apiDisabled))
                case (_, _, let node): .success((node, remote?.answer == .success && remote?.elements.count == capacity ? [next.id] : []))
                }
            }
        }
        let visited = try visits.map { visit throws(AutomationError) in try visit.get() }
        return (visited.compactMap(\.node).keyed(by: \.id), visited.flatMap(\.cut))
    }

    func snapshot(
        of app: AccessibilityElement, full: Set<AccessibilityElement.ID>, reaching target: AccessibilityElement.ID? = nil, page: AccessibilitySnapshot.Page? = nil,
        runs: [AccessibilityElement.ID: [Control.Run]] = [:]
    ) throws(AutomationError) -> AccessibilitySnapshot {
        let windows: [AccessibilityElement.ID] = app.values[.windows]?.elements ?? []
        let bars: [AccessibilityElement.ID] = app.menuBars.keys.elements.filter(full.contains)
        let inner: [AccessibilityElement.ID] = full.filter { id in !windows.contains(id) && app.menuBars[id] == nil }.sorted { first, second in first.rawValue < second.rawValue }
        let starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)] =
            windows.map { window in (window, full.contains(window) ? .window : .application, 0) } + bars.map { bar in (bar, .menu, 1) } + inner.map { scope in (scope, .window, 0) }
            + [page?.collection, target].compactMap(\.self).map { hit in (hit, .window, Int.max) }
        let (elements, truncated) = try walk(starts, page: page, scoped: Set(inner))
        switch Set(elements.values.compactMap(\.window)).isSubset(of: reconciliation.rows.map(\.number)) {
        case true: ()
        case false: refresh()
        }
        var read = AccessibilitySnapshot(
            elements: Array(elements.values), roots: windows + bars, windows: self.windows(blocking: false), documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular,
            focused: app.values[.focusedUIElement]?.element, truncated: truncated, bars: app.menuBars, full: full, runs: runs, page: page)
        read.anchors = Dictionary(
            inner.compactMap { scope in
                handleStore.owners[scope].flatMap { ref in open[ref] }.map { held in (scope, (locator: held.locator, parent: held.parent, window: held.window, title: held.title)) }
            }) { first, _ in first }
        let (described, hosts, _) = read.coverage
        let remote: [InstanceState.Window] = read.windows.filter { row in row.remote != nil && !described.contains(row.number) }
        let records: [WindowRecord] = remote.isEmpty ? [] : connection.windows()
        let served: [(id: AccessibilityElement.ID, host: AccessibilityElement.ID?)] = try remote.map { row throws(AutomationError) -> (id: AccessibilityElement.ID, host: AccessibilityElement.ID?)? in
            try row.remote.flatMap { number in InstanceState.Window.described(number, in: connection)?.owner }.map { owner throws(AutomationError) in
                try AXUIElementCreateApplication(owner).elements(.windows)
            }?.first { element in element.drawingWindow(using: records) == row.number }.map { element in (id: intern(element), host: hosts[row.number]) }
        }.compactMap(\.self)
        let (reached, cut) = try walk(served.map { entry in (entry.id, Reach.window, Int.max) }, page: page)
        let linked: [(AccessibilityElement.ID, [NSAccessibility.Attribute: AttributeValue])] = served.flatMap { entry in
            entry.host.map { host in
                [(host, [NSAccessibility.Attribute.children: AttributeValue.list(values: [.element(id: entry.id)])]), (entry.id, [NSAccessibility.Attribute.parent: AttributeValue.element(id: host)])]
            } ?? []
        }
        let links: [AccessibilityElement.ID: [NSAccessibility.Attribute: AttributeValue]] = Dictionary(linked) { first, _ in first }
        let unhosted: [AccessibilityElement.ID] = served.filter { entry in entry.host == nil }.map(\.id)
        read.elements = (read.elements + reached.values).map { element in links[element.id].map(element.merging) ?? element }
        read.roots += unhosted
        read.truncated += cut
        read.full.formUnion(unhosted)
        return read
    }

    // --- [CONTAINERS]

    func merged(_ snapshot: AccessibilitySnapshot) throws(AutomationError) -> InterfaceTree {
        reconciliation.scrolled.subtract(snapshot.full)
        let read = InterfaceTree(snapshot, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
        let changes: [InstanceEvent.Change] = read.containers.flatMap(\.controls).flatMap { (control: Control) -> [InstanceEvent.Change] in
            handleStore.controls[control.ref].map { (held: (control: Control, container: Int)) -> [InstanceEvent.Change] in
                let stated: [(changed: Bool, change: InstanceEvent.Change?)] = [
                    (held.control.value != control.value, control.value.map { value in InstanceEvent.Change.value(control: control.ref, kind: control.kind, value: value) }),
                    (
                        held.control.selected != control.selected || held.control.value != control.value,
                        control.selected.map { evidence in InstanceEvent.Change.selection(control: control.ref, kind: control.kind, evidence: evidence) }
                    ), (held.control.label != control.label, .title(control: control.ref)), (held.control.expanded != control.expanded, .expanded(control: control.ref))
                ]
                return stated.filter(\.changed).compactMap(\.change)
            } ?? []
        }
        changes.forEach(emit)
        locate(read)
        let roots: Set<AccessibilityElement.ID> = Set(snapshot.roots)
        let (contents, menuBars) = read.containers.partitioned { container in container.kind == .menuBar || container.kind == .statusItem }
        let current: [Int: Container] = contents.keyed(by: \.ref)
        let scope = { (container: Container) -> AccessibilityElement.ID? in
            Swift.sequence(first: container) { held in held.parent.flatMap { parent in parent == held.ref ? nil : current[parent] ?? self.open[parent] } }.prefix(current.count + self.open.count + 1)
                .firstNonNil { held in self.handleStore.located[held.ref].flatMap { element in snapshot.full.contains(element) ? element : nil } }
                ?? self.root(of: container.locator).flatMap { root in snapshot.full.contains(root) ? root : nil }
        }
        let fresh = OrderedDictionary(contents.filter { container in scope(container) != nil }.map { container in (container.ref, container) }) { first, _ in first }
        let opened: Set<Int> = Set(fresh.keys.filter { ref in open[ref] == nil })
        let partial: Set<AccessibilityElement.ID> = Set(contents.filter(\.truncated).compactMap(scope))
        sequence += fresh.values.contains { container in open[container.ref] != container } ? 1 : 0
        shut(
            open.values.filter { container in
                container.kind != .menu && fresh[container.ref] == nil
                    && (scope(container).map { held in !partial.contains(held) } == true || root(of: container.locator).map { root in !roots.contains(root) } ?? true)
            })
        let answers: [(Int, InstanceEvent.Answer)?] = try fresh.values.filter { container in container.prompting && secured[container.ref] == nil }.map {
            container throws(AutomationError) -> (Int, InstanceEvent.Answer)? in
            let locked: Result<Control?, AutomationError>? = container.controls.first { control in control.subrole == .secureTextField }.flatMap { field in
                handleStore.element(field.ref).map { element in Result { () throws(AutomationError) -> Control? in try element.settable(.value) ? nil : field } }
            }
            return switch locked {
            case .success(let field?)?: (container.ref, InstanceEvent.Answer(ref: field.ref, label: field.label?.text))
            case .failure(let failure)? where !failure.reason.is(\.notOpen): throw failure
            case .success(nil), .failure, nil: nil
            }
        }
        let entered: [Int: InstanceEvent.Answer] = Dictionary(uniqueKeysWithValues: answers.compactMap(\.self))
        fresh.values.filter { container in opened.contains(container.ref) || entered[container.ref] != nil }.forEach { container in
            emit(InstanceEvent.Change(opened: container, active: instance.isActive, secure: entered[container.ref]))
        }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars.merge(menuBars.map { bar in (bar.ref, bar) }) { _, read in read }
        _ = try (fresh.values.filter { container in container.kind != .menu || opened.contains(container.ref) } + menuBars).map { container throws(AutomationError) in try observe(container) }
        return read
    }

    func observe(_ container: Container) throws(AutomationError) {
        let observation = try InterfaceSnapshot(container, in: open, build: build, opener: openedBy[container.ref], after: sent[container.ref], at: .now, locator: { ref in handleStore.locators[ref] })
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    func shut(_ containers: [Container]) {
        let refs = Set(containers.map(\.ref))
        let front: Result<String?, AutomationError> =
            instance.isActive || refs.isEmpty
            ? .success(nil)
            : Result { () throws(AutomationError) -> String? in
                try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess).flatMap(ServerConnection.processDisplayName(of:))
            }
        switch front {
        case .success: ()
        case .failure(let failure): send(.failure(failure))
        }
        containers.forEach { container in emit(.closed(container: container.ref, kind: container.kind, title: container.title, front: front[case: \.success].flatMap(\.self))) }
        open.removeAll { ref, _ in refs.contains(ref) }
        refs.forEach { ref in
            sent[ref] = nil
            secured[ref] = nil
            openedBy[ref] = nil
        }
        refs.union(handleStore.controls.filter { _, held in refs.contains(held.container) }.keys).forEach { ref in
            handleStore.controls[ref] = nil
            handleStore.lists[ref] = nil
            handleStore.located[ref] = nil
            handleStore.drawn[ref] = nil
        }
        pruneHandles()
    }

    // --- [INTERFACE]

    public func interfaceChanges() throws(AutomationError) -> some AsyncSequence<InterfaceSnapshot, Never> & Sendable {
        try requireOpen()
        let reports = live.stream(
            initial: sent.keys.sorted().compactMap { ref in
                sent[ref].map { snapshot in
                    .observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: snapshot))
                }
            })
        watch(.active)
        return reports.compactMap { message in message.observation?.observation }
    }

    public func locate(_ locator: Locator) async throws(AutomationError) -> ElementReference {
        try requireOpen()
        let element = try await resolve(intern(locator.stored))
        try requireOpen()
        let reference = bind(element)
        pruneHandles()
        return switch reference {
        case let reference?: reference
        case nil: throw .init(.absent)
        }
    }

    private var interfaceReady: Bool { closed || steps == 0 }

    public func interface(_ scope: InterfaceTree.ReadScope = .application, known: InterfaceTree.CachedContainers? = nil) async throws(AutomationError) -> InterfaceTree {
        _ = await stepped.stream(initial: [()]).first { @Sendable _ in Self.stepping ? true : await self.interfaceReady }
        try requireOpen()
        watch(.active)
        _ = update()
        let cached: InterfaceTree.CachedContainers? = shifted() ? nil : known
        switch scope {
        case .application:
            let verified: Set<Locator> = cached.flatMap { cached in cached.build == build ? cached.containers : nil } ?? []
            let app: AccessibilityElement = try application()
            let kept: Set<AccessibilityElement.ID> = Set(
                open.values.filter { container in container.parent == nil && verified.contains(container.locator.stored) }.compactMap { container in handleStore.located[container.ref] }
            ).subtracting(reconciliation.scrolled)
            let unverified: Bool = bars.isEmpty || bars.values.contains { bar in !verified.contains(bar.locator.stored) }
            var read: AccessibilitySnapshot = try snapshot(of: app, full: Set(app.values[.windows]?.elements ?? []).subtracting(kept).union(unverified ? app.menuBars.keys.elements : []))
            read.recognized = try await recognizeText(in: read.coverage.drawn.filter(\.popUp).map(\.window.number), labels: cached?.labels ?? [])
            try requireOpen()
            let tree: InterfaceTree = try merged(read)
            let cursor: DesktopCursor? = instance.isActive ? await CursorController(connection: connection).currentCursor(windows: connection.windows()) : nil
            let pointer: InterfaceTree.Pointer? =
                switch (cursor?.shape, cursor?.draggingFrame ?? read.windows.first(where: { row in row.layer == DesktopCursor.draggingWindowLevel && row.onScreen })?.frame) {
                case (nil, nil): nil
                case (let shape, let dragging): InterfaceTree.Pointer(cursor: shape, draggingFrame: dragging)
                }
            return InterfaceTree(
                sequence: tree.sequence,
                containers: tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                    + open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }, located: tree.located, drawn: tree.drawn, pointer: pointer)
        case .container(let ref):
            let read: InterfaceTree? = try (open[ref] ?? bars[ref]).flatMap { within throws(AutomationError) -> InterfaceTree? in
                switch (within.kind, root(of: within.locator)) {
                case (.menu, _): try tracked(within)
                case (_, let root?):
                    try merged(snapshot(of: application(), full: [handleStore.located[within.ref] ?? root])).filter { container in container.locator.steps.starts(with: within.locator.steps) }
                case (_, nil): nil
                }
            }
            return switch read {
            case let read?: read
            case nil: throw stale(ref)
            }
        case .menu(let ref): return try await level(of: ref)
        case .rows(let ref, let from, let count):
            let end = from.addingReportingOverflow(count)
            let window: Range<Int> =
                switch (from, count, end.overflow) {
                case (0..., 0..., false): from..<end.partialValue
                case (_, _, _): throw .init(.invalidStep(field: .range, rules: [.invalidRowRange]))
                }
            let (collection, element, control, container, root) = try held(ref)
            let positions: [(bar: AXUIElement, before: Double)] = try Array(
                element.ancestors.prefix(policy.lineageLimit).prefix { ancestor in ancestor != applicationElement }.map { ancestor throws(AutomationError) in
                    try ancestor.elements(.verticalScrollBar) + ancestor.elements(.horizontalScrollBar)
                }.joined()
            ).map { bar throws(AutomationError) in try bar.value(.value)?.number.map { before in (bar: bar, before: before) } }.compactMap(\.self)
            let source: (rows: [AXUIElement], members: Range<Int>?) = try control.role == .outline ? (element.elements(.children), window) : (element.elements(.rows, in: window), nil)
            let read = try snapshot(of: application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: source.rows.map { row in intern(row) }))
            let tree = InterfaceTree(read, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            positions.compactMap { bar, before -> AutomationError? in
                switch Result(catching: { () throws(AutomationError) -> Double? in try bar.value(.value)?.number == before ? before : bar.scroll(to: before) }) {
                case .success(before): nil
                case .success(let after): AutomationError(.readBack(after.map(AttributeValue.Scalar.number)))
                case .failure(let failure): failure
                }
            }.forEach { failure in send(.failure(failure)) }
            let members: Set<AccessibilityElement.ID>? = source.members.map { window in
                let held: [AccessibilityElement.ID: AccessibilityElement] = read.elements.keyed(by: \.id)
                return Set(held[collection]?.members(in: held, paging: read.page, within: window) ?? [])
            }
            return tree.filter({ shown in shown.ref == container }, controls: { shown in members.map { members in tree.located[shown.ref].map(members.contains) == true } ?? true })
        case .text(let ref):
            let (id, element, _, container, root) = try held(ref)
            let tree = try InterfaceTree(
                snapshot(of: application(), full: [root], reaching: id, runs: [id: element.runs(of: readAvailable(element) ?? AccessibilityElement(id: id), interning: intern)]), sequence: sequence,
                windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            return tree.filter { shown in shown.ref == container }
        case .menus:
            let app: AccessibilityElement = try application()
            return try merged(snapshot(of: app, full: Set(app.menuBars.keys))).appending(drawnMenus())
        }
    }

    private func held(_ ref: Int) throws(AutomationError) -> (id: AccessibilityElement.ID, element: AXUIElement, control: Control, container: Int, root: AccessibilityElement.ID) {
        let held: (control: Control, container: Int)? = handleStore.controls[ref]
        return switch (handleStore.located[ref], handleStore.element(ref), held, held.flatMap { held in root(of: held.control.locator) }) {
        case (let id?, let element?, let held?, let root?): (id, element, held.control, held.container, root)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw stale(ref)
        }
    }
}
