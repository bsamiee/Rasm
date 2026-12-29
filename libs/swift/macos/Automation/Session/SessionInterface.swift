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
    private static let menuCommands: [NSAccessibility.Attribute] = [.menuItemCmdChar, .menuItemCmdGlyph, .menuItemCmdModifiers, .menuItemCmdVirtualKey, .menuItemMarkChar, .menuItemPrimaryUIElement]

    private static let leafAttributes: [NSAccessibility.Attribute] = [
        .role, .subrole, .roleDescription, .identifier, .domIdentifier, .title, .description, .attributedDescription, .embeddedImageDescriptionAttribute, .filename, .help, .userInputLabels, .url,
        .position, .size, .parent, .children, .titleUIElement, .linkedUIElements, .sections, .tabs, .value, .containsProtectedContent, .enabled, .focused, .selected, .expanded, .disclosing,
        .alternateUIVisible, .edited, .required, .invalid, .ariaCurrent, .hasPopup, .popupValue, .minValue, .maxValue, .valueIncrement, .valueWraps, .valueDescription, .orientation, .sortDirection,
        .modal, .columns, .rowCount, .header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index, .ariaPosInSet, .contentSize, .horizontalScrollBar, .verticalScrollBar, .placeholderValue,
        .selectedTextRange, .selectedTextRanges, .textInputMarkedRangeAttribute, .visibleCharacterRange, .numberOfCharacters, .insertionPointLineNumber
    ]

    private static let treeAttributes: [NSAccessibility.Attribute] =
        leafAttributes + menuCommands + [
            .childrenInNavigationOrderAttribute, .window, .topLevelUIElement, .document, .fullScreen, .minimized, .loaded, .loadingProgress, .defaultButton, .cancelButton, .closeButton,
            .minimizeButton, .zoomButton, .fullScreenButton, .visibleColumns, .visibleRows, .visibleChildren
        ]

    private static let standardAttributes: [NSAccessibility.Attribute] =
        treeAttributes + [.chromeAXNodeId, .activationPoint, .editableAncestor, .allowedValues, .selectedText, .headingLevelAttribute, .languageAttribute, .visitedAttribute, .blockQuoteLevelAttribute]

    private static let applicationAttributes: [NSAccessibility.Attribute] = [
        .role, .title, .windows, .menuBar, .extrasMenuBar, .focusedUIElement, .focusedWindow, .frontmost, .hidden, .languageAttribute, .preferredLanguage
    ]

    private static let windowHeaderAttributes: [NSAccessibility.Attribute] = [
        .role, .subrole, .identifier, .domIdentifier, .title, .description, .attributedDescription, .document, .parent, .window, .modal, .fullScreen, .minimized, .position, .size
    ]

    private static let menuAttributes: [NSAccessibility.Attribute] =
        [
            .role, .subrole, .roleDescription, .identifier, .title, .description, .attributedDescription, .help, .userInputLabels, .position, .size, .parent, .children,
            .childrenInNavigationOrderAttribute, .linkedUIElements, .modal, .value, .enabled, .focused, .selected, .expanded, .alternateUIVisible, .hasPopup, .popupValue, .containsProtectedContent
        ] + menuCommands

    private static let roleScopedAttributes: [(attributes: [NSAccessibility.Attribute], roles: Set<NSAccessibility.Role>)] = [
        ([.document, .fullScreen, .minimized, .defaultButton, .cancelButton, .closeButton, .minimizeButton, .zoomButton, .fullScreenButton], [.window, .sheet, .drawer, .popover, .unknown]),
        ([.loaded, .loadingProgress], [.webAreaRole, .group, .unknown]), ([.headingLevelAttribute], [.headingRole, .unknown]), ([.visitedAttribute], [.link, .unknown]),
        ([.embeddedImageDescriptionAttribute], [.image, .unknown]), (menuCommands, [.menuItem, .menuBarItem, .unknown]),
        ([.contentSize, .horizontalScrollBar, .verticalScrollBar], [.scrollArea, .unknown]), ([.tabs], [.tabGroup, .unknown]), ([.rowCount], [.table, .outline, .list, .browser, .grid]),
        ([.columns, .visibleColumns, .visibleRows, .visibleChildren, .sortDirection], [.table, .outline, .list, .browser, .grid, .column, .button, .cell, .group, .unknown]),
        ([.header, .columnIndexRange, .disclosedByRow, .disclosureLevel, .index], [.table, .outline, .list, .browser, .grid, .column, .row, .cell, .disclosureTriangle, .group, .unknown]),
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

    private static let rolesByDetail: [Details: Set<NSAccessibility.Role>] = [.rowCount: [.table, .outline, .list, .browser, .grid], .window: [.window, .sheet, .popover, .drawer, .menu]]
    private static let actionDetails: Details = [.actions, .actionDescriptions]

    private static func profile(_ attributes: [NSAccessibility.Attribute], reading details: Details) -> Self {
        let recoverProtection = attributes.contains(.subrole) && attributes.contains(.containsProtectedContent)
        return Self(
            attributes: attributes, details: details, rolesByAttribute: rolesByAttribute, rolesByDetail: rolesByDetail, retryingOmissions: recoverProtection,
            excludingActionDescriptions: [.raise, .scrollToVisibleAction])
    }

    static let standard = profile(standardAttributes, reading: [.actions, .settableValue, .rowCount, .window])
    static let tree = profile(treeAttributes, reading: actionDetails.union([.rowCount, .window]))
    static let leaf = profile(leafAttributes, reading: actionDetails.union(.rowCount))
    static let page: Self = {
        let supplied: Set<NSAccessibility.Attribute> = [.children, .childrenInNavigationOrderAttribute, .visibleChildren, .visibleRows]
        return profile(treeAttributes.filter { !supplied.contains($0) }, reading: tree.details)
    }()
    static let application = Self(attributes: applicationAttributes, counting: [.windows])
    static let windowHeader = profile(windowHeaderAttributes, reading: .window)
    static let menu = profile(menuAttributes, reading: actionDetails.union(.window))
}

