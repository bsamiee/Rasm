internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import WindowServer

// --- [VALUES] --------------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ElementSnapshot<ElementID> {
    var menuBars: OrderedDictionary<ID, NSAccessibility.Attribute> {
        OrderedDictionary([NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in values[attribute]?.element.map { bar in (bar, attribute) } }) { first, _ in first }
    }
}

extension ElementSnapshotRequest {
    private static let menuCommands: Set<NSAccessibility.Attribute> = [.menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement]
    private static let identity: Set<NSAccessibility.Attribute> = [.role, .subrole, .identifier, .title, .description, .attributedDescription, .modal, .position, .size, .frame, .parent]
    private static let interaction: Set<NSAccessibility.Attribute> = [
        .roleDescription, .help, .userInputLabels, .children, .linkedUIElements, .value, .enabled, .focused, .selected, .expanded, .alternateUIVisible, .hasPopup, .popupValue,
        .containsProtectedContent
    ]
    private static let content: Set<NSAccessibility.Attribute> = [
        .domIdentifier, .embeddedImageDescriptionAttribute, .filename, .url, .titleUIElement, .sections, .tabs, .disclosing, .edited, .required, .invalid, .ariaCurrent, .minValue, .maxValue,
        .valueIncrement, .valueWraps, .valueDescription, .orientation, .sortDirection, .columns, .rowCount, .header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index, .ariaPosInSet,
        .contentSize, .horizontalScrollBar, .verticalScrollBar, .placeholderValue, .selectedTextRange, .selectedTextRanges, .textInputMarkedRangeAttribute, .visibleCharacterRange, .numberOfCharacters,
        .insertionPointLineNumber
    ]
    private static let windowButtons: Set<NSAccessibility.Attribute> = [.defaultButton, .cancelButton, .closeButton, .minimizeButton, .zoomButton, .fullScreenButton]

    private static let leafAttributes = identity.union(interaction).union(content)
    private static let menuAttributes = identity.union(interaction).union(menuCommands).union([.childrenInNavigationOrderAttribute])
    private static let windowHeaderAttributes = identity.union([.domIdentifier, .document, .window, .fullScreen, .minimized])
    private static let treeAttributes = leafAttributes.union(menuAttributes).union(windowHeaderAttributes).union(windowButtons).union([
        .topLevelUIElement, .loaded, .loadingProgress, .visibleColumns, .visibleRows, .visibleChildren
    ])
    private static let standardAttributes = treeAttributes.union([
        .chromeAXNodeId, .activationPoint, .editableAncestor, .allowedValues, .selectedText, .headingLevelAttribute, .languageAttribute, .visitedAttribute, .blockQuoteLevelAttribute
    ])

    private static let collectionRoles: Set<NSAccessibility.Role> = [.table, .outline, .list, .browser, .grid]
    private static let roleScopedAttributes: [(attributes: Set<NSAccessibility.Attribute>, roles: Set<NSAccessibility.Role>)] = [
        (windowButtons.union([.document, .fullScreen, .minimized]), [.window, .sheet, .drawer, .popover, .unknown]), ([.loaded, .loadingProgress], [.webAreaRole, .group, .unknown]),
        ([.headingLevelAttribute], [.headingRole, .unknown]), ([.visitedAttribute], [.link, .unknown]), ([.embeddedImageDescriptionAttribute], [.image, .unknown]),
        (menuCommands, [.menuItem, .menuBarItem, .unknown]), ([.contentSize, .horizontalScrollBar, .verticalScrollBar], [.scrollArea, .unknown]), ([.tabs], [.tabGroup, .unknown]),
        ([.rowCount], collectionRoles), ([.columns, .visibleColumns, .visibleRows, .visibleChildren, .sortDirection], collectionRoles.union([.column, .button, .cell, .group, .unknown])),
        ([.header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index], collectionRoles.union([.column, .row, .cell, .disclosureTriangle, .group, .unknown])),
        (
            [.placeholderValue, .selectedText, .selectedTextRange, .selectedTextRanges, .textInputMarkedRangeAttribute, .visibleCharacterRange, .numberOfCharacters, .insertionPointLineNumber],
            [.textField, .textArea, .comboBox, .dateField, .timeField, .dateTimeAreaRole, .staticText, .webAreaRole, .group, .unknown]
        ),
        (
            [.minValue, .maxValue, .valueIncrement, .valueWraps, .valueDescription, .orientation],
            [.slider, .incrementor, .valueIndicator, .levelIndicator, .progressIndicator, .busyIndicator, .relevanceIndicator, .splitter, .scrollBar, .textField, .comboBox, .button, .group, .unknown]
        )
    ]

    private static let rolesByAttribute = Dictionary(
        roleScopedAttributes.flatMap { rule in rule.attributes.map { attribute in (attribute, rule.roles) } }, uniquingKeysWith: { first, added in first.union(added) })

    private static let rolesByDetail: [Detail: Set<NSAccessibility.Role>] = [.rowCount: collectionRoles, .window: [.window, .sheet, .popover, .drawer, .menu]]
    private static let actionDetails: Set<Detail> = [.actions, .actionDescriptions]

    static let standard = profile(standardAttributes, reading: [.actions, .settableValue, .rowCount, .window])
    static let tree = profile(treeAttributes, reading: actionDetails.union([.rowCount, .window]))
    static let leaf = profile(leafAttributes, reading: actionDetails.union([.rowCount]))

    static let page = profile(treeAttributes.subtracting([.children, .childrenInNavigationOrderAttribute, .visibleChildren, .visibleRows]), reading: tree.details)
    static let application = Self(
        attributes: [.role, .title, .windows, .menuBar, .extrasMenuBar, .focusedUIElement, .focusedWindow, .mainWindow, .frontmost, .hidden, .languageAttribute, .preferredLanguage],
        counting: [.windows])
    static let windowHeader = profile(windowHeaderAttributes, reading: [.window])
    static let menu = profile(menuAttributes, reading: actionDetails.union([.window]))

    private static func profile(_ attributes: Set<NSAccessibility.Attribute>, reading details: Set<Detail>) -> Self {
        Self(
            attributes: Array(attributes), details: details, rolesByAttribute: rolesByAttribute, rolesByDetail: rolesByDetail, retryingOmissions: contentProtectionAttributes.isSubset(of: attributes),
            excludingActionDescriptions: [.raise, .scrollToVisibleAction])
    }
}

extension ApplicationSession.TraversalScope {
    fileprivate var request: ElementSnapshotRequest {
        switch self {
        case .application: .windowHeader
        case .leaf: .leaf
        case .menu: .menu
        case .window: .tree
        }
    }
}

extension ApplicationSession {
    // --- [SNAPSHOTS]

