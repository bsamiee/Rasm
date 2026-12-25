internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Tagged
internal import WindowServer

// --- [VALUES] --------------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension ApplicationSession.Reach {
    fileprivate var request: AccessibilityElement.Request {
        switch self {
        case .application: .windowHeader
        case .leaf: .leaf
        case .menu: .menu
        case .window: .tree
        }
    }
}

extension ApplicationSession {
    private static let discoveredSurfaceRoles: Set<NSAccessibility.Role> = [.sheet, .drawer, .popover]

    // --- [SNAPSHOTS]

    func read(_ element: AXUIElement, requesting request: AccessibilityElement.Request = .standard) async -> Result<AccessibilityElement, WindowServerError> {
        await readBatch([(element, request)])[0]
    }

    func readBatch(_ requests: [(element: AXUIElement, request: AccessibilityElement.Request)]) async -> [Result<AccessibilityElement, WindowServerError>] {
        let asked: ContinuousClock.Instant = .now
        let ids = requests.map { item in intern(item.element) }
        let profile = Dictionary(requests.map { item in (item.element, item.request) }) { first, _ in first }
        let outcomes = await accessibility.read(requests.map(\.element), requesting: { element in profile[element] ?? .tree })
        let mapped = zip(ids, outcomes).map { id, outcome in outcome.map { read in remap(read.element, source: read.attributes.handles, to: id) } }
        let owned = zip(requests, mapped).compactMap { request, outcome in request.element.process == instance.process.pid ? outcome : nil }
        let answered = owned.contains { read in read[case: \.success] != nil }
        _ = answered || owned.contains(where: { read in read[case: \.failure] == .unanswered }) ? recordAccessibilityReply(answered, asked: asked) : nil
        return mapped
    }

    private func remap(_ node: AccessibilityElement, source: [AXUIElement], to id: AccessibilityElement.ID) -> AccessibilityElement {
        let mapped = Dictionary(uniqueKeysWithValues: source.enumerated().map { slot, element in (AccessibilityElement.ID(rawValue: slot), intern(element).rawValue) })
        return AccessibilityElement(
            id: id, values: node.values.compactMapValues { value in value.referring(to: mapped) }, actions: node.actions, window: node.window, descriptions: node.descriptions, settable: node.settable,
            rows: node.rows)
    }

    func readAvailable(_ element: AXUIElement, requesting request: AccessibilityElement.Request = .standard) async throws(AutomationError) -> AccessibilityElement? {
        try await read(element, requesting: request).available(as: AutomationError.init)
    }

    func application() async throws(AutomationError) -> AccessibilityElement { try await read(applicationElement, requesting: .application).mapError(AutomationError.init).get() }

    func windows(of app: AccessibilityElement) -> OrderedSet<AccessibilityElement.ID> {
        OrderedSet((app.values[.windows]?.elements ?? []) + reconciliation.notifiedWindows.values.map { element in intern(element) })
    }

    func walk(
        _ starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?, preferNewSurfaces: Bool = false, trees: Int = 1
    ) async throws(AutomationError) -> (
        elements: [AccessibilityElement.ID: AccessibilityElement], headers: Set<AccessibilityElement.ID>, truncated: [AccessibilityElement.ID], prioritized: Set<AccessibilityElement.ID>
    ) {
        let (budget, isLimitless) = policy.walkBudget.multipliedReportingOverflow(by: trees)
        var walk = Walk<AccessibilityElement>(from: starts, budget: isLimitless ? .max : budget, patience: accessibility.policy.circuitBreakerFailureThreshold, prefersNewSurfaces: preferNewSurfaces)
        while let wave = try await visit(walk.next(isStopped: Task.isCancelled), page: page, room: walk.room) {
            walk.record(wave.answers, unanswered: wave.unanswered, asked: wave.asked) { node in node.values[.parent]?.element }
        }
        reconciliation.walked.merge(Task.isCancelled ? [:] : walk.stamped) { _, latest in latest }
        await completeWebContent(of: walk.elements.values)
        return (walk.elements, walk.headers, walk.truncated, walk.prioritized)
    }