extension ApplicationSession.Reach {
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
    private static let discoveredSurfaceRoles: Set<NSAccessibility.Role> = [.sheet, .drawer, .popover]

    // --- [SNAPSHOTS]

    func read(_ element: AXUIElement, requesting request: ElementSnapshotRequest = .standard) async -> Result<ElementSnapshot<ElementID>, AccessibilityError> {
        await readBatch([(element, request)])[0]
    }

    func readBatch(_ requests: [(element: AXUIElement, request: ElementSnapshotRequest)]) async -> [Result<ElementSnapshot<ElementID>, AccessibilityError>] {
        let asked: ContinuousClock.Instant = .now
        let scope = instance.process
        let bindings = requests.map { request in
            Result { () throws(AccessibilityError) in
                switch request.element {
                case applicationElement: applicationRoot
                default: try elementReferences.binding(for: request.element)
                }
            }
        }
        let inputs: [(index: Int, element: Element, request: ElementSnapshotRequest)] = bindings.enumerated().compactMap { index, binding in
            binding[case: \.success].map { (index: index, element: $0, request: requests[index].request) }
        }
        let outcomes = await accessibility.snapshots(inputs.map { ($0.element, $0.request) })
        switch hasCurrentElements(since: asked) {
        case false: return requests.map { _ in .failure(.unanswered) }
        case true: break
        }
        let owned = inputs.indices.filter { inputs[$0].element.process == scope }.map { outcomes[$0] }
        switch owned.contains(where: { outcome in outcome[case: \.success] != nil }) {
        case true: recordAccessibilityReply(true, asked: asked)
        case false where owned.contains(where: { outcome in outcome[case: \.failure]?.cause == .unanswered }): recordAccessibilityReply(false, asked: asked)
        case false: ()
        }
        let replies = Dictionary(uniqueKeysWithValues: zip(inputs.map { $0.index }, outcomes))
        return bindings.enumerated().map { index, binding in
            let reply = binding.flatMap { _ in replies[index] ?? .failure(.missing) }
            return reply.map { snapshot in snapshot.map(intern) }
        }
    }

    func application() async throws(AutomationError) -> (element: ElementSnapshot<ElementID>, asked: ContinuousClock.Instant) {
        let asked = ContinuousClock.now
        let reply = await read(applicationElement, requesting: .application)
        try requireOpen()
        reconciliation.applicationRead = max(reconciliation.applicationRead ?? asked, asked)
        return (try reply.mapError(AutomationError.init).get(), asked)
    }

    func windows(of app: ElementSnapshot<ElementID>) -> OrderedSet<ElementID> {
        OrderedSet((app.values[.windows]?.elements ?? []) + reconciliation.notifiedWindows.values.map { element in intern(element) })
    }

    func listedWindows(in app: (element: ElementSnapshot<ElementID>, asked: ContinuousClock.Instant), including windows: Set<ElementID>) -> (ids: Set<ElementID>, asked: ContinuousClock.Instant)? {
        switch (app.element.values[.windows]?.list, app.element.metadata.counts[.windows]) {
        case (let slots?, .success(let count)?)
        where count == slots.count && app.asked == reconciliation.applicationRead && !app.element.invalidated && app.element.hasCompleteReferences(in: .windows): (windows, app.asked)
        default: nil
        }
    }

