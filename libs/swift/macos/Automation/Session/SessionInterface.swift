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
internal import Processes
internal import Tagged
internal import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]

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

    enum Reach: Sendable {
        case application
        case leaf
        case window
        case menu

        fileprivate var rank: Int {
            switch self {
            case .application: 0
            case .leaf: 1
            case .menu: 2
            case .window: 3
            }
        }

        fileprivate var request: AXElementRequest {
            switch self {
            case .application: .windowHeader
            case .menu: .menu
            case .leaf, .window: .tree
            }
        }
    }

    private struct WalkEntry: Sendable {
        let id: AccessibilityElement.ID
        let parent: AccessibilityElement.ID?
        let reach: Reach
        let depth: Int
    }

    // --- [SNAPSHOTS]

    func read(_ element: AXUIElement, requesting request: AXElementRequest = .standard) async -> (answer: AXError, element: AccessibilityElement) {
        await readBatch([(element, request)]).first ?? (.invalidUIElement, AccessibilityElement(id: intern(element)))
    }

    func readBatch(_ requests: [(element: AXUIElement, request: AXElementRequest)]) async -> [(answer: AXError, element: AccessibilityElement)] {
        switch requests.isEmpty {
        case true: return []
        case false:
            let asked: ContinuousClock.Instant = .now
            let ids = requests.map { item in intern(item.element) }
            let profile = Dictionary(requests.map { item in (item.element, item.request) }) { first, _ in first }
            let outcomes = await axWorkers.readElements(requests.map(\.element), requesting: { element in profile[element] ?? .tree })
            let mapped: [(answer: AXError, element: AccessibilityElement)] = zip(ids, outcomes).map { id, outcome in
                let (answer, read): (AXError, AccessibilityElement) =
                    switch outcome {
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
                return (answer, read)
            }
            let anySuccess = mapped.contains { item in item.answer == .success }
            let anyUnanswered = mapped.contains { item in item.answer == .cannotComplete }
            reconciliation.unanswered = anySuccess ? nil : anyUnanswered ? (reconciliation.unanswered ?? asked) : reconciliation.unanswered
            return mapped
        }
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

    func readAvailable(_ element: AXUIElement, requesting request: AXElementRequest = .standard) async throws(AutomationError) -> AccessibilityElement? {
        let (answer, shown) = await read(element, requesting: request)
        return answer == .invalidUIElement ? nil : try element.answered(answer, shown)
    }

    func application() async throws(AutomationError) -> AccessibilityElement {
        let (answer, app) = await read(applicationElement, requesting: .application)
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
        _ starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?
    ) async throws(AutomationError) -> (elements: [AccessibilityElement.ID: AccessibilityElement], truncated: [AccessibilityElement.ID]) {
        let top: AccessibilityElement.ID = intern(applicationElement)
        let initial = starts.map { start in WalkEntry(id: start.id, parent: nil, reach: start.reach, depth: start.depth) }
        return try await walkWave(frontier: initial, elements: [:], expanded: [:], truncated: [], top: top, page: page)
    }

    private func walkWave(
        frontier: [WalkEntry], elements: [AccessibilityElement.ID: AccessibilityElement], expanded: [AccessibilityElement.ID: Int], truncated: [AccessibilityElement.ID], top: AccessibilityElement.ID,
        page: AccessibilitySnapshot.Page?, unanswered: Int = 0
    ) async throws(AutomationError) -> (elements: [AccessibilityElement.ID: AccessibilityElement], truncated: [AccessibilityElement.ID]) {
        let merged = frontier.reduce(into: OrderedDictionary<AccessibilityElement.ID, WalkEntry>()) { table, entry in
            switch table[entry.id] {
            case let prior? where (prior.reach.rank, prior.depth) >= (entry.reach.rank, entry.depth): ()
            default: table[entry.id] = entry
            }
        }
        let eligible = merged.values.filter { entry in elements[entry.id] == nil || (entry.reach != .application && (expanded[entry.id].map { $0 < entry.depth } ?? true)) }
        let room = max(0, policy.walkBudget - elements.count)
        let stalled = unanswered >= AXWorkerPolicy.default.circuitBreakerFailureThreshold
        switch (eligible.isEmpty, Task.isCancelled || stalled, room) {
        case (true, _, _): return (elements, truncated)
        case (_, true, _), (_, _, ...0): return (elements, truncated + eligible.map { entry in entry.parent ?? entry.id })
        case (false, false, _):
            let wave = Array(eligible.prefix(room))
            let overflow = Array(eligible.dropFirst(room))
            let resolvable = wave.compactMap { entry in handleStore.handles[entry.id].map { element in (entry: entry, element: element) } }
            let asked: ContinuousClock.Instant = .now
            let batch = await readBatch(resolvable.map { item in (item.element, item.entry.reach.request) })
            let denied = zip(resolvable, batch).first { _, result in result.answer == .apiDisabled }
            switch denied {
            case (let item, _)?: throw item.element.failure(.apiDisabled)
            case nil: ()
            }
            let capacity = max(0, policy.walkBudget - elements.count - resolvable.count)
            let remoteQueries: [(id: AccessibilityElement.ID, handle: AXElementHandle)] = zip(resolvable, batch).compactMap { item, result in
                let reach: Reach =
                    switch (item.entry.reach, result.element.role) {
                    case (.menu, let role?) where !menuRoles.contains(role): .window
                    default: item.entry.reach
                    }
                return result.answer == .success && reach == .window && result.element.role == .webAreaRole && item.element.isRemoteWebContent ? (item.entry.id, AXElementHandle(item.element)) : nil
            }
            let remoteResults: [AccessibilityElement.ID: (answer: AXError, elements: [AXElementHandle])] =
                remoteQueries.isEmpty
                ? [:]
                : Dictionary(
                    await remoteQueries.concurrentMap { [axWorkers] query -> (AccessibilityElement.ID, (answer: AXError, elements: [AXElementHandle])) in
                        let worker = query.handle.element.process.flatMap { pid in Result { () throws(WindowServerError) in try axWorkers.worker(for: pid) }[case: \.success] }
                        let searched: (answer: AXError, elements: [AXElementHandle]) =
                            switch worker {
                            case let worker?:
                                (await worker.access(query.handle.element) { target in target.nativeSearch([.anyTypeSearchKey], limit: capacity, visibleOnly: true) }.value).map { found in
                                    (found.answer, found.elements.map(AXElementHandle.init))
                                } ?? (.cannotComplete, [])
                            case nil: (.invalidUIElement, [])
                            }
                        return (query.id, searched)
                    }
                ) { first, _ in first }
            let settled = zip(resolvable, batch).reduce(into: (elements: elements, expanded: expanded, truncated: truncated, next: [WalkEntry]())) { acc, pair in
                let (item, result) = pair
                switch result.answer {
                case .success:
                    let node = result.element
                    let (reach, depth): (Reach, Int) =
                        switch (item.entry.reach, node.role) {
                        case (.menu, let role?) where !menuRoles.contains(role): (.window, .max)
                        case (.menu, _), (.window, _), (.leaf, _), (.application, _): (item.entry.reach, item.entry.depth)
                        }
                    let remote = remoteResults[item.entry.id]
                    let visible: [AccessibilityElement.ID] = remote?.answer == .success ? (remote?.elements ?? []).map { child in intern(child.element) }.filter { child in child != node.id } : []
                    let stored: AccessibilityElement = visible.isEmpty ? node : node.merging([.children: .list(values: visible.map(AttributeValue.element(id:)))])
                    let expansion: (children: [AccessibilityElement.ID], below: Reach)? =
                        switch reach {
                        case .window where item.entry.parent != nil && node.role == .menu: nil
                        case .application: ([], .application)
                        case .leaf: ([], .leaf)
                        case .window where node.role == .menuBar || node.role == .menuBarItem: (node.elementChildren, .menu)
                        case .window where !visible.isEmpty: (visible, .leaf)
                        case .window: (node.children(paging: page), .window)
                        case .menu where depth > 0: (node.elementChildren, .menu)
                        case .menu: ([], .menu)
                        }
                    switch expansion {
                    case (let children, let below)?:
                        acc.elements[node.id] = stored
                        _ = reach != .application ? acc.expanded.updateValue(max(acc.expanded[node.id] ?? -1, depth), forKey: node.id) : nil
                        _ = reach != .application ? reconciliation.walked.updateValue(asked, forKey: node.id) : nil
                        let ancestors: [AccessibilityElement.ID] =
                            (node.values[.parent]?.elements ?? []) + (node.role == .sheet || node.role == .popover || node.role == .drawer ? (node.values[.window]?.elements ?? []) : [])
                        let climb = ancestors.filter { parent in reach != .menu && node.role != .window && parent != top && parent != node.id && acc.elements[parent] == nil }.map { parent in
                            WalkEntry(id: parent, parent: nil, reach: .application, depth: 0)
                        }
                        acc.next.append(contentsOf: climb + children.map { child in WalkEntry(id: child, parent: node.id, reach: below, depth: depth - 1) })
                        acc.truncated.append(contentsOf: remote?.answer == .success && remote?.elements.count == capacity ? [node.id] : [])
                    case nil: ()
                    }
                case .cannotComplete: acc.truncated.append(item.entry.parent ?? item.entry.id)
                default: ()
                }
            }
            let failedCount = batch.count { result in result.answer == .cannotComplete }
            return try await walkWave(
                frontier: settled.next, elements: settled.elements, expanded: settled.expanded, truncated: settled.truncated + overflow.map { entry in entry.parent ?? entry.id }, top: top, page: page,
                unanswered: unanswered + failedCount)
        }
    }

    func snapshot(
        of app: AccessibilityElement, full: Set<AccessibilityElement.ID>, reaching target: AccessibilityElement.ID? = nil, page: AccessibilitySnapshot.Page? = nil,
        runs: [AccessibilityElement.ID: [Control.Run]] = [:]
    ) async throws(AutomationError) -> AccessibilitySnapshot {
        let windows: [AccessibilityElement.ID] = app.values[.windows]?.elements ?? []
        let bars: [AccessibilityElement.ID] = app.menuBars.keys.elements.filter(full.contains)
        let inner: [AccessibilityElement.ID] = full.filter { id in !windows.contains(id) && app.menuBars[id] == nil }.sorted { first, second in first.rawValue < second.rawValue }
        let starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)] =
            windows.map { window in (window, full.contains(window) ? .window : .application, 0) } + bars.map { bar in (bar, .menu, 1) } + inner.map { scope in (scope, .window, 0) }
            + [page?.collection, target].compactMap(\.self).map { hit in (hit, .window, Int.max) }
        let (elements, truncated) = try await walk(starts, page: page)
        switch Set(elements.values.compactMap(\.window)) == Set(reconciliation.rows.map(\.number)) {
        case true: ()
        case false: refresh()
        }
        var read = AccessibilitySnapshot(
            elements: Array(elements.values), roots: windows + bars, windows: self.windows(blocking: false), documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular,
            focused: app.values[.focusedUIElement]?.element, truncated: truncated, bars: app.menuBars, full: full, runs: runs, page: page)
        let (described, hosts, _) = read.coverage
        let remote: [InstanceState.Window] = read.windows.filter { row in row.remote != nil && !described.contains(row.number) }
        let records: [WindowRecord] = remote.isEmpty ? [] : connection.windows()
        let servedElements: [(handle: AXElementHandle, host: AccessibilityElement.ID?)] =
            (try await remote.isEmpty
            ? []
            : remote.concurrentMap { [connection, axWorkers] row async throws(AutomationError) -> (handle: AXElementHandle, host: AccessibilityElement.ID?)? in
                let owner = row.remote.flatMap { number in InstanceState.Window.described(number, in: connection)?.owner }
                return switch owner {
                case let owner?:
                    try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) -> (handle: AXElementHandle, host: AccessibilityElement.ID?)? in
                        let worker = try axWorkers.worker(for: owner)
                        return try await worker.perform { () throws(WindowServerError) -> (handle: AXElementHandle, host: AccessibilityElement.ID?)? in
                            let listed: (answer: AXError, elements: [AXUIElement]?) = worker.application.elements(.windows)
                            return switch listed.answer {
                            case .success:
                                (listed.elements ?? []).first { element in element.drawingWindow(using: records) == row.number }.map { element in (AXElementHandle(element), hosts[row.number]) }
                            case .noValue, .attributeUnsupported: nil
                            case let refused: throw WindowServerError(refused, process: owner)
                            }
                        }.get()
                    }
                case nil: nil
                }
            }).compactMap(\.self)
        let served: [(id: AccessibilityElement.ID, host: AccessibilityElement.ID?)] = servedElements.map { entry in (id: intern(entry.handle.element), host: entry.host) }
        let (reached, cut) = try await walk(served.map { entry in (entry.id, Reach.window, Int.max) }, page: page)
        let linked: [(AccessibilityElement.ID, [NSAccessibility.Attribute: AttributeValue])] = served.flatMap { entry in
            entry.host.map { host in
                [(host, [NSAccessibility.Attribute.children: AttributeValue.list(values: [.element(id: entry.id)])]), (entry.id, [NSAccessibility.Attribute.parent: AttributeValue.element(id: host)])]
            } ?? []
        }
        let links: [AccessibilityElement.ID: [NSAccessibility.Attribute: AttributeValue]] = Dictionary(linked) { first, _ in first }
        let unhosted: [AccessibilityElement.ID] = served.filter { entry in entry.host == nil }.map(\.id)
        read.elements = (read.elements + reached.values).map { element in links[element.id].map(element.merging) ?? element }
        read.anchors = Dictionary(
            read.elements.compactMap { element in
                handleStore.owners[element.id].flatMap { ref in open[ref] }.flatMap { held in
                    held.kind == .menu ? nil : (element.id, (locator: held.locator, parent: held.parent, window: held.window, title: held.title))
                }
            }
        ) { first, _ in first }
        read.roots += unhosted
        read.truncated += cut
        read.full.formUnion(unhosted)
        return read
    }

    // --- [CONTAINERS]

    func merged(_ snapshot: AccessibilitySnapshot) async throws(AutomationError) -> InterfaceTree {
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
        let secureChecks: [(container: Int, field: Control, handle: AXElementHandle)] = fresh.values.filter { container in container.prompting && secured[container.ref] == nil }.compactMap {
            container in
            container.controls.first { control in control.subrole == .secureTextField }.flatMap { field in
                handleStore.element(field.ref).map { element in (container.ref, field, AXElementHandle(element)) }
            }
        }
        let answers: [(Int, InstanceEvent.Answer)?] =
            try await secureChecks.isEmpty
            ? []
            : secureChecks.concurrentMap { [axWorkers, fallback = instance.process.pid] check async throws(AutomationError) -> (Int, InstanceEvent.Answer)? in
                let element = check.handle.element
                let pid = element.process.flatMap { pid in pid > 0 ? pid : nil } ?? fallback
                let read: Result<(answer: AXError, settable: Bool), AutomationError> = await Result { () async throws(AutomationError) in
                    try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                        try await axWorkers.worker(for: pid).access(element) { target in target.isSettable(.value) }.get()
                    }
                }
                return switch read {
                case .success((.success, true)): nil
                case .success((.success, false)), .success((.noValue, _)), .success((.attributeUnsupported, _)):
                    (check.container, InstanceEvent.Answer(ref: check.field.ref, label: check.field.label?.text))
                case .success((let refused, _)):
                    switch element.failure(refused) {
                    case let failure where failure.reason.is(\.notOpen): nil
                    case let failure: throw failure
                    }
                case .failure(let failure) where failure.reason.is(\.notOpen): nil
                case .failure(let failure): throw failure
                }
            }
        let entered: [Int: InstanceEvent.Answer] = Dictionary(uniqueKeysWithValues: answers.compactMap(\.self))
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars.merge(menuBars.map { bar in (bar.ref, bar) }) { _, read in read }
        let blocking = state.running?.status.is(\.unresponsive) == true
        let windowsChanged = !Set(fresh.values.compactMap(\.window)).isSubset(of: reconciliation.rows.map(\.number)) || windows(blocking: blocking) != state.running?.windows
        (windowsChanged ? { self.refresh() } : nil)?()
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
        let removedControls = refs.union(handleStore.controls.filter { _, held in refs.contains(held.container) }.keys)
        removedControls.forEach { ref in
            handleStore.controls[ref] = nil
            handleStore.lists[ref] = nil
            handleStore.located[ref] = nil
            handleStore.drawn[ref] = nil
        }
        handleStore.optionOwners = handleStore.optionOwners.filter { _, owner in !refs.contains(owner.container) && !removedControls.contains(owner.control) }
        pruneHandles()
        _ = containers.first { container in container.kind != .menu }.map { _ in refresh() }
    }

    // --- [INTERFACE]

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
        case nil: throw .init(.absent)
        }
    }

    private var interfaceReady: Bool { closed || steps == 0 }

    public func interface(_ scope: InterfaceTree.ReadScope = .application, known: InterfaceTree.CachedContainers? = nil) async throws(AutomationError) -> InterfaceTree {
        _ = await stepped.stream(initial: [()]).first { @Sendable _ in Self.stepping ? true : await self.interfaceReady }
        try requireOpen()
        await watch(.active)
        _ = await update()
        let cached: InterfaceTree.CachedContainers? = await shifted() ? nil : known
        switch scope {
        case .application:
            let verified: Set<Locator> = cached.flatMap { cached in cached.build == build ? cached.containers : nil } ?? []
            let app: AccessibilityElement = try await application()
            let kept: Set<AccessibilityElement.ID> = Set(
                open.values.filter { container in container.parent == nil && verified.contains(container.locator.stored) }.compactMap { container in handleStore.located[container.ref] }
            ).subtracting(reconciliation.scrolled)
            let unverified: Bool = bars.isEmpty || bars.values.contains { bar in !verified.contains(bar.locator.stored) }
            var read: AccessibilitySnapshot = try await snapshot(of: app, full: Set(app.values[.windows]?.elements ?? []).subtracting(kept).union(unverified ? app.menuBars.keys.elements : []))
            read.recognized = try await recognizeText(in: read.coverage.drawn.filter(\.popUp).map(\.window.number), labels: cached?.labels ?? [])
            try requireOpen()
            let tree: InterfaceTree = try await merged(read)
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
            let read: InterfaceTree? =
                switch open[ref] ?? bars[ref] {
                case let within?:
                    switch (within.kind, root(of: within.locator)) {
                    case (.menu, _): try await tracked(within)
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
                case (_, _, _): throw .init(.invalidStep(field: .range, rules: [.invalidRowRange]))
                }
            let (collection, element, control, container, root) = try held(ref)
            let worker = try worker(for: element)
            let (positions, rows): ([(bar: AXElementHandle, before: Double)], [AXElementHandle]) = try await AutomationError.catching(as: AutomationError.Reason.init) {
                () async throws(WindowServerError) in
                try await worker.access(element) { [applicationElement, limit = policy.lineageLimit] target in
                    Result { () throws(AutomationError) -> ([(bar: AXElementHandle, before: Double)], [AXElementHandle]) in
                        let positions: [(bar: AXElementHandle, before: Double)] = try Array(
                            target.ancestors.prefix(limit).prefix { ancestor in ancestor != applicationElement }.map { ancestor throws(AutomationError) in
                                try ancestor.elements(.verticalScrollBar) + ancestor.elements(.horizontalScrollBar)
                            }.joined()
                        ).map { bar throws(AutomationError) in try bar.value(.value)?.number.map { before in (bar: AXElementHandle(bar), before: before) } }.compactMap(\.self)
                        let rows: [AXElementHandle] = try
                            (control.role == .outline ? target.elements(.children) : control.role == .list ? target.elements(.children, in: window) : target.elements(.rows, in: window)).map(
                                AXElementHandle.init)
                        return (positions, rows)
                    }
                }.get()
            }.get()
            let source: (rows: [AXElementHandle], members: Range<Int>?) = control.role == .outline ? (rows, window) : (rows, nil)
            let read = try await snapshot(
                of: try await application(), full: [handleStore.located[container] ?? root],
                page: AccessibilitySnapshot.Page(collection: collection, rows: source.rows.map { row in intern(row.element) }))
            let tree = InterfaceTree(read, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            locate(tree)
            let scrollFailures: [AutomationError] =
                positions.isEmpty
                ? []
                : await worker.perform {
                    positions.compactMap { bar, before -> AutomationError? in
                        switch Result(catching: { () throws(AutomationError) -> Double? in try bar.element.value(.value)?.number == before ? before : bar.element.scroll(to: before) }) {
                        case .success(before): nil
                        case .success(let after): AutomationError(.readBack(after.map(AttributeValue.Scalar.number)))
                        case .failure(let failure): failure
                        }
                    }
                }.value ?? []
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
            let rawRuns: (runs: [Control.Run], handles: [AXUIElement]) = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                try await worker.access(element) { target in
                    Result { () throws(AutomationError) -> ([Control.Run], [AXUIElement]) in
                        var handles: [AXUIElement] = []
                        let runs = try target.runs(of: shown) { handle in
                            handles.append(handle)
                            return AccessibilityElement.ID(rawValue: handles.count - 1)
                        }
                        return (runs, handles)
                    }
                }.get()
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

    private func held(_ ref: Int) throws(AutomationError) -> (id: AccessibilityElement.ID, element: AXUIElement, control: Control, container: Int, root: AccessibilityElement.ID) {
        let held: (control: Control, container: Int)? = handleStore.controls[ref]
        return switch (handleStore.located[ref], handleStore.element(ref), held, held.flatMap { held in root(of: held.control.locator) }) {
        case (let id?, let element?, let held?, let root?): (id, element, held.control, held.container, root)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw stale(ref)
        }
    }
}