    func read(
        _ element: AXUIElement, requesting request: ElementSnapshotRequest = .standard, startingAt asked: ContinuousClock.Instant? = nil
    ) async -> Result<ElementSnapshot<ElementID>, AccessibilityError> { await readBatch([(element, request)], startingAt: asked)[0] }

    func readBatch(
        _ requests: [(element: AXUIElement, request: ElementSnapshotRequest)], startingAt start: ContinuousClock.Instant? = nil
    ) async -> [Result<ElementSnapshot<ElementID>, AccessibilityError>] {
        let asked = start ?? accessibility.currentInstant()
        let process = instance.process
        let inputs = requests.map { target, request in
            let element = Result { () throws(AccessibilityError) in try target == applicationElement ? applicationRoot : elementReferences.binding(for: target) }
            return (element: element, request: request)
        }
        let replies = await accessibility.snapshots(binding: inputs, startingAt: asked)
        let owned = zip(inputs, replies).lazy.filter { input, _ in input.element.success?.process == process }.map(\.1)
        let isAnswered = owned.contains { reply in reply.success != nil }
        recordAccessibilityReply(isAnswered || owned.contains { $0.failure == .unanswered } ? isAnswered : nil, asked: asked)
        return hasCurrentElements(since: asked) ? replies.map { reply in reply.map { snapshot in snapshot.map(intern) } } : requests.map { _ in .failure(.unanswered) }
    }

    func application() async throws(AutomationError) -> (element: ElementSnapshot<ElementID>, asked: ContinuousClock.Instant) {
        let (asked, revision) = (accessibility.currentInstant(), sequence)
        let reply = await read(applicationElement, requesting: .application, startingAt: asked)
        try requireOpen(at: revision, since: asked)
        let app = try reply.mapError(AutomationError.init).get()
        try AutomationError.require(!app.invalidated && reconciliation.applicationRead.map { $0 > asked } != true, .unanswered)
        reconciliation.applicationRead = asked
        return (app, asked)
    }

    func windows(of app: ElementSnapshot<ElementID>) -> OrderedSet<ElementID> { OrderedSet(app.windowCandidates.elements + reconciliation.notifiedWindows.values.map { elementReferences.intern($0) }) }

    func listedWindows(in app: (element: ElementSnapshot<ElementID>, asked: ContinuousClock.Instant), including windows: Set<ElementID>) -> (ids: Set<ElementID>, asked: ContinuousClock.Instant)? {
        let isCounted = app.element.values[.windows]?.list.map { slots in app.element.metadata.counts[.windows] == .success(slots.count) } == true
        return isCounted && app.asked == reconciliation.applicationRead && app.element.hasCompleteReferences(in: .windows) ? (windows, app.asked) : nil
    }

    func traverse(
        _ starts: [(id: ElementID, scope: TraversalScope, depth: Int)], page: AccessibilitySnapshot.Page?, prefersNewSurfaces: Bool = false, trees: Int = 1
    ) async throws(AutomationError) -> InterfaceTraversal<ElementSnapshot<ElementID>> {
        let (budget, isLimitless) = policy.limits.nodes.multipliedReportingOverflow(by: trees)
        var traversal = InterfaceTraversal<ElementSnapshot<ElementID>>(
            from: starts, budget: isLimitless ? .max : budget, maxUnanswered: accessibility.policy.circuitBreakerFailureThreshold, prefersNewSurfaces: prefersNewSurfaces)
        while case let visits = traversal.next(isStopped: Task.isCancelled), !visits.isEmpty {
            let level = try await visit(visits, page: page, budget: traversal.remainingBudget)
            traversal.record(
                level.answers, unanswered: level.unanswered, asked: level.asked, retaining: { prior, current in prior.withholding > current.withholding }, parent: { $0.values[.parent]?.element })
        }
        try AutomationError.checkCancellation()
        await completeWebContent(of: traversal.elements.values)
        return traversal
    }

    private func visit(
        _ visits: [InterfaceTraversal<ElementSnapshot<ElementID>>.Visit], page: AccessibilitySnapshot.Page?, budget: Int
    ) async throws(AutomationError) -> (
        answers: [(visit: InterfaceTraversal<ElementSnapshot<ElementID>>.Visit, reading: InterfaceTraversal<ElementSnapshot<ElementID>>.Reading)], unanswered: Int, asked: ContinuousClock.Instant
    ) {
        let resolvable = visits.compactMap { visit in elementReferences.handles[visit.id].map { element in (visit: visit, element: element) } }
        let asked = accessibility.currentInstant()
        var batch = await readBatch(resolvable.map { visit, element in (element, page?.collection == visit.id ? .page : visit.scope.request) }, startingAt: asked)
        try AutomationError.checkCancellation()
        let raised = resolvable.indices.filter { index in
            let visit = resolvable[index].visit
            return visit.scope == .menu && page?.collection != visit.id && batch[index].success.map { reached(visit, $0).scope == .window } == true
        }
        let expanded = raised.isEmpty ? [] : await readBatch(raised.map { index in (resolvable[index].element, .tree) }, startingAt: asked)
        try AutomationError.checkCancellation()
        zip(raised, expanded).forEach { index, reply in batch[index] = reply }
        let denied = batch.lazy.compactMap(\.failure).first { failure in failure.is(\.privacy) || failure == .accessibility(AccessibilityStatus(.apiDisabled)) }
        try denied.map { failure in AutomationError(failure) }?.raise()
        let remote = zip(resolvable, batch).compactMap { item, result in
            result.success.flatMap { node in
                let isRemote = node.role == .webAreaRole && node.canDisclose && reached(item.visit, node).scope == .window && item.element.hasRemoteAccessibilityProvider
                return isRemote ? elementReferences.bindings[node.id].map { (id: node.id, element: $0) } : nil
            }
        }
        let initial = (found: [ElementID: (visible: [Element], truncated: Bool)](), budget: max(0, budget - resolvable.count))
        let searches = await remote.async.reduce(into: initial) { state, area in
            let limit = state.budget
            do throws(AccessibilityError) {
                let children = limit == 0 ? [] : try await area.element.uiElementsForSearchPredicate(SearchPredicate(limit: limit, visibleOnly: true))
                state.found[area.id] = (children, children.count >= limit)
                state.budget -= children.count
            } catch { state.found[area.id] = ([], !error.isAbsent) }
        }.found
        try requireOpen(since: asked)
        let answers = zip(resolvable, batch).map { item, result in (visit: item.visit, reading: reading(of: result, at: item.visit, searched: searches[item.visit.id], page: page)) }
        let found = Set(resolvable.lazy.map(\.visit.id))
        let skipped = visits.filter { !found.contains($0.id) }.map { visit in (visit: visit, reading: InterfaceTraversal<ElementSnapshot<ElementID>>.Reading(truncated: [visit.parent ?? visit.id])) }
        return (answers + skipped, batch.count { result in result.failure?.isUnanswered == true }, asked)
    }