    func walk(
        _ starts: [(id: ElementID, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?, preferNewSurfaces: Bool = false, trees: Int = 1
    ) async throws(AutomationError) -> (elements: [ElementID: ElementSnapshot<ElementID>], headers: Set<ElementID>, truncated: [ElementID], prioritized: Set<ElementID>) {
        let (budget, isLimitless) = policy.walkBudget.multipliedReportingOverflow(by: trees)
        var walk = Walk<ElementSnapshot<ElementID>>(
            from: starts, budget: isLimitless ? .max : budget, patience: accessibility.policy.circuitBreakerFailureThreshold, prefersNewSurfaces: preferNewSurfaces)
        while let wave = try await visit(walk.next(isStopped: Task.isCancelled), page: page, room: walk.room) {
            walk.record(wave.answers, unanswered: wave.unanswered, asked: wave.asked) { node in node.values[.parent]?.element }
        }
        try AutomationError.checkCancellation()
        reconciliation.walked.merge(walk.stamped, uniquingKeysWith: max)
        await completeWebContent(of: walk.elements.values)
        return (walk.elements, walk.headers, walk.truncated, walk.prioritized)
    }

    private func visit(
        _ visits: [Walk<ElementSnapshot<ElementID>>.Visit], page: AccessibilitySnapshot.Page?, room: Int
    ) async throws(AutomationError) -> (answers: [(visit: Walk<ElementSnapshot<ElementID>>.Visit, reading: Walk<ElementSnapshot<ElementID>>.Reading)], unanswered: Int, asked: ContinuousClock.Instant)?
    {
        switch visits.isEmpty {
        case true: return nil
        case false:
            let resolvable = visits.compactMap { visit in elementReferences.handle(visit.id).map { element in (visit: visit, element: element) } }
            let asked: ContinuousClock.Instant = .now
            let initial = await readBatch(
                resolvable.map { item in
                    let request: ElementSnapshotRequest =
                        switch page?.collection {
                        case let collection? where collection == item.visit.id: .page
                        default: item.visit.reach.request
                        }
                    return (item.element, request)
                })
            try AutomationError.checkCancellation()
            let raised = resolvable.indices.filter { index in
                let visit = resolvable[index].visit
                return visit.reach == .menu && page?.collection != visit.id && initial[index][case: \.success].map { reached(visit, $0).reach == .window } == true
            }
            let expanded = await readBatch(raised.map { index in (resolvable[index].element, .tree) })
            try AutomationError.checkCancellation()
            let reread = Dictionary(uniqueKeysWithValues: zip(raised, expanded))
            let batch = initial.enumerated().map { index, reply in reread[index] ?? reply }
            let denied = batch.lazy.compactMap { result in result[case: \.failure] }.first { failure in
                switch failure.cause {
                case .privacy: true
                case .accessibility(let status): status.code == .apiDisabled
                default: false
                }
            }
            switch denied {
            case let failure?: throw AutomationError(failure)
            case nil: ()
            }
            let capacity = max(0, room - resolvable.count)
            let remote = zip(resolvable, batch).compactMap { item, result -> (id: ElementID, element: Element)? in
                switch result {
                case .success(let node)
                where capacity > 0 && node.role == .webAreaRole && node.canDisclose && reached(item.visit, node).reach == .window && item.element.hasRemoteAccessibilityProvider:
                    elementReferences.bindings[node.id].map { (node.id, $0) }
                default: nil
                }
            }
            let searches = await remote.concurrentMap(maxConcurrent: max(1, accessibility.policy.maxConcurrentRequests)) { item in
                await Result { () async throws(AccessibilityError) in try await item.element.search(SearchPredicate(limit: capacity, visibleOnly: true)) }
            }
            try requireOpen(since: asked)
            let found = Dictionary(zip(remote.map(\.id), searches)) { first, _ in first }
            let answers = zip(resolvable, batch).map { item, result in (visit: item.visit, reading: reading(of: result, at: item.visit, found: found[item.visit.id], capacity: capacity, page: page)) }
            let unresolved = Set(visits.map(\.id)).subtracting(resolvable.map(\.visit.id))
            let skipped = visits.filter { unresolved.contains($0.id) }.map { visit in (visit: visit, reading: Walk<ElementSnapshot<ElementID>>.Reading(truncated: [visit.parent ?? visit.id])) }
            return (answers + skipped, batch.count { result in result[case: \.failure]?.isUnanswered == true }, asked)
        }
    }

    private func reached(_ visit: Walk<ElementSnapshot<ElementID>>.Visit, _ node: ElementSnapshot<ElementID>) -> (reach: Reach, depth: Int) {
        switch (visit.reach, node.role) {
        case (.menu, let role?) where !menuRoles.contains(role): (.window, .max)
        case (.menu, _), (.window, _), (.leaf, _), (.application, _): (visit.reach, visit.depth)
        }
    }

    private func reading(
        of result: Result<ElementSnapshot<ElementID>, AccessibilityError>, at visit: Walk<ElementSnapshot<ElementID>>.Visit, found: Result<[Element], AccessibilityError>?, capacity: Int,
        page: AccessibilitySnapshot.Page?
    ) -> Walk<ElementSnapshot<ElementID>>.Reading {
        let failure = result[case: \.failure]?.cause
        switch result {
        case _ where failure == .notOpen || failure == .noSuchProcess || result[case: \.success]?.invalidated == true:
            retireElements([elementReferences.handles[visit.id]].compactMap(\.self))
            return .init(truncated: [visit.parent ?? visit.id])
        case .failure: return .init(truncated: [visit.parent ?? visit.id])
        case .success(let node):
            let (reach, depth) = reached(visit, node)
            let hits = found?[case: \.success] ?? []
            let visible = hits.map(intern).filter { child in child != node.id }
            let (children, below): ([ElementID], Reach)
            let relationships: [NSAccessibility.Attribute]
            switch reach {
            case .window where visit.parent != nil && node.role == .menu: return .init()
            case _ where node.hidesValue: (children, below, relationships) = ([], .leaf, [])
            case .application: (children, below, relationships) = ([], .application, [])
            case .leaf: (children, below, relationships) = ([], .leaf, [])
            case .window where node.role == .menuBar || node.role == .menuBarItem: (children, below, relationships) = (node.elementChildren, .menu, [.children])
            case .window where !visible.isEmpty: (children, below, relationships) = (visible, .leaf, [])
            case .window where page?.collection == node.id: (children, below, relationships) = (node.children(paging: page), .window, [])
            case .window where node.role == .table || node.role == .outline:
                (children, below) = (node.children(paging: page), .window)
                relationships =
                    switch node.values[.visibleRows]?.elements.first {
                    case .some: [.visibleRows, .header, .visibleColumns]
                    case nil: [.children, .visibleRows]
                    }
            case .window where node.role == .list: (children, below, relationships) = (node.children(paging: page), .window, [.children, .visibleChildren])
            case .window where node.role == .tabGroup: (children, below, relationships) = (node.elementChildren, .window, [.children, .tabs])
            case .window: (children, below, relationships) = (node.elementChildren, .window, [.children])
            case .menu where depth > 0: (children, below, relationships) = (node.elementChildren, .menu, [.children])
            case .menu: (children, below, relationships) = ([], .menu, [])
            }
            let isCut =
                switch found {
                case .failure(let failure)?: !failure.isAbsent
                case .success?: hits.count == capacity && !hits.isEmpty
                case nil: capacity == 0 && node.role == .webAreaRole
                }
            let isSurface = node.role.map(Self.discoveredSurfaceRoles.contains) == true
            let above = (node.values[.parent]?.elements ?? []) + (isSurface ? node.values[.window]?.elements ?? [] : [])
            let handles = elementReferences.handles
            let origin = applicationElement
            let climb = above.filter { parent in reach != .menu && node.role != .window && parent != node.id && handles[parent] != origin }
            let partial = isCut || node.role == nil || relationships.contains { !node.hasCompleteReferences(in: $0) }
            return .init(
                node: visible.isEmpty ? node : node.merging([.children: .list(values: visible.map(AttributeValue<ElementID>.element(id:)))]), depth: reach == .application ? nil : depth,
                next: climb.map { parent in .init(id: parent, parent: nil, reach: .application, depth: 0) }
                    + children.map { child in .init(id: child, parent: node.id, reach: below, depth: depth - 1) }, truncated: [node.id].filter { _ in partial },
                isNewSurface: isSurface && visit.parent != nil && openContainer(for: node.id) == nil)
        }
    }

    func snapshot(
        of app: (element: ElementSnapshot<ElementID>, asked: ContinuousClock.Instant), full: Set<ElementID>, reaching target: ElementID? = nil, page: AccessibilitySnapshot.Page? = nil,
        recognizing labels: Set<String>? = nil, preferNewSurfaces: Bool = false
    ) async throws(AutomationError) -> AccessibilitySnapshot {
        let revision = sequence
        let windows = self.windows(of: app.element)
        let menuBars = app.element.menuBars
        let bars: [ElementID] = menuBars.keys.elements.filter(full.contains)
        let inner: [ElementID] = full.filter { id in !windows.contains(id) && menuBars[id] == nil }.sorted { first, second in first.rawValue < second.rawValue }
        let starts: [(id: ElementID, reach: Reach, depth: Int)] =
            windows.filter(full.contains).map { window in (window, .window, 0) } + bars.map { bar in (bar, .menu, 1) } + inner.map { scope in (scope, .window, 0) }
            + [page?.collection, target].compactMap(\.self).map { hit in (hit, .window, Int.max) }
        let walked = try await walk(starts, page: page, preferNewSurfaces: preferNewSurfaces)
        try requireOpen(at: revision)
        let effectiveFull = walked.prioritized.isEmpty ? full : walked.prioritized
        let effectiveHeaders = walked.prioritized.isEmpty ? walked.headers : walked.headers.union(full.subtracting(walked.prioritized))
        switch Set(walked.elements.values.compactMap(\.window)).isSubset(of: reconciliation.rows.map(\.number)) {
        case true: ()
        case false: refresh()
        }
        let read = AccessibilitySnapshot(
            elements: Array(walked.elements.values), roots: windows.elements + bars, windows: self.windows(blocking: false), documents: Array(openCommandDocuments),
            regular: instance.activationPolicy == .regular, focused: app.element.values[.focusedUIElement]?.element, truncated: walked.truncated, bars: menuBars,
            listedWindows: listedWindows(in: app, including: Set(windows)), full: effectiveFull, headers: effectiveHeaders, prioritized: !walked.prioritized.isEmpty, page: page)
        let (described, hosts, _) = read.coverage(within: policy.windowFrameMatchTolerance)
        let remote: [InstanceState.Window] = read.windows.filter { row in row.remote != nil && !described.contains(row.number) && (row.container == nil || hosts[row.number] != nil) }
        let records: IdentifiedArrayOf<WindowRecord> =
            switch remote.isEmpty {
            case true: []
            case false: try AutomationError.catching { try connection.windows() }
            }
        let generation = sequence
        let asked = ContinuousClock.now
        let servedElements: [(element: Element, host: ElementID?)] =
            (try await remote.concurrentMap { [accessibility] row async throws(AutomationError) -> (element: Element, host: ElementID?)? in
                let owner = row.remote.flatMap { number in records[id: number]?.ownerPID }
                return switch owner {
                case let owner?:
                    try await AutomationError.catching {
                        try await accessibility.application(pid: owner).access { application throws(AccessibilityError) in
                            try application.windows().first { element in element.drawingWindow(using: records) == row.number }.map { element throws(AccessibilityError) in
                                (try accessibility.element(element), hosts[row.number])
                            }
                        }
                    }
                case nil: nil
                }
            }).compactMap(\.self)
        try requireOpen(at: generation, since: asked)
        let served: [(id: ElementID, host: ElementID?)] = servedElements.map { entry in (id: intern(entry.element), host: entry.host) }
        let remoteWalked = try await walk(served.map { entry in (entry.id, Reach.window, Int.max) }, page: page)
        let linked: [(ElementID, [NSAccessibility.Attribute: AttributeValue<ElementID>])] = served.flatMap { entry in
            entry.host.map { host in
                [
                    (host, [NSAccessibility.Attribute.children: AttributeValue<ElementID>.list(values: [.element(id: entry.id)])]),
                    (entry.id, [NSAccessibility.Attribute.parent: AttributeValue<ElementID>.element(id: host)])
                ]
            } ?? []
        }
        let links: [ElementID: [NSAccessibility.Attribute: AttributeValue<ElementID>]] = Dictionary(linked) { first, _ in first }
        let unhosted: [ElementID] = served.filter { entry in entry.host == nil }.map(\.id)
        let linkedElements: [ElementSnapshot<ElementID>] = (read.elements + remoteWalked.elements.values).map { element in links[element.id].map(element.merging) ?? element }
        let anchors: [ElementID: AccessibilitySnapshot.Anchor] = Dictionary(
            linkedElements.compactMap { element in
                openContainer(for: element.id).flatMap { held in
                    held.kind == .menu ? nil : (element.id, AccessibilitySnapshot.Anchor(locator: held.locator, parent: held.parent, window: held.window, title: held.title))
                }
            }
        ) { first, _ in first }
        let assembled = AccessibilitySnapshot(
            elements: linkedElements, roots: read.roots + unhosted, windows: read.windows, documents: read.documents, regular: read.regular, focused: read.focused,
            truncated: read.truncated + remoteWalked.truncated, bars: read.bars, listedWindows: read.listedWindows, full: read.full.union(unhosted), headers: read.headers.union(remoteWalked.headers),
            prioritized: read.prioritized, page: read.page, anchors: anchors)
        let recognized: [CGWindowID: [RecognizedText]] =
            switch labels {
            case let labels?: try await recognizeText(in: assembled.coverage(within: policy.windowFrameMatchTolerance).drawn.filter(\.popUp).map(\.window.number), labels: labels)
            case nil: [:]
            }
        try requireOpen(at: generation)
        return assembled.with { snapshot in snapshot.recognized = recognized }
    }

    // --- [CONTAINERS]

    private func openContainer(for id: ElementID) -> Container? {
        let owners = elementReferences.referencesByElement()
        return owners[id].flatMap { ref in open[ref] }
    }

    func differs(_ container: Container, in tree: InterfaceTree) -> Bool {
        (open[container.ref] ?? bars[container.ref]) != container || !elementReferences.matches(container.ref, in: tree) || container.controls.contains { !elementReferences.matches($0, in: tree) }
    }

    func merged(_ sampled: AccessibilitySnapshot) async throws(AutomationError) -> InterfaceTree {
        let asked = ContinuousClock.now
        let handles = elementReferences.handles
        let retired = Set(sampled.elements.lazy.filter { handles[$0.id] == nil }.map(\.id))
        let snapshot = sampled.with { snapshot in
            snapshot.truncated += snapshot.elements.filter { retired.contains($0.id) || $0.children.contains(where: retired.contains) }.map(\.id)
            snapshot.elements.removeAll { retired.contains($0.id) }
        }
        let read = InterfaceTree(snapshot, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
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
            case let id? where container.truncated && !snapshot.headers.contains(id):
                self.open[container.ref] == nil && self.bars[container.ref] == nil && self.elementReferences.located[container.ref] == nil && self.elementReferences.drawn[container.ref] == nil
            default: false
            }
        }
        let menuBars = barsRead.filter(accepts)
        let fresh = OrderedDictionary(contents.filter(accepts).map { ($0.ref, $0) }) { first, _ in first }
        let opened = Set(fresh.keys.filter { open[$0] == nil })
        let accepted = Set(fresh.keys).union(menuBars.map(\.ref)).union(read.containers.lazy.filter { !$0.truncated && read.drawn[$0.ref] != nil }.map(\.ref))
        let retainedAnswers = Set(
            secured.compactMap { ref, answer -> Int? in
                switch fresh[ref] {
                case let held?
                where held.prompting && held.controls.contains(where: { $0.ref == answer.ref && $0.subrole == .secureTextField }) && read.located[answer.ref] == elementReferences.located[answer.ref]:
                    ref
                default: nil
                }
            })
        let secureChecks: [(container: Int, field: Control, element: Element)] = fresh.values.filter { $0.prompting && !retainedAnswers.contains($0.ref) }.compactMap { container in
            container.controls.first { control in control.subrole == .secureTextField }.flatMap { field in
                read.located[field.ref].flatMap { elementReferences.bindings[$0] }.map { (container.ref, field, $0) }
            }
        }
        let secureReads = await secureChecks.concurrentMap(maxConcurrent: max(1, accessibility.policy.maxConcurrentRequests)) { check in
            await Result { () async throws(AccessibilityError) in try await check.element.value.isSettable() }
        }
        try requireOpen(at: read.sequence, since: asked)
        let obscured = snapshot.elements.filter { $0.hidesValue && !snapshot.headers.contains($0.id) }
        switch obscured.isEmpty {
        case true: ()
        case false:
            let retained = elementReferences.controls.compactMap { ref, entry in accepted.contains(entry.container) ? nil : elementReferences.located[ref] }
            let held = Set(retained)
            _ = try restate(obscured.filter { held.contains($0.id) })
        }
        let answers = try zip(secureChecks, secureReads).map { check, read throws(AutomationError) -> (Int, InstanceEvent.Answer)? in
            switch read {
            case .success(true): nil
            case .success(false): (check.container, InstanceEvent.Answer(ref: check.field.ref, label: check.field.label?.text))
            case .failure(let failure) where failure.cause == .notOpen || failure.cause == .noSuchProcess || failure.isAbsent || failure.isUnanswered: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let entered = Dictionary(uniqueKeysWithValues: answers.compactMap(\.self))
        let listing: Set<ElementID>? =
            switch snapshot.listedWindows {
            case let sample? where sample.asked == reconciliation.applicationRead: sample.ids
            default: nil
            }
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
                    default: scope(container).map(complete.contains) == true
                    }
                return container.kind != .menu && current[container.ref] == nil && (vanished || scoped)
            })
        reconciliation.listedWindows = listed
        reconciliation.invalidated.subtract(complete)
        reconciliation.invalidated.formUnion(snapshot.full.intersection(partial))
        let changed = (Array(fresh.values) + menuBars).filter { differs($0, in: read) }
        sequence += changed.count
        let restated: [(held: Control, read: Control)] = changed.flatMap(\.controls).compactMap { control in
            switch elementReferences.controls[control.ref] {
            case let held? where held.control != control && read.located[control.ref] != nil && elementReferences.matches(control.ref, in: read): (held.control, control)
            default: nil
            }
        }
        locate(read, replacing: accepted)
        secured = secured.filter { fresh[$0.key] == nil || retainedAnswers.contains($0.key) }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars.merge(menuBars.map { bar in (bar.ref, bar) }) { _, read in read }
        restated.forEach { held, read in
            let changedValue = read.value != nil && held.value != read.value
            let changes: [(Bool, InstanceEvent.Change?)] = [
                (changedValue, read.value.map { .value(control: read.ref, kind: read.kind, value: $0) }),
                (changedValue || held.selected != read.selected, read.selected.map { .selection(control: read.ref, kind: read.kind, evidence: $0) })
            ]
            changes.filter(\.0).compactMap(\.1).forEach(emit)
        }
        restated.filter { $0.read.label != nil && $0.held.label != $0.read.label }.forEach { send(.signal(.retitled(control: $0.read.ref))) }
        restated.filter { $0.read.expanded != nil && $0.held.expanded != $0.read.expanded }.forEach { send(.signal(.expanded(control: $0.read.ref))) }
        let blocking = state.running?.status.unresponsive != nil
        let windowsChanged = !Set(fresh.values.compactMap(\.window)).isSubset(of: reconciliation.rows.map(\.number)) || windows(blocking: blocking) != state.running?.windows
        _ = windowsChanged ? refresh() : nil
        let retained = fresh.values.filter { open[$0.ref] != nil }
        retained.filter { container in opened.contains(container.ref) || entered[container.ref] != nil }.forEach { container in
            emit(InstanceEvent.Change(opened: container, active: instance.isActive, secure: entered[container.ref]))
        }
        try AutomationError.catching { try (retained.filter { $0.kind != .menu || opened.contains($0.ref) } + menuBars).forEach(observe) }
        return published(read, accepting: accepted)
    }

