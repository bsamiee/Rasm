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
            case .leaf: .leaf
            case .menu: .menu
            case .window: .tree
            }
        }
    }

    private static let discoveredSurfaceRoles: Set<NSAccessibility.Role> = [.sheet, .drawer, .popover]

    private struct WalkEntry: Sendable {
        let id: AccessibilityElement.ID
        let parent: AccessibilityElement.ID?
        let reach: Reach
        let depth: Int
    }

    // --- [SNAPSHOTS]

    func read(_ element: AXUIElement, requesting request: AXElementRequest = .standard) async -> Result<AccessibilityElement, WindowServerError> { await readBatch([(element, request)])[0] }

    func readBatch(_ requests: [(element: AXUIElement, request: AXElementRequest)]) async -> [Result<AccessibilityElement, WindowServerError>] {
        let asked: ContinuousClock.Instant = .now
        let ids = requests.map { item in intern(item.element) }
        let profile = Dictionary(requests.map { item in (item.element, item.request) }) { first, _ in first }
        let outcomes = await axWorkers.readElements(requests.map(\.element), requesting: { element in profile[element] ?? .tree })
        let mapped = zip(ids, outcomes).map { id, outcome in outcome.map { observation in remap(observation.element, source: observation.handles, to: id) } }
        let owned = zip(requests, mapped).compactMap { request, outcome in request.element.process == instance.process.pid ? outcome : nil }
        let answered = owned.contains { read in read[case: \.success] != nil }
        _ = answered || owned.contains(where: { read in read[case: \.failure]?.reason == .unanswered }) ? recordAccessibilityReply(answered, asked: asked) : nil
        return mapped
    }

    private func remap(_ node: AccessibilityElement, source: [AXUIElement], to id: AccessibilityElement.ID) -> AccessibilityElement {
        let mapped = Dictionary(uniqueKeysWithValues: source.enumerated().map { slot, element in (AccessibilityElement.ID(rawValue: slot), intern(element).rawValue) })
        return AccessibilityElement(
            id: id, values: node.values.compactMapValues { value in value.referring(to: mapped) }, actions: node.actions, window: node.window, descriptions: node.descriptions, settable: node.settable,
            rows: node.rows)
    }

    func readAvailable(_ element: AXUIElement, requesting request: AXElementRequest = .standard) async throws(AutomationError) -> AccessibilityElement? {
        switch await read(element, requesting: request) {
        case .success(let shown): shown
        case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
        case .failure(let failure): throw AutomationError(failure)
        }
    }

    func application() async throws(AutomationError) -> AccessibilityElement { try await read(applicationElement, requesting: .application).mapError(AutomationError.init).get() }

    func windows(of app: AccessibilityElement) -> OrderedSet<AccessibilityElement.ID> {
        OrderedSet((app.values[.windows]?.elements ?? []) + reconciliation.notifiedWindows.values.map { element in intern(element) })
    }

    func hasOpenMenus() -> Bool { open.values.contains { container in container.kind == .menu } }

    func walk(
        _ starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?, preferNewSurfaces: Bool = false
    ) async throws(AutomationError) -> (
        elements: [AccessibilityElement.ID: AccessibilityElement], headers: Set<AccessibilityElement.ID>, truncated: [AccessibilityElement.ID], prioritized: Set<AccessibilityElement.ID>
    ) {
        let top: AccessibilityElement.ID = intern(applicationElement)
        let initial = starts.map { start in WalkEntry(id: start.id, parent: nil, reach: start.reach, depth: start.depth) }
        let walked = try await walkWave(frontier: initial, elements: [:], expanded: [:], stamped: [:], truncated: [], top: top, page: page, preferNewSurfaces: preferNewSurfaces, prioritized: [])
        reconciliation.walked.merge(Task.isCancelled ? [:] : walked.stamped) { _, latest in latest }
        let headers = Set(walked.elements.keys.filter { id in walked.expanded[id] == nil })
        return (walked.elements, headers, walked.truncated, walked.prioritized)
    }

    private func walkWave(
        frontier: [WalkEntry], elements: [AccessibilityElement.ID: AccessibilityElement], expanded: [AccessibilityElement.ID: Int], stamped: [AccessibilityElement.ID: ContinuousClock.Instant],
        truncated: [AccessibilityElement.ID], top: AccessibilityElement.ID, page: AccessibilitySnapshot.Page?, preferNewSurfaces: Bool, prioritized: Set<AccessibilityElement.ID>, unanswered: Int = 0
    ) async throws(AutomationError) -> (
        elements: [AccessibilityElement.ID: AccessibilityElement], expanded: [AccessibilityElement.ID: Int], stamped: [AccessibilityElement.ID: ContinuousClock.Instant],
        truncated: [AccessibilityElement.ID], prioritized: Set<AccessibilityElement.ID>
    ) {
        let merged = OrderedDictionary(frontier.map { entry in (entry.id, entry) }) { prior, entry in (prior.reach.rank, prior.depth) >= (entry.reach.rank, entry.depth) ? prior : entry }
        let eligible = merged.values.filter { entry in elements[entry.id] == nil || (entry.reach != .application && (expanded[entry.id].map { $0 < entry.depth } ?? true)) }
        let room = max(0, policy.walkBudget - elements.count)
        let stalled = unanswered >= axWorkers.policy.circuitBreakerFailureThreshold
        switch (eligible.isEmpty, Task.isCancelled || stalled, room) {
        case (true, _, _): return (elements, expanded, stamped, truncated, prioritized)
        case (_, true, _), (_, _, ...0): return (elements, expanded, stamped, truncated + eligible.map { entry in entry.parent ?? entry.id }, prioritized)
        case (false, false, _):
            let wave = Array(eligible.prefix(room))
            let overflow = Array(eligible.dropFirst(room))
            let resolvable = wave.compactMap { entry in handleStore.handles[entry.id].map { element in (entry: entry, element: element) } }
            let asked: ContinuousClock.Instant = .now
            let batch = await readBatch(resolvable.map { item in (item.element, item.entry.reach.request) })
            switch batch.lazy.compactMap({ result in result[case: \.failure] }).first(where: { failure in failure.reason.is(\.privacy) || failure.reason[case: \.accessibility]?.code == .apiDisabled })
            {
            case let denied?: throw AutomationError(denied)
            case nil: ()
            }
            let capacity = max(0, policy.walkBudget - elements.count - resolvable.count)
            let reaching = { (entry: WalkEntry, node: AccessibilityElement) -> (reach: Reach, depth: Int) in
                switch (entry.reach, node.role) {
                case (.menu, let role?) where !menuRoles.contains(role): (.window, .max)
                case (.menu, _), (.window, _), (.leaf, _), (.application, _): (entry.reach, entry.depth)
                }
            }
            let remoteQueries: [(id: AccessibilityElement.ID, handle: AXElementHandle)] = zip(resolvable, batch).compactMap { item, result in
                result[case: \.success].flatMap { node in
                    reaching(item.entry, node).reach == .window && node.role == .webAreaRole && item.element.isRemoteWebContent ? (item.entry.id, AXElementHandle(item.element)) : nil
                }
            }
            let remoteResults: [AccessibilityElement.ID: Result<(answer: AXError, elements: [AXElementHandle]), WindowServerError>] = Dictionary(
                await remoteQueries.concurrentMap { [axWorkers] query in
                    let searched = await Result { () async throws(WindowServerError) -> (answer: AXError, elements: [AXElementHandle]) in
                        switch query.handle.element.process {
                        case let pid?:
                            let found = try await axWorkers.worker(for: pid).access(query.handle.element) { target in target.nativeSearch([.anyTypeSearchKey], limit: capacity, visibleOnly: true) }
                            return (found.answer, found.elements.map(AXElementHandle.init))
                        case nil: return (.invalidUIElement, [])
                        }
                    }
                    return (query.id, searched)
                }
            ) { first, _ in first }
            let absorbed: [(stored: AccessibilityElement?, depth: Int?, next: [WalkEntry], truncated: [AccessibilityElement.ID])] = zip(resolvable, batch).map {
                item, result -> (stored: AccessibilityElement?, depth: Int?, next: [WalkEntry], truncated: [AccessibilityElement.ID]) in
                switch result {
                case .success(let node):
                    let (reach, depth) = reaching(item.entry, node)
                    let remote = remoteResults[item.entry.id]
                    let found: [AXElementHandle] =
                        switch remote {
                        case .success(let found)? where found.answer == .success: found.elements
                        case .success?, .failure?, nil: []
                        }
                    let visible: [AccessibilityElement.ID] = found.map { child in intern(child.element) }.filter { child in child != node.id }
                    let stored: AccessibilityElement = visible.isEmpty ? node : node.merging([.children: .list(values: visible.map(AttributeValue.element(id:)))])
                    let cut: [AccessibilityElement.ID] =
                        switch remote {
                        case .failure?: [node.id]
                        case .success? where found.count == capacity && !found.isEmpty: [node.id]
                        case .success?, nil: []
                        }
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
                    return expansion.map { children, below in
                        let ancestors: [AccessibilityElement.ID] =
                            (node.values[.parent]?.elements ?? []) + (node.role == .sheet || node.role == .popover || node.role == .drawer ? (node.values[.window]?.elements ?? []) : [])
                        let climb = ancestors.filter { parent in reach != .menu && node.role != .window && parent != top && parent != node.id && elements[parent] == nil }.map { parent in
                            WalkEntry(id: parent, parent: nil, reach: .application, depth: 0)
                        }
                        return (stored, reach == .application ? nil : depth, climb + children.map { child in WalkEntry(id: child, parent: node.id, reach: below, depth: depth - 1) }, cut)
                    } ?? (stored: nil, depth: nil, next: [], truncated: [])
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: return (stored: nil, depth: nil, next: [], truncated: [])
                case .failure: return (stored: nil, depth: nil, next: [], truncated: [item.entry.parent ?? item.entry.id])
                }
            }
            let discovered =
                preferNewSurfaces
                ? zip(resolvable, absorbed).filter { item, reading in
                    let role = reading.stored?.role
                    let known = handleStore.owners[item.entry.id].map { ref in open[ref] != nil } == true
                    return item.entry.parent != nil && role.map { role in Self.discoveredSurfaceRoles.contains(role) } == true && !known
                }.map { item, reading in (entry: item.entry, absorbed: reading) } : []
            let nextUnanswered = unanswered + batch.count { result in result[case: \.failure]?.reason.isUnanswered == true }
            switch discovered.isEmpty ? nil : discovered {
            case let discovered?:
                let discoveredIDs = Set(discovered.map(\.entry.id))
                let parentMap = Dictionary(elements.compactMap { id, node in node.values[.parent]?.element.map { parent in (id, parent) } }) { first, _ in first }
                let ancestorIDs = Set(discovered.compactMap(\.entry.parent).flatMap { start in Array(Swift.sequence(first: start) { node in parentMap[node] }.prefix(elements.count + 1)) })
                let kept = elements.filter { id, _ in ancestorIDs.contains(id) }.merging(discovered.compactMap { item in item.absorbed.stored.map { node in (node.id, node) } }) { _, read in read }
                return try await walkWave(
                    frontier: discovered.flatMap(\.absorbed.next), elements: kept,
                    expanded: Dictionary(discovered.compactMap { item in item.absorbed.depth.map { depth in (item.entry.id, depth) } }) { held, read in max(held, read) },
                    stamped: Dictionary(discovered.map { item in (item.entry.id, asked) }) { _, latest in latest }, truncated: discovered.flatMap(\.absorbed.truncated), top: top, page: page,
                    preferNewSurfaces: false, prioritized: discoveredIDs, unanswered: nextUnanswered)
            case nil:
                let reached: [(node: AccessibilityElement, depth: Int?)] = absorbed.compactMap { entry in entry.stored.map { node in (node, entry.depth) } }
                return try await walkWave(
                    frontier: absorbed.flatMap(\.next), elements: elements.merging(reached.map { entry in (entry.node.id, entry.node) }) { _, read in read },
                    expanded: expanded.merging(reached.compactMap { entry in entry.depth.map { depth in (entry.node.id, depth) } }) { held, read in max(held, read) },
                    stamped: stamped.merging(reached.compactMap { entry in entry.depth.map { _ in (entry.node.id, asked) } }) { _, latest in latest },
                    truncated: truncated + absorbed.flatMap(\.truncated) + overflow.map { entry in entry.parent ?? entry.id }, top: top, page: page, preferNewSurfaces: preferNewSurfaces,
                    prioritized: prioritized, unanswered: nextUnanswered)
            }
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
                            return try listed.answer.answered(listed.elements, process: owner)?.first { element in element.drawingWindow(using: records) == row.number }.map { element in
                                (AXElementHandle(element), hosts[row.number])
                            }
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
        let secureChecks: [(container: Int, field: Control, handle: AXElementHandle)] = fresh.values.filter { container in container.prompting && secured[container.ref] == nil }.compactMap {
            container in
            container.controls.first { control in control.subrole == .secureTextField }.flatMap { field in
                handleStore.element(field.ref).map { element in (container.ref, field, AXElementHandle(element)) }
            }
        }
        let secureReads: [Result<Bool, WindowServerError>] =
            secureChecks.isEmpty
            ? []
            : await axWorkers.accessBatch(of: secureChecks.map(\.handle.element)) { target throws(WindowServerError) in
                let status = target.isSettable(.value)
                return try status.answer.answered(status.settable, process: target.process) ?? false
            }
        let answers: [(Int, InstanceEvent.Answer)?] = try zip(secureChecks, secureReads).map { check, read throws(AutomationError) -> (Int, InstanceEvent.Answer)? in
            switch read {
            case .success(true): nil
            case .success(false): (check.container, InstanceEvent.Answer(ref: check.field.ref, label: check.field.label?.text))
            case .failure(let failure) where failure.reason == .notOpen || failure.reason == .noSuchProcess || failure.reason.isAbsent || failure.reason.isUnanswered: nil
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
        open.removeAll { ref, _ in refs.contains(ref) }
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
        _ = await update(reconciling: false)
        let cached: InterfaceTree.CachedContainers? =
            switch (scope, known) {
            case (.application, let known?): await shifted() ? nil : known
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
                            target.ancestors.prefix(limit).prefix { ancestor in ancestor != applicationElement }.map { ancestor throws(AutomationError) -> [AXUIElement] in
                                let batch = ancestor.attributeBatch([.verticalScrollBar, .horizontalScrollBar])
                                return try ancestor.answered(
                                    batch.answer,
                                    [NSAccessibility.Attribute.verticalScrollBar, .horizontalScrollBar].flatMap { attribute in
                                        (batch.values[attribute]?.elements ?? []).map { id in batch.handles[id.rawValue] }
                                    }) ?? []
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
                        case .success(let after): AutomationError(.readBack(after.map(AttributeValue.Scalar.number)))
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
            let rawRuns: (runs: [Control.Run], handles: [AXUIElement]) = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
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

    private func held(_ ref: Int) throws(AutomationError) -> (id: AccessibilityElement.ID, element: AXUIElement, control: Control, container: Int, root: AccessibilityElement.ID) {
        let held: (control: Control, container: Int)? = handleStore.controls[ref]
        return switch (handleStore.located[ref], handleStore.element(ref), held, held.flatMap { held in root(of: held.control.locator) }) {
        case (let id?, let element?, let held?, let root?): (id, element, held.control, held.container, root)
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw stale(ref)
        }
    }
}