    private func reached(_ visit: InterfaceTraversal<ElementSnapshot<ElementID>>.Visit, _ node: ElementSnapshot<ElementID>) -> (scope: TraversalScope, depth: Int) {
        switch (visit.scope, node.role) {
        case (.menu, let role?) where !menuRoles.contains(role): (.window, .max)
        case (.menu, _), (.window, _), (.leaf, _), (.application, _): (visit.scope, visit.depth)
        }
    }

    private func reading(
        of result: Result<ElementSnapshot<ElementID>, AccessibilityError>, at visit: InterfaceTraversal<ElementSnapshot<ElementID>>.Visit, searched: (visible: [Element], truncated: Bool)?,
        page: AccessibilitySnapshot.Page?
    ) -> InterfaceTraversal<ElementSnapshot<ElementID>>.Reading {
        switch result {
        case _ where result.failure == .notOpen || result.failure == .noSuchProcess || result.success?.invalidated == true:
            retireElements([elementReferences.handles[visit.id]].compactMap(\.self))
            return .init(truncated: [visit.parent ?? visit.id])
        case .failure: return .init(truncated: [visit.parent ?? visit.id])
        case .success(let node) where visit.parent != nil && node.role == .menu && visit.scope == .window: return .init()
        case .success(let node):
            let (scope, depth) = reached(visit, node)
            let visible = (searched?.visible ?? []).map(intern).filter { child in child != node.id }
            let (children, below, relationships): ([ElementID], TraversalScope, [NSAccessibility.Attribute]) =
                switch scope {
                case .application: ([], .application, [])
                case _ where !node.canDisclose: ([], .leaf, [])
                case .leaf: ([], .leaf, [])
                case .menu: depth > 0 ? (node.elementChildren, .menu, [.children]) : ([], .menu, [])
                case .window where node.role == .menuBar || node.role == .menuBarItem: (node.elementChildren, .menu, [.children])
                case .window where !visible.isEmpty: (visible, .leaf, [])
                case .window: (node.children(paging: page), .window, page?.collection == node.id ? [] : node.childRelationships)
                }
            let isSurface = node.isTransientSurface
            let above = (node.values[.parent]?.elements ?? []) + (isSurface ? node.values[.window]?.elements ?? [] : [])
            let handles = elementReferences.handles
            let origin = applicationElement
            let climb = above.filter { parent in scope != .menu && node.role != .window && parent != node.id && handles[parent] != origin }
            let partial = searched?.truncated == true || node.role == nil || relationships.contains { !node.hasCompleteReferences(in: $0) }
            return .init(
                node: visible.isEmpty ? node : node.merging([.children: .list(values: visible.map(AttributeValue<ElementID>.element(id:)))]), depth: scope == .application ? nil : depth,
                next: climb.map { parent in .init(id: parent, parent: nil, scope: .application, depth: 0) }
                    + children.map { child in .init(id: child, parent: node.id, scope: below, depth: depth - 1) }, truncated: partial ? [node.id] : [],
                isNewSurface: isSurface && visit.parent != nil && elementReferences.referencesByElement()[node.id].flatMap { open[$0] } == nil)
        }
    }

    func snapshot(
        of app: (element: ElementSnapshot<ElementID>, asked: ContinuousClock.Instant), full: Set<ElementID>, reaching target: ElementID? = nil, page: AccessibilitySnapshot.Page? = nil,
        recognizing labels: Set<String>? = nil, prefersNewSurfaces: Bool = false, startingAt start: (asked: ContinuousClock.Instant, sequence: Int)? = nil
    ) async throws(AutomationError) -> AccessibilitySnapshot {
        let (asked, revision) = start ?? (app.asked, sequence)
        let windows = self.windows(of: app.element)
        let menuBars = app.element.menuBars
        let bars: [ElementID] = menuBars.keys.elements.filter(full.contains)
        let inner: [ElementID] = full.filter { id in !windows.contains(id) && menuBars[id] == nil }.sorted { first, second in first.rawValue < second.rawValue }
        let starts: [(id: ElementID, scope: TraversalScope, depth: Int)] =
            windows.filter(full.contains).map { window in (window, .window, 0) } + bars.map { bar in (bar, .menu, 1) } + inner.map { scope in (scope, .window, 0) }
            + [page?.collection, target].compactMap(\.self).map { hit in (hit, .window, Int.max) }
        let traversal = try await traverse(starts, page: page, prefersNewSurfaces: prefersNewSurfaces)
        try requireOpen(at: revision)
        let isPrioritized = !traversal.newSurfaces.isEmpty
        let rows = refreshedWindows(showing: Set(traversal.elements.values.compactMap(\.window)))
        try requireOpen(at: revision, since: asked)
        let read = AccessibilitySnapshot(
            asked: asked, sequence: revision, elements: Array(traversal.elements.values), roots: windows.elements + bars, windows: self.windows(rows, blocking: false),
            documents: Array(publication.openCommandDocuments), regular: instance.activationPolicy == .regular, focused: app.element.values[.focusedUIElement]?.element, truncated: traversal.truncated,
            bars: menuBars, applicationRead: app.asked, readAt: traversal.readAt, listedWindows: listedWindows(in: app, including: Set(windows)), full: isPrioritized ? traversal.newSurfaces : full,
            unexpanded: isPrioritized ? traversal.unexpanded.union(full.subtracting(traversal.newSurfaces)) : traversal.unexpanded, isPrioritized: isPrioritized, page: page)
        let (hosted, missing) = try await hostedWindows(in: read)
        let remote = try await traverse(hosted.map { entry in (entry.id, .window, Int.max) }, page: page)
        let links = hosted.compactMap { id, host in host.map { (host: $0, child: id) } }
        let distinct = links.uniqued(on: \.child)
        let (unread, attached) = distinct.partitioned { remote.elements[$0.child] != nil }
        let unhosted: [ElementID] = hosted.compactMap { entry in entry.host == nil ? entry.id : nil }
        let assembled = read.with { snapshot in
            snapshot.elements.append(contentsOf: remote.elements.values)
            snapshot.hosted = Dictionary(grouping: attached, by: \.host).mapValues { $0.map(\.child) }
            snapshot.readAt.merge(remote.readAt, uniquingKeysWith: max)
            snapshot.roots.append(contentsOf: unhosted)
            snapshot.truncated.append(contentsOf: remote.truncated + missing + unread.map(\.host))
            snapshot.full.formUnion(unhosted)
            snapshot.unexpanded.formUnion(remote.unexpanded)
            snapshot.anchors = Dictionary(
                open.values.filter { $0.kind != .menu }.compactMap { held in
                    elementReferences.located[held.ref].map { id in (id, AccessibilitySnapshot.Anchor(locator: held.locator, parent: held.parent, window: held.window, title: held.title)) }
                }
            ) { first, _ in first }
        }
        let recognized: [CGWindowID: [RecognizedText]] =
            switch labels {
            case let labels?: try await recognizeText(in: assembled.coverage(within: policy.windowFrameMatchTolerance).drawn.filter(\.popUp).map(\.window.number), labels: labels)
            case nil: [:]
            }
        try requireOpen(at: revision, since: asked)
        return assembled.with { snapshot in snapshot.recognized = recognized }
    }