    func published(_ tree: InterfaceTree, accepting scopes: Set<Int>, showing controls: Set<Int>? = nil) -> InterfaceTree {
        let containers = tree.containers.filter { elementReferences.matches($0.ref, in: tree) }.compactMap { container -> Container? in
            switch (scopes.contains(container.ref), container.truncated) {
            case (false, false): return open[container.ref] ?? bars[container.ref]
            default:
                var visible = container
                visible.controls = container.controls.filter { controls?.contains($0.ref) != false && elementReferences.matches($0, in: tree) }
                return visible
            }
        }
        return InterfaceTree(sequence: sequence, retaining: containers, located: elementReferences.located, drawn: elementReferences.drawn, pointer: tree.pointer)
    }

    func observe(_ container: Container) throws(AutomationError) {
        let observation = try InterfaceSnapshot(
            container, in: open, build: build, opener: openedBy[container.ref], after: sent[container.ref], at: .now, locator: { ref in elementReferences.locators[ref] })
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    func shut(_ containers: [Container]) {
        let closed = OrderedSet(containers.map(\.ref)).compactMap { ref in open[ref] }
        let refs = Set(closed.map(\.ref))
        switch refs.isEmpty {
        case true: return
        case false: break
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
        elementReferences.release(refs)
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
        try requireOpen()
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
        try requireOpen()
        reconciliation.interfaceReads += 1
        defer {
            reconciliation.interfaceReads -= 1
            pruneHandles()
        }
        switch scope {
        case .application:
            let verified: Set<Locator> = cached.flatMap { cached in cached.build == build ? cached.containers : nil } ?? []
            let app = try await application()
            let kept = Set(open.values.filter { $0.parent == nil && $0.kind != .menu && verified.contains($0.locator.stored) }.compactMap { elementReferences.located[$0.ref] }).subtracting(
                reconciliation.invalidated)
            let full = Set(windows(of: app.element)).union(app.element.menuBars.keys).subtracting(kept)
            let read = try await snapshot(of: app, full: full, recognizing: cached?.labels ?? [])
            let generation = sequence
            let dragged = read.windows.first { row in row.layer == DesktopCursor.draggingWindowLevel && row.onScreen }?.frame
            let cursor: DesktopCursor? = instance.isActive ? await connection.desktopCursor(dragging: dragged) : nil
            try requireOpen(at: generation)
            let tree = try await merged(read)
            let pointer: InterfaceTree.Pointer? =
                switch (cursor?.shape, cursor?.draggingFrame ?? dragged) {
                case (nil, nil): nil
                case (let shape, let dragging): InterfaceTree.Pointer(cursor: shape, draggingFrame: dragging)
                }
            return try await InterfaceTree(
                sequence: tree.sequence,
                retaining: tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                    + open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }, located: elementReferences.located,
                drawn: elementReferences.drawn, pointer: pointer
            ).appending(drawnMenus())
        case .container(let ref):
            let within = open[ref] ?? bars[ref]
            return switch (within, within.flatMap { root(of: $0.locator) }) {
            case (let menu?, _) where menu.kind == .menu:
                switch try await tracked([menu]) {
                case let tree?: tree
                case nil: throw stale(ref)
                }
            case (let held?, let root?):
                try await merged(try await snapshot(of: try await application(), full: [elementReferences.located[ref] ?? root])).filter { $0.locator.steps.starts(with: held.locator.steps) }
            default: throw stale(ref)
            }
        case .menu(let ref): return try await level(of: ref)
        case .rows(let ref, let from, let count):
            let asked = ContinuousClock.now
            let generation = sequence
            let end = from.addingReportingOverflow(count)
            let window: Range<Int> =
                switch (from, count, end.overflow) {
                case (0..., 0..., false): from..<end.partialValue
                case (_, _, _): throw .invalidStep(field: .range, rules: [.invalidRowRange])
                }
            let (collection, target, control, container, root) = try held(ref)
            let scope = elementReferences.located[container] ?? root
            let read: AccessibilitySnapshot
            let membersRead: (rows: [Element], offset: Int, slice: Range<Int>?)
            do {
                let positions: [(bar: Element, before: Double)] =
                    switch count {
                    case 0: []
                    default: try await AutomationError.catching { try await scrollPositions(from: target) }
                    }
                defer { await restoreScroll(positions) }
                membersRead = try await AutomationError.catching {
                    switch (count, control.role) {
                    case (0, _): ([], from, nil)
                    case (_, .outline): (try await target.children(), 0, window)
                    case (_, .list): (try await target.children(range: window), from, nil)
                    default: (try await target.rows(range: window), from, nil)
                    }
                }
                try requireOpen(at: generation, since: asked)
                let page = AccessibilitySnapshot.Page(collection: collection, rows: membersRead.rows.map(intern), offset: membersRead.offset)
                read = try await snapshot(of: try await application(), full: [scope], page: page)
            }
            try requireOpen(at: generation, since: asked)
            let tree = InterfaceTree(read, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern)
            let byID: [ElementID: ElementSnapshot<ElementID>] = read.elements.keyed(by: \.id) { _, first, _ in first }
            let members: Set<ElementID> =
                switch (tree.located[ref], byID[collection]) {
                case (collection?, let node?) where elementReferences.matches(ref, in: tree) && elementReferences.matches(container, in: tree):
                    Set(node.members(in: byID, paging: read.page, within: membersRead.slice))
                default: throw stale(ref)
                }
            let selected = Set(tree.located.filter { members.contains($0.value) }.keys)
            let controls: [Int: Control] = tree.containers.first { $0.ref == container }?.controls.keyed(by: \.ref) ?? [:]
            let lineage = { @Sendable (control: Control) in Swift.sequence(first: control) { member in member.collection.parent.flatMap { controls[$0] } }.prefix(controls.count) }
            let visible = controls.values.filter { control in
                let path = lineage(control)
                return (control.ref == ref || path.contains { selected.contains($0.ref) }) && path.allSatisfy { elementReferences.matches($0, in: tree, admittingNew: true) }
            }
            let refs = Set(visible.map(\.ref))
            let required = Set(visible.flatMap { lineage($0).map(\.ref) })
            let page =
                switch controls[ref]?.kind {
                case .collection? where refs.contains(ref): tree.filter({ $0.ref == container }, controls: { required.contains($0.ref) })
                default: throw stale(ref)
                }
            _ = try restate(read.elements.filter(\.hidesValue))
            locate(page)
            return published(page, accepting: [container], showing: refs)
        case .text(let ref):
            let asked = ContinuousClock.now
            let generation = sequence
            let (id, element, _, container, root) = try held(ref)
            let scope = elementReferences.located[container] ?? root
            let read = try await snapshot(of: try await application(), full: [scope], reaching: id)
            let sample: ElementSnapshot<ElementID> =
                switch read.elements.first(where: { $0.id == id }) {
                case let node? where !node.invalidated: node
                default: throw .unanswered
                }
            let (styles, current): (Result<[TextRun<Element>], AccessibilityError>?, ElementSnapshot<ElementID>) =
                switch sample.canDisclose {
                case false: (nil, sample)
                case true:
                    (
                        await Result { () async throws(AccessibilityError) in try await element.textRuns(in: sample.values[.visibleCharacterRange]?.characterRange) },
                        try await self.read(element.rawValue, requesting: Self.contentRequest).mapError(AutomationError.init).get()
                    )
                }
            try requireOpen()
            let related = [element.rawValue, elementReferences.handles[scope]].compactMap(\.self)
            let fields = sample.observations.filter { Self.contentRequest.attributes.contains($0.name) }
            let bound = current.id == id && elementReferences.located[ref] == id && elementReferences.bindings[id] == element
            let styled: [TextRun<Element>]?
            switch (bound && hasCurrentContent(related, since: asked, at: generation), styles) {
            case (false, _): throw .unanswered
            case (true, _) where current.invalidated:
                retireElements([element.rawValue])
                throw stale(ref)
            case (true, .success(let runs)?) where current.canDisclose && current.subrole == sample.subrole && fields.allSatisfy(current.observations.contains): styled = runs
            case (true, _):
                _ = try restate([current])
                styled =
                    switch styles {
                    case nil: nil
                    case .some where !current.canDisclose: throw .secureField
                    case .failure(let failure)?: throw AutomationError(failure)
                    case .success?: throw .unanswered
                    }
            }
            func reference(_ target: Element) -> ElementID? {
                switch elementReferences.identities[target.rawValue] {
                case let id? where elementReferences.bindings[id] == target && SessionElement(target)?.isCurrent(in: instance.process) == true: id
                default: nil
                }
            }
            let runs = styled?.map { run in
                Control.Run(range: Control.TextRange(location: run.range.lowerBound, length: run.range.count), text: run.text, attributes: run.attributes, frame: run.frame).resolving(reference)
            }
            let page = InterfaceTree(read.with { $0.runs[id] = runs }, sequence: sequence, windowFrameTolerance: policy.windowFrameMatchTolerance, ref: intern).filter { $0.ref == container }
            switch page.located[ref] {
            case id? where elementReferences.matches(container, in: page): locate(page)
            default: throw stale(ref)
            }
            let accepted = published(page, accepting: [container])
            let target = accepted.containers.first.flatMap { owner in owner.controls.firstIndex { $0.ref == ref }.map { (owner, $0) } }
            switch target {
            case .some where styled == nil: return accepted
            case (var visible, let index)?:
                let named = accepted.located.filter { page.located[$0.key] == $0.value }
                visible.controls[index].text.runs = visible.controls[index].runs?.map { run in run.resolving { reference in named[reference].map { _ in reference } } }
                _ = try restate([sample], showing: visible.controls[index])
                return InterfaceTree(sequence: sequence, retaining: [visible], located: accepted.located, drawn: accepted.drawn, pointer: accepted.pointer)
            case nil: throw stale(ref)
            }
        case .menus:
            let app = try await application()
            return try await merged(try await snapshot(of: app, full: Set(app.element.menuBars.keys))).filter { container in
                container.kind == .menuBar || container.kind == .statusItem || container.kind == .menu
            }.appending(try await drawnMenus())
        }
    }

    private var interfaceReady: Bool { closed || steps == 0 }

    private func scrollPositions(from source: Element) async throws(AccessibilityError) -> [(bar: Element, before: Double)] {
        let starts = [source].filter { $0 != applicationRoot }
        let request = ElementSnapshotRequest(attributes: [.parent, .verticalScrollBar, .horizontalScrollBar])
        let ancestry = try await Traversal<Element, [Element]>(from: starts, levels: nil, offset: 0, limit: .max, budget: policy.lineageLimit).completed { visits async throws(AccessibilityError) in
            let replies = await accessibility.snapshots(visits.map { ($0.node, request) })
            return try replies.map { reply throws(AccessibilityError) -> Traversal<Element, [Element]>.Reading? in
                let read = try reply.get()
                let references = try read.observations.enumerated().map { offset, field throws(AccessibilityError) -> [Element] in
                    switch read.referenceFailures[offset]?.first {
                    case let error?: throw error
                    case nil: try field.observation.value(process: read.id.process?.pid)?.elements ?? []
                    }
                }
                let parents = references.first?.filter { $0 != applicationRoot } ?? []
                return .init(children: parents, match: Array(references.dropFirst().joined()))
            }
        }
        return try await OrderedSet(ancestry.matches.joined()).concurrentMap { bar async throws(AccessibilityError) -> (Element, Double)? in
            try await bar.access { raw throws(AccessibilityError) in try raw.value(.value)?.number.map { (bar, $0) } }
        }.compactMap(\.self)
    }

    private func restoreScroll(_ positions: [(bar: Element, before: Double)]) async {
        let failures = await withTaskCancellationShield {
            await Array(
                positions.async.compactMap { bar, before async -> AutomationError? in
                    let report = await Result { () async throws(AccessibilityError) -> Double? in
                        let worker = try bar.client.worker(for: bar.receiver())
                        return try await worker.perform(
                            priority: .high, ignoringCircuit: true, call: .action, object: ObjectIdentifier(bar.element), owner: bar.owner, mapping: { $0 }, observing: { $0 }
                        ) { () throws(AccessibilityError) in
                            let target = try worker.timed(bar.element)
                            let observed = Result { () throws(AccessibilityError) in try target.value(.value)?.number }
                            return switch observed {
                            case .success(before): before
                            default: try target.scroll(to: before)
                            }
                        }
                    }
                    return switch report {
                    case .success(before): nil
                    case .success(let after): .readBack(after.map(AttributeScalar.number))
                    case .failure(let failure): AutomationError(failure)
                    }
                })
        }
        failures.forEach { failure in send(.failure(failure)) }
    }

    private func held(_ ref: Int) throws(AutomationError) -> (id: ElementID, element: Element, control: Control, container: Int, root: ElementID) {
        let held: (control: Control, container: Int)? = elementReferences.controls[ref]
        let id = elementReferences.located[ref]
        let element = id.flatMap { elementReferences.bindings[$0] }
        return switch (id, element, held, held.flatMap { root(of: $0.control.locator) }) {
        case (let id?, let target?, let entry?, let root?) where SessionElement(target)?.isCurrent(in: instance.process) == true: (id, target, entry.control, entry.container, root)
        case (.some, .some, .some, .some): throw .outsideClaim
        default: throw stale(ref)
        }
    }
}

extension InterfaceTree {
    fileprivate init(sequence: Int, retaining containers: [Container], located: [Int: ElementID], drawn: [Int: (window: CGWindowID, frame: CGRect)], pointer: Pointer?) {
        let controls = containers.flatMap(\.controls)
        let options = controls.flatMap { $0.interaction.options ?? [] }
        let refs = Set(containers.map(\.ref)).union(controls.map(\.ref)).union(options.map(\.ref)).union(controls.compactMap(\.interaction.opens))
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
                sequence: max(sequence, other.sequence), containers: containers.filter { !refreshed.contains($0.ref) } + other.containers, located: located.merging(other.located) { _, read in read },
                drawn: drawn.merging(other.drawn) { _, read in read }, pointer: pointer)
        } ?? self
    }
}

extension AXUIElement { var hasRemoteAccessibilityProvider: Bool { actualProcess.map { answering in answering != process } ?? false } }