    private func visit(
        _ visits: [Walk<AccessibilityElement>.Visit], page: AccessibilitySnapshot.Page?, room: Int
    ) async throws(AutomationError) -> (answers: [(visit: Walk<AccessibilityElement>.Visit, reading: Walk<AccessibilityElement>.Reading)], unanswered: Int, asked: ContinuousClock.Instant)? {
        switch visits.isEmpty {
        case true: return nil
        case false:
            let resolvable = visits.compactMap { visit in handleStore.handles[visit.id].map { element in (visit: visit, element: element) } }
            let asked: ContinuousClock.Instant = .now
            let batch = await readBatch(resolvable.map { item in (item.element, item.visit.reach.request) })
            switch batch.lazy.compactMap({ result in result[case: \.failure] }).first(where: { failure in failure.is(\.privacy) || failure[case: \.accessibility]?.code == .apiDisabled }) {
            case let denied?: throw AutomationError(denied)
            case nil: ()
            }
            let capacity = max(0, room - resolvable.count)
            let remote = zip(resolvable, batch).compactMap { item, result in
                result[case: \.success].flatMap { node in
                    reached(item.visit, node).reach == .window && node.role == .webAreaRole && item.element.isRemoteWebContent ? (id: item.visit.id, element: item.element) : nil
                }
            }
            let searches = await accessibility.access(remote.map(\.element)) { target throws(WindowServerError) in
                try target.nativeSearch([.anyTypeSearchKey], limit: capacity, visibleOnly: true) ?? []
            }
            let found: [AccessibilityElement.ID: Result<[AXUIElement], WindowServerError>] = Dictionary(zip(remote, searches).map { item, search in (item.id, search) }) { first, _ in first }
            let answers = zip(resolvable, batch).map { item, result in (visit: item.visit, reading: reading(of: result, at: item.visit, found: found[item.visit.id], capacity: capacity, page: page)) }
            return (answers, batch.count { result in result[case: \.failure]?.isUnanswered == true }, asked)
        }
    }

    private func reached(_ visit: Walk<AccessibilityElement>.Visit, _ node: AccessibilityElement) -> (reach: Reach, depth: Int) {
        switch (visit.reach, node.role) {
        case (.menu, let role?) where !menuRoles.contains(role): (.window, .max)
        case (.menu, _), (.window, _), (.leaf, _), (.application, _): (visit.reach, visit.depth)
        }
    }

    private func reading(
        of result: Result<AccessibilityElement, WindowServerError>, at visit: Walk<AccessibilityElement>.Visit, found: Result<[AXUIElement], WindowServerError>?, capacity: Int,
        page: AccessibilitySnapshot.Page?
    ) -> Walk<AccessibilityElement>.Reading {
        switch result {
        case .failure(let failure) where failure == .notOpen || failure.isAbsent: return .init()
        case .failure: return .init(truncated: [visit.parent ?? visit.id])
        case .success(let node):
            let (reach, depth) = reached(visit, node)
            let hits = found?[case: \.success] ?? []
            let visible = hits.map(intern).filter { child in child != node.id }
            let (children, below): ([AccessibilityElement.ID], Reach)
            switch reach {
            case .window where visit.parent != nil && node.role == .menu: return .init()
            case .application: (children, below) = ([], .application)
            case .leaf: (children, below) = ([], .leaf)
            case .window where node.role == .menuBar || node.role == .menuBarItem: (children, below) = (node.elementChildren, .menu)
            case .window where !visible.isEmpty: (children, below) = (visible, .leaf)
            case .window: (children, below) = (node.children(paging: page), .window)
            case .menu: (children, below) = (depth > 0 ? node.elementChildren : [], .menu)
            }
            let isCut =
                switch found {
                case .failure(let failure)?: failure[case: \.accessibility] == nil
                case .success?: hits.count == capacity && !hits.isEmpty
                case nil: false
                }
            let isSurface = node.role.map(Self.discoveredSurfaceRoles.contains) == true
            let above = (node.values[.parent]?.elements ?? []) + (isSurface ? node.values[.window]?.elements ?? [] : [])
            let climb = reach == .menu || node.role == .window ? [] : above.filter { parent in parent != node.id && handleStore.handles[parent] != applicationElement }
            return .init(
                node: visible.isEmpty ? node : node.merging([.children: .list(values: visible.map(AttributeValue.element(id:)))]), depth: reach == .application ? nil : depth,
                next: climb.map { parent in .init(id: parent, parent: nil, reach: .application, depth: 0) }
                    + children.map { child in .init(id: child, parent: node.id, reach: below, depth: depth - 1) }, truncated: isCut ? [node.id] : [],
                isNewSurface: isSurface && visit.parent != nil && handleStore.owners[node.id].flatMap { ref in open[ref] } == nil)
        }
    }