    private func hostedWindows(in read: AccessibilitySnapshot) async throws(AutomationError) -> (windows: [(id: ElementID, host: ElementID?)], missing: [ElementID]) {
        let (described, hosts, _) = read.coverage(within: policy.windowFrameMatchTolerance)
        let remote: [InstanceState.Window] = read.windows.filter { row in row.remote != nil && !described.contains(row.number) && (row.container == nil || hosts[row.number] != nil) }
        let asked = accessibility.currentInstant()
        let records: IdentifiedArrayOf<WindowRecord> = try remote.isEmpty ? [] : AutomationError.catching { try connection.windows(reading: [.title]) }
        let providers = try Set(remote.compactMap { row in row.remote.flatMap { records[id: $0]?.ownerPID } }).map { pid throws(AutomationError) in
            try AutomationError.catching { try ProcessInstance(of: pid) }
        }
        let targets = Dictionary(uniqueKeysWithValues: providers.map { ($0.pid, $0) })
        let groups = Dictionary(grouping: remote) { row in row.remote.flatMap { records[id: $0] }.flatMap { targets[$0.ownerPID] } }
        let results = try await groups.concurrentMap(maxConcurrent: accessibility.policy.maxConcurrentRequests) {
            [accessibility] group async throws(AutomationError) -> [(row: InstanceState.Window, element: Element?, failure: AccessibilityError?)] in
            let provider = try AutomationError.require(group.key, or: .unanswered)
            let result = try await AutomationError.catching { try await Self.hostedWindows(of: provider, in: records, via: accessibility, startingAt: asked) }
            return group.value.map { row in
                let element = result.drawn[row.number] ?? row.remote.flatMap { result.drawn[$0] }
                return (row, element, element == nil ? result.failure : nil)
            }
        }.flatMap(\.self)
        let answers = Dictionary(results.map { ($0.row.number, $0) }) { first, _ in first }
        let found = remote.compactMap { answers[$0.number] }
        try requireOpen(at: read.sequence, since: read.asked)
        let current = reconciliation.rows.keyed(by: \.number)
        try AutomationError.catching {
            try found.forEach { row, element, failure in
                try AutomationError.require(current[row.number]?.remote == row.remote && current[row.number]?.frame == row.frame, .unanswered)
                try element?.receiver()
                report(failure.map(AutomationError.init))
            }
        }
        return (found.compactMap { row, element, _ in element.map { (id: intern($0), host: hosts[row.number]) } }, found.compactMap { row, _, failure in failure == nil ? nil : hosts[row.number] })
    }

    private static func hostedWindows(
        of process: ProcessInstance, in records: IdentifiedArrayOf<WindowRecord>, via client: AccessibilityClient, startingAt asked: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> (drawn: [CGWindowID: Element], failure: AccessibilityError?) {
        let application = try client.application(process)
        let (local, transferred, deadline, failure) = try await application.access(startingAt: asked) { raw throws(AccessibilityError) in
            let candidates = try raw.windows().windowCandidates
            let (local, transferred) = candidates.elements.partitioned { handle in handle.element.process != process.pid || (handle.element.actualProcess ?? process.pid) != process.pid }
            let readings = local.map { handle in
                Result { () throws(AccessibilityError) in
                    let element = Element(element: handle.element, client: client, process: process)
                    return try handle.element.drawingWindow(using: records).map { ($0, element) }
                }
            }
            return (readings, transferred, ProcessRequests.deadline, candidates.failures.first)
        }
        let timeout = deadline.map { asked.duration(to: $0) } ?? .zero
        let other = await transferred.concurrentMap(maxConcurrent: client.policy.maxConcurrentRequests) { handle in
            await Result { () async throws(AccessibilityError) in
                let element = try client.element(handle.element)
                try AccessibilityError.require(element.applicationProcess == process || element.process == process, .incomplete(.unavailable))
                return try await element.access(timeout: timeout, startingAt: asked) { raw throws(AccessibilityError) in try raw.drawingWindow(using: records).map { ($0, element) } }
            }
        }
        try application.receiver()
        let readings = local + other
        let drawn = Dictionary(readings.compactMap { $0.success.flatMap(\.self) }) { first, _ in first }
        return (drawn, failure ?? readings.firstNonNil { $0.failure })
    }

    // --- [CONTAINERS]

    func differs(_ container: Container, in tree: InterfaceTree) -> Bool {
        (open[container.ref] ?? bars[container.ref]) != container || !elementReferences.matches(container.ref, in: tree)
            || container.controls.contains { !elementReferences.matches($0, in: tree, container: container.ref) }
    }

    func merged(_ snapshot: AccessibilitySnapshot) async throws(AutomationError) -> InterfaceTree {
        let writable = await secureFieldWritability(in: snapshot)
        let read = try project(snapshot)
        let (contents, barsRead) = read.containers.partitioned { container in container.kind == .menuBar || container.kind == .statusItem }
        let current: [Int: Container] = read.containers.keyed(by: \.ref)
        let locations = elementReferences.located.merging(read.located) { _, sampled in sampled }.filter { _, element in snapshot.full.contains(element) }
        let scope = { (container: Container) -> ElementID? in
            Swift.sequence(first: container) { held in held.parent.flatMap { current[$0] ?? self.open[$0] } }.prefix(current.count + self.open.count + 1).firstNonNil { held in locations[held.ref] }
                ?? self.root(of: container.locator, in: locations)
        }
        let partial = Set(read.containers.filter(\.truncated).compactMap(scope)).union(snapshot.incomplete)
        let complete = snapshot.full.subtracting(partial)
        let accepts = { (container: Container) in
            switch scope(container) {
            case let id? where complete.contains(id): !container.truncated
            case let id? where container.truncated && !snapshot.unexpanded.contains(id):
                self.open[container.ref] == nil && self.bars[container.ref] == nil && self.elementReferences.located[container.ref] == nil && self.elementReferences.drawn[container.ref] == nil
            case .some, nil: false
            }
        }
        let menuBars = barsRead.filter(accepts)
        let fresh = OrderedDictionary(contents.filter(accepts).map { ($0.ref, $0) }) { first, _ in first }
        let opened = Set(fresh.keys.filter { open[$0] == nil })
        let accepted = Set(fresh.keys).union(menuBars.map(\.ref)).union(read.containers.lazy.filter { !$0.truncated && read.drawn[$0.ref] != nil }.map(\.ref))
        let retained = publication.secureFields.filter { ref, field in
            fresh[ref].map { held in held.prompting && held.controls.contains { $0.ref == field.ref && $0.subrole == .secureTextField } } == true
                && read.located[field.ref] == elementReferences.located[field.ref]
        }
        let prompts = fresh.values.filter { container in container.prompting && retained[container.ref] == nil }
        let fields = try prompts.map { container throws(AutomationError) -> (Int, InstanceEvent.DialogButton)? in
            let field = container.controls.first { control in control.subrole == .secureTextField }
            let isWritable = try field.flatMap { read.located[$0.ref] }.flatMap { writable[$0] }?.available(as: AutomationError.init)
            return field.flatMap { field in isWritable == false ? (container.ref, InstanceEvent.DialogButton(ref: field.ref, label: field.label?.text)) : nil }
        }
        let entered = Dictionary(uniqueKeysWithValues: fields.compactMap(\.self))
        let listing = snapshot.listedWindows.flatMap { sample in sample.asked == reconciliation.applicationRead ? sample.ids : nil }
        let listed = listing ?? reconciliation.listedWindows
        let departed = listing.map { reconciliation.listedWindows.subtracting($0) } ?? []
        let existingWindows = Set(snapshot.windows.map(\.number))
        shut(
            open.values.filter { container in
                let id = elementReferences.located[container.ref]
                let vanished = !departed.isDisjoint(with: [id, root(of: container.locator)].compactMap(\.self)) && container.window.map(existingWindows.contains) != true
                let scoped =
                    switch id {
                    case let id? where listed.contains(id): listing != nil && complete.contains(id)
                    case .some, nil: scope(container).map(complete.contains) == true
                    }
                return container.kind != .menu && current[container.ref] == nil && (vanished || scoped)
            })
        reconciliation.listedWindows = listed
        reconciliation.invalidated.subtract(complete)
        reconciliation.invalidated.formUnion(snapshot.full.intersection(partial))
        let changed = (Array(fresh.values) + menuBars).filter { differs($0, in: read) }
        sequence += changed.count
        let restated: [(held: Control, read: Control)] = changed.flatMap(\.controls).compactMap { control in
            elementReferences.controls[control.ref].flatMap { held in
                held.control != control && read.located[control.ref] != nil && elementReferences.matches(control.ref, in: read) ? (held.control, control) : nil
            }
        }
        locate(read, replacing: accepted)
        publication.secureFields = publication.secureFields.filter { fresh[$0.key] == nil || retained[$0.key] != nil }
        publication.secureFields.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars.merge(menuBars.map { bar in (bar.ref, bar) }) { _, read in read }
        restated.forEach { held, read in
            let changedValue = read.value != nil && held.value != read.value
            emit(
                changedValue ? read.value.map { .value(control: read.ref, kind: read.kind, value: $0) } : nil,
                changedValue || held.selected != read.selected ? read.selected.map { .selection(control: read.ref, kind: read.kind, evidence: $0) } : nil)
        }
        restated.forEach { held, read in
            send(
                read.label != nil && held.label != read.label ? .signal(.retitled(control: read.ref)) : nil,
                read.expanded != nil && held.expanded != read.expanded ? .signal(.expanded(control: read.ref)) : nil)
        }
        refreshedWindows(showing: Set(fresh.values.compactMap(\.window)))
        let held = fresh.values.filter { open[$0.ref] != nil }
        held.filter { container in opened.contains(container.ref) || entered[container.ref] != nil }.forEach { container in
            emit(InstanceEvent.Change(opened: container, active: instance.isActive, secure: entered[container.ref]))
        }
        try AutomationError.catching { try (held.filter { $0.kind != .menu || opened.contains($0.ref) } + menuBars).forEach(observe) }
        return published(read, accepting: accepted, readAt: snapshot.readAt)
    }

    private func secureFieldWritability(in snapshot: AccessibilitySnapshot) async -> [ElementID: Result<Bool, AccessibilityError>] {
        let answered = Set(publication.secureFields.values.compactMap { field in elementReferences.located[field.ref] })
        let fields = snapshot.elements.filter { $0.subrole == .secureTextField && !answered.contains($0.id) && !snapshot.unexpanded.contains($0.id) }.compactMap { field in
            elementReferences.bindings[field.id].map { (id: field.id, element: $0) }
        }
        let reads = await fields.concurrentMap(maxConcurrent: accessibility.policy.maxConcurrentRequests) { field in
            await Result { () async throws(AccessibilityError) in try await field.element.value.isSettable() }
        }
        let settled = zip(fields, reads).filter { _, read in read.failure.map { $0.isUnanswered || $0 == .noSuchProcess } != true }
        return Dictionary(settled.map { field, read in (field.id, read) }) { first, _ in first }
    }

    func project(_ snapshot: AccessibilitySnapshot, retaining container: Int? = nil) throws(AutomationError) -> InterfaceTree {
        let ids = Set(snapshot.elements.map(\.id)).union(snapshot.elements.compactMap { $0.values[.parent]?.element })
        let handles = ids.compactMap { elementReferences.handles[$0] }
        let targets = snapshot.applicationRead == nil ? handles : handles + [applicationElement]
        try requireOpen()
        try AutomationError.require(snapshot.applicationRead.map { $0 == reconciliation.applicationRead } != false, .unanswered)
        try AutomationError.require(handles.count == ids.count && hasCurrentContent(targets, since: snapshot.asked, at: snapshot.sequence), .unanswered)
        let content = snapshot.elements.filter { !snapshot.unexpanded.contains($0.id) }
        let admitted = reconciliation.admit(content, asked: snapshot.asked, requiringAll: true)
        try AutomationError.require(content.isEmpty || !admitted.isEmpty, .unanswered)
        try restate(admitted.values.filter { !$0.canDisclose }, asked: snapshot.asked)
        let retained = container.map { ref in
            let held = elementReferences.controls.values.filter { $0.container == ref }
            return (container: ref, controls: Dictionary(omittingRepeatedKeysIn: held.compactMap { entry in elementReferences.located[entry.control.ref].map { ($0, entry.control) } }))
        }
        return InterfaceTree(
            snapshot, sequence: snapshot.sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, filePanelButtonIdentifiers: policy.filePanelButtonIdentifiers, retaining: retained,
            ref: intern)
    }

    func published(_ tree: InterfaceTree, accepting scopes: Set<Int>, showing controls: Set<Int>? = nil, readAt: [ElementID: ContinuousClock.Instant] = [:]) -> InterfaceTree {
        let containers = tree.containers.filter { elementReferences.matches($0.ref, in: tree) }.map { container in
            var visible = container
            visible.controls = container.controls.filter { controls?.contains($0.ref) != false && elementReferences.matches($0, in: tree, container: container.ref) }
            visible.truncated = container.truncated || !scopes.contains(container.ref) || visible.controls.count != container.controls.count
            return visible
        }
        let complete = readAt.isEmpty ? [] : containers.filter { !$0.truncated }
        let accepted = InterfaceTree.references(in: complete, includingMenus: false).compactMap { tree.located[$0] }
        reconciliation.readAt.merge(accepted.compactMap { id in readAt[id].map { (id, $0) } }, uniquingKeysWith: max)
        return InterfaceTree(sequence: sequence, retaining: containers, located: elementReferences.located, drawn: elementReferences.drawn, pointer: tree.pointer)
    }

    func observe(_ container: Container) throws(AutomationError) {
        let at = Date.now
        let opened = publication.sent[container.ref].flatMap { $0.kind == container.kind ? $0.opened : nil } ?? at
        publication.sent[container.ref] = (container.kind, opened, nil)
        let observation = try InterfaceSnapshot(container, in: open, build: build, opener: openedBy[container.ref], opened: opened, at: at, locator: { ref in elementReferences.locators[ref] })
        publication.sent[container.ref]?.snapshot = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: observation, user: .current)))
    }

    func shut(_ containers: [Container]) {
        let closed = OrderedSet(containers.map(\.ref)).compactMap { ref in open[ref] }
        let refs = Set(closed.map(\.ref))
        open.removeAll { ref, _ in refs.contains(ref) }
        let front: Result<String?, AutomationError> =
            instance.isActive || closed.isEmpty
            ? .success(nil) : Result { () throws(AutomationError) -> String? in try AutomationError.catching { try ProcessSerial.frontProcess().flatMap(ServerConnection.processDisplayName(of:)) } }
        report(front.failure)
        closed.forEach { container in emit(.closed(container: container.ref, kind: container.kind, title: container.title, front: front.success.flatMap(\.self))) }
        refs.forEach { ref in (publication.sent[ref], publication.secureFields[ref], openedBy[ref]) = (nil, nil, nil) }
        elementReferences.release(refs)
    }

    // --- [QUERIES]

    private var interfaceReady: Bool { closed || steps == 0 }

    public func interfaceChanges() async throws(AutomationError) -> some AsyncSequence<InterfaceSnapshot, Never> & Sendable {
        try requireOpen()
        let reports = channels.live.stream(
            initial: publication.sent.keys.sorted().compactMap { ref in
                publication.sent[ref]?.snapshot.map { snapshot in
                    .observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: snapshot, user: .current))
                }
            })
        await watch(.active)
        try requireOpen()
        return reports.compactMap { message in message.observation?.observation }
    }

    func reference(for locator: Locator) -> Int { elementReferences.liveReference(for: locator) ?? intern(locator) }

    public func locate(_ locator: Locator) async throws(AutomationError) -> ElementReference {
        try requireOpen()
        let ref = reference(for: locator)
        let expected = elementReferences.located[ref].flatMap { id in elementReferences.bindings[id].map { (id: id, binding: $0) } }
        let element = try await resolve(ref)
        try requireOpen()
        try AutomationError.require(elementReferences.liveReference(for: locator) == ref, stale(ref))
        let current = try scopedElement(.control(ref), matching: expected)
        try AutomationError.require(current.element == element, stale(ref))
        try AutomationError.require(policy.limits.references > 0, .absent)
        let reference = bind(current)
        pruneHandles()
        return reference
    }

    public func interface(_ scope: InterfaceTree.ReadScope = .application, known: InterfaceTree.CachedContainers? = nil) async throws(AutomationError) -> InterfaceTree {
        _ = await channels.stepped.stream(initial: [()]).first { @Sendable _ in Self.stepping ? true : await self.interfaceReady }
        try requireOpen()
        await watch(.active)
        _ = await update(reconciling: known != nil && !absorbed)
        let isCompleted = await webContentCompleted()
        let cached: InterfaceTree.CachedContainers? =
            switch (scope, known) {
            case (.application, let known?): await shifted() || isCompleted ? nil : known
            case (_, _): nil
            }
        try requireOpen()
        reconciliation.interfaceReads += 1
        defer {
            reconciliation.interfaceReads -= 1
            pruneHandles()
        }
        return switch scope {
        case .application: try await applicationInterface(recognizing: cached)
        case .container(let ref): try await containerInterface(ref)
        case .menu(let ref): try await level(of: ref)
        case .rows(let ref, let from, let count): try await rowInterface(of: ref, from: from, count: count)
        case .text(let ref): try await textInterface(of: ref)
        case .menus: try await menuInterface()
        }
    }

    private func applicationInterface(recognizing cached: InterfaceTree.CachedContainers?) async throws(AutomationError) -> InterfaceTree {
        let verified: Set<Locator> = cached.flatMap { cached in cached.build == build ? cached.containers : nil } ?? []
        let app = try await application()
        let held = open.values.filter { $0.parent == nil && $0.kind != .menu && verified.contains($0.locator.stored) }
        let kept = Set(held.compactMap { elementReferences.located[$0.ref] }).subtracting(reconciliation.invalidated)
        let full = Set(windows(of: app.element)).union(app.element.menuBars.keys).subtracting(kept)
        let read = try await snapshot(of: app, full: full, recognizing: cached?.labels ?? [])
        let dragged = read.windows.first { row in row.layer == DesktopCursor.draggingWindowLevel && row.onScreen }?.frame
        let cursor = instance.isActive ? await connection.desktopCursor(dragging: .frame(dragged))?.shape : nil
        let tree = try await merged(read)
        let pointer = cursor == nil && dragged == nil ? nil : InterfaceTree.Pointer(cursor: cursor, draggingFrame: dragged)
        let result = InterfaceTree(
            sequence: tree.sequence,
            retaining: tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                + open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }, located: elementReferences.located,
            drawn: elementReferences.drawn, pointer: pointer)
        return try await includingMenus(in: result, since: app.asked)
    }

    private func menuInterface() async throws(AutomationError) -> InterfaceTree {
        let app = try await application()
        let tree = try await merged(try await snapshot(of: app, full: Set(app.element.menuBars.keys))).filter { container in
            container.kind == .menuBar || container.kind == .statusItem || container.kind == .menu
        }
        return try await includingMenus(in: tree, since: app.asked)
    }

    private func containerInterface(_ ref: Int) async throws(AutomationError) -> InterfaceTree {
        let within = open[ref] ?? bars[ref]
        return switch (within, within.flatMap { root(of: $0.locator) }) {
        case (let menu?, _) where menu.kind == .menu: try AutomationError.require(await tracked([menu]), or: stale(ref))
        case (let held?, let root?):
            try await merged(try await snapshot(of: try await application(), full: [elementReferences.located[ref] ?? root])).filter { $0.locator.steps.starts(with: held.locator.steps) }
        case (_, _): throw stale(ref)
        }
    }

    private func rowInterface(of ref: Int, from: Int, count: Int) async throws(AutomationError) -> InterfaceTree {
        let (asked, generation) = (accessibility.currentInstant(), sequence)
        let end = from.addingReportingOverflow(count)
        try AutomationError.require(from >= 0 && count >= 0 && !end.overflow, .invalidStep(field: .range, rules: [.invalidRowRange]))
        let window = from..<end.partialValue
        let (collection, target, control, container, root) = try held(ref)
        let scope = elementReferences.located[container] ?? root
        let read: AccessibilitySnapshot
        let members: (rows: [Element], offset: Int, slice: Range<Int>?)
        do {
            let positions = try await count == 0 ? [] : AutomationError.catching { try await scrollPositions(from: target) }
            defer { await restoreScroll(positions) }
            members = try await count == 0 ? ([], from, nil) : AutomationError.catching { try await rows(of: target, role: control.role, in: window) }
            try requireOpen(at: generation, since: asked)
            let page = AccessibilitySnapshot.Page(collection: collection, rows: members.rows.map(intern), offset: members.offset)
            read = try await snapshot(of: try await application(), full: [scope], page: page, startingAt: (asked, generation))
        }
        try requireOpen(at: generation, since: asked)
        let tree = try project(read, retaining: container)
        let byID: [ElementID: ElementSnapshot<ElementID>] = read.elements.keyed(by: \.id) { _, first, next in first.withholding >= next.withholding ? first : next }
        let isCurrent = tree.located[ref] == collection && elementReferences.matches(ref, in: tree) && elementReferences.matches(container, in: tree)
        let node = try AutomationError.require(isCurrent ? byID[collection] : nil, or: stale(ref))
        let included = Set(node.members(in: byID, paging: read.page, within: members.slice))
        let selected = Set(tree.located.filter { included.contains($0.value) }.keys)
        let controls: [Int: Control] = tree.containers.first { $0.ref == container }?.controls.keyed(by: \.ref) ?? [:]
        let ancestry = { @Sendable (control: Control) in Swift.sequence(first: control) { member in member.collection.parent.flatMap { controls[$0] } }.prefix(controls.count) }
        let visible = controls.values.filter { control in
            let path = ancestry(control)
            return (control.ref == ref || path.contains { selected.contains($0.ref) }) && path.allSatisfy { elementReferences.matches($0, in: tree, container: container, admittingNew: true) }
        }
        let refs = Set(visible.map(\.ref))
        let required = Set(visible.flatMap { ancestry($0).map(\.ref) })
        try AutomationError.require(controls[ref]?.kind == .collection && refs.contains(ref), stale(ref))
        let page = tree.filter({ $0.ref == container }, controls: { required.contains($0.ref) })
        let (removed, moved) = elementReferences.reconcile(visible, in: ref, range: window, total: controls[ref]?.total)
        locate(page)
        let updated = moved.isEmpty && removed.isEmpty ? nil : open[container]?.replacingControls(moved, removing: removed)
        open[container] = updated ?? open[container]
        publication.sent[container]?.snapshot = updated == nil ? publication.sent[container]?.snapshot : nil
        reconciliation.invalidated.formUnion(updated == nil ? [] : [root])
        sequence += updated == nil ? 0 : 1
        return published(page, accepting: [container], showing: refs)
    }

    private func rows(of collection: Element, role: NSAccessibility.Role, in window: Range<Int>) async throws(AccessibilityError) -> (rows: [Element], offset: Int, slice: Range<Int>?) {
        switch role {
        case .outline: (try await collection.children(), 0, window)
        case .list: (try await collection.children(range: window), window.lowerBound, nil)
        case _: (try await collection.rows(range: window), window.lowerBound, nil)
        }
    }

    private func textInterface(of ref: Int) async throws(AutomationError) -> InterfaceTree {
        let (asked, generation) = (accessibility.currentInstant(), sequence)
        let (id, element, _, container, root) = try held(ref)
        let scope = elementReferences.located[container] ?? root
        let read = try await snapshot(of: try await application(), full: [scope], reaching: id, startingAt: (asked, generation))
        let matching = read.elements.lazy.filter { node in node.id == id && !node.invalidated }
        let sample = try AutomationError.require(matching.max { first, second in first.withholding < second.withholding }, or: .unanswered)
        let visible = sample.values[.visibleCharacterRange]?.characterRange.flatMap { range in range.isEmpty ? nil : TextRangeAnchor.indexed(range) }
        let styles = sample.canDisclose ? await Result { () async throws(AccessibilityError) in try await element.textRuns(in: visible) } : nil
        let reasked = styles == nil ? asked : accessibility.currentInstant()
        let current = try await styles == nil ? sample : self.read(element.rawValue, requesting: Self.contentRequest, startingAt: reasked).mapError(AutomationError.init).get()
        try requireOpen()
        let related = [element.rawValue, elementReferences.handles[scope]].compactMap(\.self)
        let fields = sample.observations.filter { field in Self.contentRequest.attributes?.contains(field.name) == true }
        let isBound = current.id == id && elementReferences.located[ref] == id && elementReferences.bindings[id] == element
        try AutomationError.require(isBound && hasCurrentContent(related, since: asked, at: generation), .unanswered)
        retireElements(current.invalidated ? [element.rawValue] : [])
        try AutomationError.require(!current.invalidated, stale(ref))
        let isUnchanged = styles?.success != nil && current.canDisclose && current.subrole == sample.subrole && fields.allSatisfy(current.observations.contains)
        try restate(isUnchanged ? [] : [current], asked: reasked)
        try AutomationError.require(styles == nil || current.canDisclose, .secureField)
        let styled = try styles?.mapError(AutomationError.init).get()
        try AutomationError.require(styles == nil || isUnchanged, .unanswered)
        func reference(_ target: Element) -> ElementID? {
            elementReferences.identities[target.rawValue].flatMap { id in elementReferences.bindings[id] == target && SessionElement(target)?.isCurrent(in: instance.process) == true ? id : nil }
        }
        let runs = styled?.map { run in run.resolving(reference) }
        let page = try project(read.with { $0.runs[id] = runs }, retaining: container).filter { $0.ref == container }
        try AutomationError.require(page.located[ref] == id && elementReferences.matches(container, in: page), stale(ref))
        locate(page)
        let accepted = published(page, accepting: [container])
        let owner = accepted.containers.first
        switch (owner, owner?.controls.firstIndex { control in control.ref == ref }) {
        case (.some, .some) where styled == nil: return accepted
        case (var visible?, let index?):
            let named = accepted.located.filter { ref, id in page.located[ref] == id }
            visible.controls[index].text.runs = visible.controls[index].runs?.map { run in run.resolving { reference in named[reference].map { _ in reference } } }
            try restate([sample], showing: visible.controls[index], asked: read.asked)
            return InterfaceTree(sequence: sequence, retaining: [visible], located: accepted.located, drawn: accepted.drawn, pointer: accepted.pointer)
        case (nil, _), (_, nil): throw stale(ref)
        }
    }

    private func includingMenus(in tree: InterfaceTree, since asked: ContinuousClock.Instant) async throws(AutomationError) -> InterfaceTree {
        let menus = try await drawnMenus()
        try requireOpen(at: menus?.sequence ?? tree.sequence, since: asked)
        try AutomationError.require(asked == reconciliation.applicationRead, .unanswered)
        return tree.appending(menus)
    }

    private func scrollPositions(from source: Element) async throws(AccessibilityError) -> [(bar: Element, before: Double)] {
        let request = ElementSnapshotRequest(attributes: [.parent, .verticalScrollBar, .horizontalScrollBar])
        let starts = [source].filter { $0 != applicationRoot }
        let ancestry = try await Traversal<Element, [Element]>(from: starts, levels: nil, offset: 0, limit: .max, budget: policy.limits.ancestors).completed {
            visits async throws(AccessibilityError) in
            try await accessibility.snapshots(visits.map { ($0.node, request) }).map { reply throws(AccessibilityError) -> Traversal<Element, [Element]>.Reading? in
                let read = try reply.get()
                let parent = try Result { () throws(AccessibilityError) in try read.value(\.parent) }.observedValue
                let vertical = try Result { () throws(AccessibilityError) in try read.value(\.verticalScrollBar) }.observedValue
                let horizontal = try Result { () throws(AccessibilityError) in try read.value(\.horizontalScrollBar) }.observedValue
                return .init(children: [parent].compactMap(\.self).filter { $0 != applicationRoot }, match: [vertical, horizontal].compactMap(\.self))
            }
        }
        try AccessibilityError.checkCancellation()
        try ancestry.limits.first.map { limit in AccessibilityError.incomplete(limit) }?.raise()
        return try await OrderedSet(ancestry.matches.joined()).concurrentMap { bar async throws(AccessibilityError) in
            let before = try await bar.value().number.required()
            try AccessibilityError.require(before.isFinite, .malformed)
            return (bar, before)
        }
    }

    private func restoreScroll(_ positions: [(bar: Element, before: Double)]) async {
        let failures = await withTaskCancellationShield {
            await Array(
                positions.async.compactMap { bar, before async -> AutomationError? in
                    let after = await Result { () async throws(AccessibilityError) in
                        try await bar.access(priority: .high, ignoringCircuit: true, call: .action) { raw throws(AccessibilityError) -> Double? in
                            let current = try raw.observation(of: .value).requiredValue().number.required()
                            try AccessibilityError.require(current.isFinite, .malformed)
                            switch current {
                            case before: return before
                            case _:
                                try raw.set(.value, to: .real(value: before))
                                return try raw.value(.value)?.number
                            }
                        }
                    }
                    return switch after {
                    case .success(before): nil
                    case .success(let after?) where !after.isFinite: AutomationError(AccessibilityError.malformed)
                    case .success(let after): .readBack(after.map(AttributeScalar.number))
                    case .failure(let failure): AutomationError(failure)
                    }
                })
        }
        failures.forEach { failure in report(failure) }
    }

    private func held(_ ref: Int) throws(AutomationError) -> (id: ElementID, element: Element, control: Control, container: Int, root: ElementID) {
        let held: (control: Control, container: Int)? = elementReferences.controls[ref]
        let id = elementReferences.located[ref]
        let element = id.flatMap { elementReferences.bindings[$0] }
        return switch (id, element, held, held.flatMap { root(of: $0.control.locator) }) {
        case (let id?, let target?, let entry?, let root?) where SessionElement(target)?.isCurrent(in: instance.process) == true: (id, target, entry.control, entry.container, root)
        case (.some, .some, .some, .some): throw .outsideClaim
        case (_, _, _, _): throw stale(ref)
        }
    }

    @discardableResult func readMenuBars(for steps: [Locator.Step]? = nil) async throws(AutomationError) -> InterfaceTree? {
        try await bars.isEmpty && steps.map { $0.first?.role == .element(.menuBar) } != false ? interface(.menus) : nil
    }
}