    func snapshot(
        of app: AccessibilityElement, full: Set<AccessibilityElement.ID>, reaching target: AccessibilityElement.ID? = nil, page: AccessibilitySnapshot.Page? = nil,
        runs: [AccessibilityElement.ID: [Control.Run]] = [:], recognizing labels: Set<String>? = nil, preferNewSurfaces: Bool = false
    ) async throws(AutomationError) -> AccessibilitySnapshot {
        let windows = self.windows(of: app)
        let bars: [AccessibilityElement.ID] = app.menuBars.keys.elements.filter(full.contains)
        let inner: [AccessibilityElement.ID] = full.filter { id in !windows.contains(id) && app.menuBars[id] == nil }.sorted { first, second in first.rawValue < second.rawValue }
        let starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)] =
            windows.filter(full.contains).map { window in (window, .window, 0) } + bars.map { bar in (bar, .menu, 1) } + inner.map { scope in (scope, .window, 0) }
            + [page?.collection, target].compactMap(\.self).map { hit in (hit, .window, Int.max) }
        let walked = try await walk(starts, page: page, preferNewSurfaces: preferNewSurfaces)
        let effectiveFull = walked.prioritized.isEmpty ? full : walked.prioritized
        let effectiveHeaders = walked.prioritized.isEmpty ? walked.headers : walked.headers.union(full.subtracting(walked.prioritized))
        switch Set(walked.elements.values.compactMap(\.window)).isSubset(of: reconciliation.rows.map(\.number)) {
        case true: ()
        case false: refresh()
        }
        let read = AccessibilitySnapshot(
            elements: Array(walked.elements.values), roots: windows.elements + bars, windows: self.windows(blocking: false), documents: Array(openCommandDocuments),
            regular: instance.activationPolicy == .regular, focused: app.values[.focusedUIElement]?.element, truncated: walked.truncated, bars: app.menuBars,
            listedWindows: app.values[.windows]?.list.map { _ in Set(windows) }, full: effectiveFull, headers: effectiveHeaders, prioritized: !walked.prioritized.isEmpty, runs: runs, page: page)
        let (described, hosts, _) = read.coverage(within: policy.windowFrameMatchTolerance)
        let remote: [InstanceState.Window] = read.windows.filter { row in row.remote != nil && !described.contains(row.number) && (row.container == nil || hosts[row.number] != nil) }
        let records: IdentifiedArrayOf<WindowRecord> = remote.isEmpty ? [] : connection.windows()
        let servedElements: [(handle: AXElementHandle, host: AccessibilityElement.ID?)] =
            (try await remote.concurrentMap { [connection, accessibility] row async throws(AutomationError) -> (handle: AXElementHandle, host: AccessibilityElement.ID?)? in
                let owner = row.remote.flatMap { number in InstanceState.Window.described(number, in: connection)?.owner }
                return switch owner {
                case let owner?:
                    try await AutomationError.catching { () async throws(any Error) -> (handle: AXElementHandle, host: AccessibilityElement.ID?)? in
                        try await accessibility.access(AXUIElementCreateApplication(owner)) { application throws(WindowServerError) -> (handle: AXElementHandle, host: AccessibilityElement.ID?)? in
                            try application.windows().first { element in element.drawingWindow(using: records) == row.number }.map { element in (AXElementHandle(element), hosts[row.number]) }
                        }
                    }
                case nil: nil
                }
            }).compactMap(\.self)
        let served: [(id: AccessibilityElement.ID, host: AccessibilityElement.ID?)] = servedElements.map { entry in (id: intern(entry.handle.element), host: entry.host) }
        let remoteWalked = try await walk(served.map { entry in (entry.id, Reach.window, Int.max) }, page: page)
        let linked: [(AccessibilityElement.ID, [NSAccessibility.Attribute: AttributeValue])] = served.flatMap { entry in
            entry.host.map { host in
                [(host, [NSAccessibility.Attribute.children: AttributeValue.list(values: [.element(id: entry.id)])]), (entry.id, [NSAccessibility.Attribute.parent: AttributeValue.element(id: host)])]
            } ?? []
        }
        let links: [AccessibilityElement.ID: [NSAccessibility.Attribute: AttributeValue]] = Dictionary(linked) { first, _ in first }
        let unhosted: [AccessibilityElement.ID] = served.filter { entry in entry.host == nil }.map(\.id)
        let linkedElements = (read.elements + remoteWalked.elements.values).map { element in links[element.id].map(element.merging) ?? element }
        let anchors: [AccessibilityElement.ID: AccessibilitySnapshot.Anchor] = Dictionary(
            linkedElements.compactMap { element in
                handleStore.owners[element.id].flatMap { ref in open[ref] }.flatMap { held in
                    held.kind == .menu ? nil : (element.id, AccessibilitySnapshot.Anchor(locator: held.locator, parent: held.parent, window: held.window, title: held.title))
                }
            }
        ) { first, _ in first }
        let assembled = AccessibilitySnapshot(
            elements: linkedElements, roots: read.roots + unhosted, windows: read.windows, documents: read.documents, regular: read.regular, focused: read.focused,
            truncated: read.truncated + remoteWalked.truncated, bars: read.bars, listedWindows: read.listedWindows, full: read.full.union(unhosted), headers: read.headers.union(remoteWalked.headers),
            prioritized: read.prioritized, runs: read.runs, page: read.page, anchors: anchors)
        let recognized: [CGWindowID: [RecognizedText]] =
            switch labels {
            case let labels?: try await recognizeText(in: assembled.coverage(within: policy.windowFrameMatchTolerance).drawn.filter(\.popUp).map(\.window.number), labels: labels)
            case nil: [:]
            }
        return assembled.with { snapshot in snapshot.recognized = recognized }
    }

    // --- [CONTAINERS]

    func hasOpenMenus() -> Bool { open.values.contains { container in container.kind == .menu } }

    func merged(_ snapshot: AccessibilitySnapshot) async throws(AutomationError) -> InterfaceTree {
        reconciliation.scrolled.subtract(snapshot.full)
        let read = InterfaceTree(snapshot, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
        let restated: [(held: Control, read: Control)] = read.containers.flatMap(\.controls).compactMap { control in handleStore.controls[control.ref].map { held in (held.control, control) } }
        let changes: [InstanceEvent.Change] = restated.flatMap { (held: Control, read: Control) -> [InstanceEvent.Change] in
            let value: InstanceEvent.Change? = held.value == read.value ? nil : read.value.map { value in .value(control: read.ref, kind: read.kind, value: value) }
            let selection: InstanceEvent.Change? =
                held.selected == read.selected && held.value == read.value ? nil : read.selected.map { evidence in .selection(control: read.ref, kind: read.kind, evidence: evidence) }
            return [value, selection].compactMap(\.self)
        }
        let signals: [Signal] = restated.flatMap { (held: Control, read: Control) -> [Signal] in
            let label: Signal? = held.label == read.label ? nil : .retitled(control: read.ref)
            let expansion: Signal? = held.expanded == read.expanded ? nil : .expanded(control: read.ref)
            return [label, expansion].compactMap(\.self)
        }
        changes.forEach(emit)
        signals.map(Message.signal).forEach(send)
        locate(read)
        let (contents, menuBars) = read.containers.partitioned { container in container.kind == .menuBar || container.kind == .statusItem }
        let current: [Int: Container] = contents.keyed(by: \.ref)
        let scope = { (container: Container) -> AccessibilityElement.ID? in
            Swift.sequence(first: container) { held in held.parent.flatMap { parent in parent == held.ref ? nil : current[parent] ?? self.open[parent] } }.prefix(current.count + self.open.count + 1)
                .firstNonNil { held in self.handleStore.located[held.ref].flatMap { element in snapshot.full.contains(element) ? element : nil } }
                ?? self.root(of: container.locator).flatMap { root in snapshot.full.contains(root) ? root : nil }
        }
        let fresh = OrderedDictionary(contents.filter { container in scope(container) != nil }.map { container in (container.ref, container) }) { first, _ in first }
        let opened: Set<Int> = Set(fresh.keys.filter { ref in open[ref] == nil })
        let partial = Set(contents.filter(\.truncated).compactMap(scope)).union(snapshot.truncated).union(snapshot.headers)
        let complete = snapshot.full.subtracting(partial)
        sequence += fresh.values.contains { container in open[container.ref] != container } ? 1 : 0
        let listed = snapshot.listedWindows ?? []
        let departed = snapshot.listedWindows.map { listed in reconciliation.listedWindows.subtracting(listed) } ?? []
        let existingWindows = Set(snapshot.windows.map(\.number))
        shut(
            open.values.filter { container in
                let id = handleStore.located[container.ref]
                let vanished = !departed.isDisjoint(with: [id, root(of: container.locator)].compactMap(\.self)) && container.window.map(existingWindows.contains) != true
                let scoped = id.map(listed.contains) == true ? id.map(complete.contains) == true : scope(container).map(complete.contains) == true
                return container.kind != .menu && current[container.ref] == nil && (vanished || scoped)
            })
        reconciliation.listedWindows = snapshot.listedWindows ?? reconciliation.listedWindows
        let secureChecks: [(container: Int, field: Control, element: AXUIElement)] = fresh.values.filter { container in container.prompting && secured[container.ref] == nil }.compactMap { container in
            container.controls.first { control in control.subrole == .secureTextField }.flatMap { field in handleStore.element(field.ref).map { element in (container.ref, field, element) } }
        }
        let secureReads = await accessibility.access(secureChecks.map(\.element)) { target throws(WindowServerError) in try target.isSettable(.value) }
        let answers: [(Int, InstanceEvent.Answer)?] = try zip(secureChecks, secureReads).map { check, read throws(AutomationError) -> (Int, InstanceEvent.Answer)? in
            switch read {
            case .success(true): nil
            case .success(false): (check.container, InstanceEvent.Answer(ref: check.field.ref, label: check.field.label?.text))
            case .failure(let failure) where failure == .notOpen || failure == .noSuchProcess || failure.isAbsent || failure.isUnanswered: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let entered: [Int: InstanceEvent.Answer] = Dictionary(uniqueKeysWithValues: answers.compactMap(\.self))
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars.merge(menuBars.map { bar in (bar.ref, bar) }) { _, read in read }
        let blocking = state.running?.status.is(\.unresponsive) == true
        let windowsChanged = !Set(fresh.values.compactMap(\.window)).isSubset(of: reconciliation.rows.map(\.number)) || windows(blocking: blocking) != state.running?.windows
        _ = windowsChanged ? refresh() : nil
        fresh.values.filter { container in opened.contains(container.ref) || entered[container.ref] != nil }.forEach { container in
            emit(InstanceEvent.Change(opened: container, active: instance.isActive, secure: entered[container.ref]))
        }
        _ = try (fresh.values.filter { container in container.kind != .menu || opened.contains(container.ref) } + menuBars).map { container throws(AutomationError) in try observe(container) }
        return InterfaceTree(sequence: sequence, containers: read.containers, located: read.located, drawn: read.drawn, pointer: read.pointer)
    }

    func observe(_ container: Container) throws(AutomationError) {
        let observation = try InterfaceSnapshot(container, in: open, build: build, opener: openedBy[container.ref], after: sent[container.ref], at: .now, locator: { ref in handleStore.locators[ref] })
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    func shut(_ containers: [Container]) {
        let closed = OrderedSet(containers.map(\.ref)).compactMap { ref in open[ref] }
        let refs = Set(closed.map(\.ref))
        switch refs.isEmpty {
        case true: return pruneHandles()
        case false: ()
        }
        open.removeAll { ref, _ in refs.contains(ref) }
        let front: Result<String?, AutomationError> =
            instance.isActive
            ? .success(nil) : Result { () throws(AutomationError) -> String? in try AutomationError.catching { try ProcessSerial.frontProcess() }.flatMap(ServerConnection.processDisplayName(of:)) }
        switch front {
        case .success: ()
        case .failure(let failure): send(.failure(failure))
        }
        closed.forEach { container in emit(.closed(container: container.ref, kind: container.kind, title: container.title, front: front[case: \.success].flatMap(\.self))) }
        refs.forEach { ref in
            sent[ref] = nil
            secured[ref] = nil
            openedBy[ref] = nil
        }
        let removedControls = refs.union(handleStore.controls.filter { _, held in refs.contains(held.container) }.keys)
        removedControls.forEach { ref in
            handleStore.controls[ref] = nil
            handleStore.lists[ref] = nil
            handleStore.located[ref] = nil
            handleStore.drawn[ref] = nil
        }
        handleStore.optionOwners = handleStore.optionOwners.filter { _, owner in !refs.contains(owner.container) && !removedControls.contains(owner.control) }
        pruneHandles()
        _ = closed.contains { container in container.kind != .menu } ? refresh() : nil
    }

    // --- [QUERIES]

    public func interfaceChanges() async throws(AutomationError) -> some AsyncSequence<InterfaceSnapshot, Never> & Sendable {
        try requireOpen()
        let reports = live.stream(
            initial: sent.keys.sorted().compactMap { ref in
                sent[ref].map { snapshot in
                    .observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: snapshot))
                }
            })
        await watch(.active)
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
        case nil: throw .absent
        }
    }

    public func interface(_ scope: InterfaceTree.ReadScope = .application, known: InterfaceTree.CachedContainers? = nil) async throws(AutomationError) -> InterfaceTree {
        _ = await stepped.stream(initial: [()]).first { @Sendable _ in Self.stepping ? true : await self.interfaceReady }
        try requireOpen()
        await watch(.active)
        _ = await update(reconciling: known != nil && !absorbed)
        let isCompleted = await webContentCompleted()
        let cached: InterfaceTree.CachedContainers? =
            switch (scope, known) {
            case (.application, let known?): await shifted() || isCompleted ? nil : known
            case (_, _): nil
            }
        switch scope {
        case .application:
            let verified: Set<Locator> = cached.flatMap { cached in cached.build == build ? cached.containers : nil } ?? []
            let app: AccessibilityElement = try await application()
            let kept: Set<AccessibilityElement.ID> = Set(
                open.values.filter { container in container.parent == nil && verified.contains(container.locator.stored) }.compactMap { container in handleStore.located[container.ref] }
            ).subtracting(reconciliation.scrolled)
            let unverified: Bool = bars.isEmpty || bars.values.contains { bar in !verified.contains(bar.locator.stored) }
            let read: AccessibilitySnapshot = try await snapshot(
                of: app, full: Set(windows(of: app)).subtracting(kept).union(unverified ? app.menuBars.keys.elements : []), recognizing: cached?.labels ?? [])
            try requireOpen()
            let tree: InterfaceTree = try await merged(read)
            let dragged = read.windows.first { row in row.layer == DesktopCursor.draggingWindowLevel && row.onScreen }?.frame
            let cursor: DesktopCursor? = instance.isActive ? await connection.desktopCursor(dragging: dragged) : nil
            let pointer: InterfaceTree.Pointer? =
                switch (cursor?.shape, cursor?.draggingFrame ?? dragged) {
                case (nil, nil): nil
                case (let shape, let dragging): InterfaceTree.Pointer(cursor: shape, draggingFrame: dragging)
                }
            return InterfaceTree(
                sequence: tree.sequence,
                containers: tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                    + open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }, located: tree.located, drawn: tree.drawn, pointer: pointer)
        case .container(let ref):
            let read: InterfaceTree? =
                switch open[ref] ?? bars[ref] {
                case let within?:
                    switch (within.kind, root(of: within.locator)) {
                    case (.menu, _): try await tracked([within])
                    case (_, let root?):
                        try await merged(try await snapshot(of: try await application(), full: [handleStore.located[within.ref] ?? root])).filter { container in
                            container.locator.steps.starts(with: within.locator.steps)
                        }
                    case (_, nil): nil
                    }
                case nil: nil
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
                case (_, _, _): throw .invalidStep(field: .range, rules: [.invalidRowRange])
                }
            let (collection, element, control, container, root) = try held(ref)
            let worker = try worker(for: element)
            let (positions, rows): ([(bar: AXElementHandle, before: Double)], [AXElementHandle]) = try await AutomationError.catching {
                try await worker.access(element) { [applicationElement, limit = policy.lineageLimit] target in
                    Result { () throws(AutomationError) -> ([(bar: AXElementHandle, before: Double)], [AXElementHandle]) in
                        let positions: [(bar: AXElementHandle, before: Double)] = try Array(
                            target.ancestors.prefix(limit).prefix { ancestor in ancestor != applicationElement }.map { ancestor throws(AutomationError) -> [AXUIElement] in
                                let read = try ancestor.readAttributes([.verticalScrollBar, .horizontalScrollBar])
                                return read.elements(.verticalScrollBar) + read.elements(.horizontalScrollBar)
                            }.joined()
                        ).map { bar throws(AutomationError) in try bar.value(.value)?.number.map { before in (bar: AXElementHandle(bar), before: before) } }.compactMap(\.self)
                        let rows: [AXElementHandle] = try
                            (control.role == .outline ? target.elements(.children) : control.role == .list ? target.elements(.children, in: window) : target.elements(.rows, in: window)).map(
                                AXElementHandle.init)
                        return (positions, rows)
                    }
                }
            }.get()
            let source: (rows: [AXElementHandle], members: Range<Int>?) = control.role == .outline ? (rows, window) : (rows, nil)
            let read = try await snapshot(
                of: try await application(), full: [handleStore.located[container] ?? root],
                page: AccessibilitySnapshot.Page(collection: collection, rows: source.rows.map { row in intern(row.element) }))
            let tree = InterfaceTree(read, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            let restoring = await Result { () async throws(WindowServerError) -> [AutomationError] in
                try await worker.perform {
                    positions.compactMap { bar, before -> AutomationError? in
                        switch Result(catching: { () throws(AutomationError) -> Double? in try bar.element.value(.value)?.number == before ? before : bar.element.scroll(to: before) }) {
                        case .success(before): nil
                        case .success(let after): AutomationError.readBack(after.map(AttributeValue.Scalar.number))
                        case .failure(let failure): failure
                        }
                    }
                }
            }
            let scrollFailures: [AutomationError] =
                switch (positions.isEmpty, restoring) {
                case (true, _): []
                case (false, .success(let failures)): failures
                case (false, .failure(let failure)): [AutomationError(failure)]
                }
            scrollFailures.forEach { failure in send(.failure(failure)) }
            let members: Set<AccessibilityElement.ID>? = source.members.map { window in
                let held: [AccessibilityElement.ID: AccessibilityElement] = read.elements.keyed(by: \.id)
                return Set(held[collection]?.members(in: held, paging: read.page, within: window) ?? [])
            }
            return tree.filter({ shown in shown.ref == container }, controls: { shown in members.map { members in tree.located[shown.ref].map(members.contains) == true } ?? true })
        case .text(let ref):
            let (id, element, _, container, root) = try held(ref)
            let shown = try await readAvailable(element) ?? AccessibilityElement(id: id)
            let worker = try worker(for: element)
            let rawRuns: (runs: [Control.Run], handles: [AXUIElement]) = try await AutomationError.catching {
                try await worker.access(element) { target in Result { () throws(AutomationError) in try target.runs(of: shown) } }
            }.get()
            let mapped = Dictionary(uniqueKeysWithValues: rawRuns.handles.enumerated().map { slot, handle in (AccessibilityElement.ID(rawValue: slot), intern(handle).rawValue) })
            let runs = rawRuns.runs.map { run in Control.Run(range: run.range, text: run.text, attributes: run.attributes.compactMapValues { value in value.referring(to: mapped) }, frame: run.frame) }
            let tree = InterfaceTree(
                try await snapshot(of: try await application(), full: [handleStore.located[container] ?? root], reaching: id, runs: [id: runs]), sequence: sequence,
                windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            return tree.filter { shown in shown.ref == container }
        case .menus:
            let app: AccessibilityElement = try await application()
            return try await merged(try await snapshot(of: app, full: Set(app.menuBars.keys))).filter { container in
                container.kind == .menuBar || container.kind == .statusItem || container.kind == .menu
            }.appending(try await drawnMenus())
        }
    }

    private var interfaceReady: Bool { closed || steps == 0 }

    private func held(_ ref: Int) throws(AutomationError) -> (id: AccessibilityElement.ID, element: AXUIElement, control: Control, container: Int, root: AccessibilityElement.ID) {
        let held: (control: Control, container: Int)? = handleStore.controls[ref]
        return switch (handleStore.located[ref], handleStore.element(ref), held, held.flatMap { held in root(of: held.control.locator) }) {
        case (let id?, let element?, let held?, let root?): (id, element, held.control, held.container, root)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw stale(ref)
        }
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

    fileprivate func appending(_ other: Self?) -> Self {
        other.map { other in
            InterfaceTree(
                sequence: sequence, containers: containers + other.containers, located: located.merging(other.located) { _, read in read }, drawn: drawn.merging(other.drawn) { _, read in read },
                pointer: pointer)
        } ?? self
    }
}