extension InterfaceTree {
    fileprivate static func references(in containers: [Container], includingMenus: Bool = true) -> Set<Int> {
        let controls = containers.flatMap(\.controls)
        let options = controls.flatMap { $0.interaction.options ?? [] }
        let refs = Set(containers.map(\.ref)).union(controls.map(\.ref)).union(options.map(\.ref))
        return includingMenus ? refs.union(controls.compactMap(\.interaction.opens)) : refs
    }

    fileprivate init(sequence: Int, retaining containers: [Container], located: [Int: ElementID], drawn: [Int: (window: CGWindowID, frame: CGRect)], pointer: Pointer?) {
        let refs = Self.references(in: containers)
        self.init(sequence: sequence, containers: containers, located: located.filter { refs.contains($0.key) }, drawn: drawn.filter { refs.contains($0.key) }, pointer: pointer)
    }

    fileprivate func filter(_ isIncluded: (Container) -> Bool, controls shown: (Control) -> Bool = { _ in true }) -> Self {
        InterfaceTree(
            sequence: sequence,
            retaining: containers.filter(isIncluded).map { container in
                var kept = container
                kept.controls = container.controls.filter(shown)
                return kept
            }, located: located, drawn: drawn, pointer: pointer)
    }

    fileprivate func appending(_ other: Self?) -> Self {
        other.map { other in
            let refreshed = Set(other.containers.map(\.ref))
            return InterfaceTree(
                sequence: other.sequence, retaining: containers.filter { !refreshed.contains($0.ref) } + other.containers, located: located.merging(other.located) { _, read in read },
                drawn: drawn.merging(other.drawn) { _, read in read }, pointer: pointer)
        } ?? self
    }
}

extension AXUIElement { var hasRemoteAccessibilityProvider: Bool { actualProcess.map { answering in answering != process } ?? false } }
