import AppKit
import Applications
@unsafe @preconcurrency import ApplicationServices.HIServices
import CasePathsCore
import CoreGraphics
import Foundation
import OrderedCollections
import Processes
import System
import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]
private let walkBudget = 4000
private let maxLineageDepth = 256

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    enum Reach {
        case application
        case window
        case menu
    }

    // --- [SNAPSHOTS]

    func read(_ element: AXUIElement) throws(AutomationError) -> (answer: AXError, element: Element) {
        let id = intern(element)
        let asked: ContinuousClock.Instant = .now
        let (answer, read) = element.element(id, interning: intern)
        unanswered = answer == .cannotComplete ? (unanswered ?? asked) : nil
        let shown: Element =
            if answer == .success, read.role == .textField || read.role == .textArea,
                let value = read.values[.value]?.text,
                let range = read.values[.visibleCharacterRange]?.range,
                let visible = Range(NSRange(location: range.location, length: range.length), in: value)
            {
                Element(
                    id: read.id,
                    values: read.values.merging([.value: .text(value: String(value[visible]))]) { _, clipped in clipped },
                    actions: read.actions,
                    window: read.window,
                    descriptions: read.descriptions,
                    settable: read.settable,
                    rows: read.rows,
                )
            } else {
                read
            }
        return (answer, shown)
    }

    func readAvailable(_ element: AXUIElement) throws(AutomationError) -> Element? {
        let (answer, read) = try read(element)
        switch answer {
            case .success: return read
            case .cannotComplete, .apiDisabled: throw element.failure(answer, reading: "element")
            default: return nil
        }
    }

    func application() throws(AutomationError) -> Element {
        let (answer, app) = try read(applicationElement)
        guard answer == .success else { throw applicationElement.failure(answer, reading: "application") }
        let listed: [AttributeValue] = app.values[.windows]?.list ?? []
        let windows = OrderedSet(listed.compactMap(\.element) + notifiedWindows.values.map { element in intern(element) })
        var values = app.values
        values[.windows] = .list(values: windows.map(AttributeValue.element(id:)))
        return Element(
            id: app.id,
            values: values,
            actions: app.actions,
            window: app.window,
            descriptions: app.descriptions,
            settable: app.settable,
            rows: app.rows,
        )
    }

    func hasOpenMenus() -> Bool {
        open.values.contains { container in container.kind == .menu }
    }

    func walk(
        _ starts: [(id: Int, reach: Reach, depth: Int)],
        page: AccessibilitySnapshot.Page?,
    ) throws(AutomationError) -> (elements: [Int: Element], truncated: [Int]) {
        let top: Int = intern(applicationElement)
        var elements: [Int: Element] = [:]
        var pending: [(id: Int, parent: Int?, reach: Reach, depth: Int)] = starts.reversed().map { start in (start.id, nil, start.reach, start.depth) }
        while let next = pending.popLast() {
            guard elements.count < walkBudget, !Task.isCancelled else {
                return (elements, ([next] + pending).compactMap(\.parent))
            }
            guard elements[next.id] == nil, let element = handles[next.id] else { continue }
            let (answer, node) = try read(element)
            if next.parent != nil, next.reach == .window, node.role == .menu { continue }
            if answer == .apiDisabled { throw element.failure(answer, reading: "element") }
            if answer != .success {
                if answer == .cannotComplete, let parent = next.parent { return (elements, [parent]) }
                continue
            }
            let reach: Reach = next.reach == .menu && node.role.map(menuRoles.contains) == false ? .window : next.reach
            let depth: Int = reach == next.reach ? next.depth : Int.max
            let searched: Bool =
                if reach == .window, let number = node.window {
                    rows.first { row in row.number == number }?.shared == true
                } else {
                    false
                }
            let (children, below): ([Int], Reach) =
                switch (reach, node.role) {
                    case (.application, _): ([], .application)
                    case (.window, .menuBar), (.window, .menuBarItem): (node.elementChildren, .menu)
                    case (.window, _) where searched && element.isRemoteWebContent:
                        (try element.elements(matching: [.anyTypeSearchKey], containing: nil, visibleOnly: true).map { child in intern(child) }, .window)
                    case (.window, _): (node.children(paging: page), .window)
                    case (.menu, _) where depth > 0: (node.elementChildren, .menu)
                    case (.menu, _): ([], .menu)
                }
            elements[next.id] = node
            if let parent = node.values[.parent]?.element, reach != .menu, parent != top, elements[parent] == nil {
                pending.append((parent, nil, .window, 0))
            }
            let childDepth: Int = depth == .max ? .max : depth - 1
            pending.append(contentsOf: children.reversed().map { child in (child, next.id, below, childDepth) })
        }
        return (elements, [])
    }

    func snapshot(
        of app: Element,
        full: Set<Int> = [],
        menus: Bool = true,
        reaching target: Int? = nil,
        page: AccessibilitySnapshot.Page? = nil,
    ) throws(AutomationError) -> AccessibilitySnapshot {
        let windows: [Int] = app.values[.windows]?.elements ?? []
        let bars: [Int] = [NSAccessibility.Attribute.menuBar, .extrasMenuBar]
            .compactMap { attribute in app.values[attribute]?.element }
            .filter { bar in menus || full.contains(bar) }
        let targets: [Int] = [page?.collection, target].compactMap(\.self)
        let starts: [(id: Int, reach: Reach, depth: Int)] =
            windows.map { window in (window, full.contains(window) ? .window : .application, 0) }
            + bars.map { bar in (bar, .menu, 1) }
            + targets.map { hit in (hit, .window, Int.max) }
        let (elements, truncated) = try walk(starts, page: page)
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        var read = AccessibilitySnapshot(
            elements: Array(elements.values),
            roots: windows + bars,
            windows: self.windows(blocking: false),
            documents: Array(openCommandDocuments),
            regular: instance.activationPolicy == .regular,
            focused: app.values[.focusedUIElement]?.element,
            truncated: truncated,
            extras: app.values[.extrasMenuBar]?.element,
            full: full.union(bars),
            runs: [:],
            page: page,
        )
        let described: Set<CGWindowID> = read.described
        let hollow: [CGWindowID: Int] = read.opaqueContainers(excluding: described)
        let served: [(id: Int, host: Int?)] = try read.windows
            .filter { row in row.remote != nil && !described.contains(row.number) }
            .map { row throws(AutomationError) -> (id: Int, host: Int?)? in
                let server: pid_t? = try row.remote.flatMap { remote throws(AutomationError) in
                    try InstanceState.Window.described(remote, catalog: catalog)?.owner
                }
                let listed: [AXUIElement] =
                    try server.map { pid throws(AutomationError) in
                        try AXUIElement.application(for: pid).elements(.windows)
                    } ?? []
                return
                    listed
                    .first { element in element.drawingWindow(using: windowRecords) == row.number }
                    .map { element in (id: intern(element), host: hollow[row.number]) }
            }
            .compactMap(\.self)
        guard !served.isEmpty else { return read }
        let (reached, cut) = try walk(served.map { entry in (id: entry.id, reach: Reach.window, depth: Int.max) }, page: page)
        let hostedPairs: [(Int, Int)] = served.compactMap { entry in entry.host.map { host in (host, entry.id) } }
        let linkEntries: [(Int, [NSAccessibility.Attribute: AttributeValue])] = hostedPairs.flatMap { host, id in
            [(host, [.children: AttributeValue.list(values: [.element(id: id)])]), (id, [.parent: AttributeValue.element(id: host)])]
        }
        let links: [Int: [NSAccessibility.Attribute: AttributeValue]] = Dictionary(uniqueKeysWithValues: linkEntries)
        let merged = reached.values.map { element in
            links[element.id].map { link in
                Element(
                    id: element.id,
                    values: element.values.merging(link) { _, linked in linked },
                    actions: element.actions,
                    window: element.window,
                    descriptions: element.descriptions,
                    settable: element.settable,
                    rows: element.rows,
                )
            } ?? element
        }
        let unhosted: [Int] = served.filter { entry in entry.host == nil }.map(\.id)
        read.elements.append(contentsOf: merged)
        read.roots.append(contentsOf: unhosted)
        read.truncated.append(contentsOf: cut)
        read.full.formUnion(unhosted)
        return read
    }

    private func page(_ collection: Int, of element: AXUIElement, role: NSAccessibility.Role, root: Int, window: Range<Int>) throws(AutomationError) -> InterfaceTree {
        switch role {
            case .outline:
                let children: [Int] = try element.elements(.children).map { child in intern(child) }
                let read: AccessibilitySnapshot = try snapshot(of: try application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: children))
                let held: [Int: Element] = Dictionary(read.elements.map { record in (record.id, record) }) { first, _ in first }
                let members: [Int] = held[collection]?.members(in: held, paging: read.page, within: window) ?? []
                let tree = InterfaceTree(read, sequence: sequence, ref: intern)
                let shown: [Control] = tree.containers.flatMap(\.controls).filter { control in located[control.ref].map(members.contains) == true }
                return InterfaceTree(sequence: sequence, containers: tree.containers.map { container in Container(with: container, controls: shown) }, located: tree.located)
            default:
                let rows: [Int] = try element.elements(.rows, in: window).map { row in intern(row) }
                let snap: AccessibilitySnapshot = try snapshot(of: try application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: rows))
                return InterfaceTree(snap, sequence: sequence, ref: intern)
        }
    }

    func merged(_ snapshot: AccessibilitySnapshot) throws(AutomationError) -> InterfaceTree {
        scrolled.subtract(snapshot.full)
        let read = InterfaceTree(snapshot, sequence: sequence, ref: intern)
        for control in read.containers.flatMap(\.controls) {
            guard let held = controls[control.ref]?.control else { continue }
            if let value = control.value, held.value != value { emit(.value(control: control.ref, kind: control.kind, value: value)) }
            if let evidence = control.selected, held.selected != evidence || held.value != control.value {
                emit(.selection(control: control.ref, kind: control.kind, evidence: evidence))
            }
            if held.label != control.label { emit(.title(control: control.ref)) }
            if held.expanded != control.expanded { emit(.expanded(control: control.ref)) }
        }
        locate(read)
        let windows: Set<Int> = Set(snapshot.roots)
        let menuKinds: Set<Container.Kind> = [.menuBar, .statusItem]
        let menuBars: [Container] = read.containers.filter { container in menuKinds.contains(container.kind) }
        let within: [Container] = read.containers.filter { container in
            !menuKinds.contains(container.kind) && root(of: container.locator).map(snapshot.full.contains) == true
        }
        let fresh = OrderedDictionary(within.map { container in (container.ref, container) }) { first, _ in first }
        let closed = open.filter { ref, container in
            container.kind != .menu && fresh[ref] == nil && root(of: container.locator).map { root in snapshot.full.contains(root) || !windows.contains(root) } != false
        }
        let opened = fresh.filter { ref, _ in open[ref] == nil }
        for container in closed.values { shut(container) }
        let enteredPairs: [(Int, InstanceEvent.Answer)] = try fresh.values.map { container throws(AutomationError) -> (Int, InstanceEvent.Answer)? in
            guard container.prompting, secured[container.ref] == nil,
                let field = container.controls.first(where: { control in control.subrole == .secureTextField }),
                let element = located[field.ref].flatMap({ id in handles[id] })
            else { return nil }
            switch Result(catching: { () throws(AutomationError) in try element.settable(.value) }) {
                case .success(false): return (container.ref, InstanceEvent.Answer(ref: field.ref, label: field.label?.text))
                case .success(true): return nil
                case .failure(let error) where error.reason.is(\.notOpen): return nil
                case .failure(let error): throw error
            }
        }
        .compactMap(\.self)
        let entered = Dictionary(enteredPairs) { first, _ in first }
        for (ref, container) in fresh where opened[ref] != nil || entered[ref] != nil {
            let activation: ActivationState? = entered[ref].map { _ in instance.isActive ? .foreground : .background }
            emit(InstanceEvent.Change(opened: container, secure: entered[ref], activation: activation))
        }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars = menuBars.isEmpty ? bars : menuBars
        if !menuBars.isEmpty {
            let menuBarSet = Set(menuBars.map(\.ref))
            for container in open.values where container.kind == .menuBar || container.kind == .statusItem {
                if !menuBarSet.contains(container.ref) { shut(container) }
            }
        }
        for container in fresh.values + menuBars {
            if container.kind != .menu || opened[container.ref] != nil {
                try observe(container, opener: openedBy[container.ref])
            }
        }
        return read
    }

    func observe(_ container: Container, opener: (control: Control, container: Int)?) throws(AutomationError) {
        let observation = try InterfaceSnapshot(
            container,
            in: open,
            build: build,
            opener: opener,
            after: sent[container.ref],
            at: .now,
            locator: { ref in locators[ref] },
        )
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    func shut(_ container: Container) {
        let ref = container.ref
        let front: String? = {
            guard !instance.isActive else { return nil }
            do throws(AutomationError) {
                return try AutomationError.mapping { try ProcessSerial.frontProcess() }.flatMap { pid in ServerConnection.processDisplayName(of: pid) }
            } catch {
                send(.failure(error))
                return nil
            }
        }()
        emit(.closed(container: ref, kind: container.kind, title: container.title, front: front))
        sent[ref] = nil
        open[ref] = nil
        secured[ref] = nil
        openedBy[ref] = nil
        let removedControls: [Int] = controls.compactMap { controlRef, entry in entry.container == ref ? controlRef : nil }
        for controlRef in removedControls {
            controls.removeValue(forKey: controlRef)
            lists.removeValue(forKey: controlRef)
            located.removeValue(forKey: controlRef)
            drawn.removeValue(forKey: controlRef)
        }
        located.removeValue(forKey: ref)
        drawn.removeValue(forKey: ref)
        pruneHandlesIfNeeded()
    }

    // --- [INTERFACE]

    package func interface(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers? = nil) async throws(AutomationError) -> InterfaceTree {
        while !closed, !Self.stepping, steps.running > 0 {
            await withCheckedContinuation { waiter in steps.waiting.append(waiter) }
        }
        guard !closed else { throw AutomationError(subject: instance.displayName, reason: .system(.noSuchProcess)) }
        setActive()
        _ = update()
        return try await tree(scope, known: shifted() ? nil : known)
    }

    private func tree(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers?) async throws(AutomationError) -> InterfaceTree {
        switch scope {
            case .application:
                let verified: Set<String> = known?.build == build ? known?.containers ?? [] : []
                let barLocators = try bars.map { bar throws(AutomationError) in try bar.locator.text() }
                let menus: Bool = bars.isEmpty || barLocators.contains { text in !verified.contains(text) }
                let app: Element = try application()
                let kept = Set(
                    try open.values.map { container throws(AutomationError) -> Int? in
                        guard container.parent == nil,
                            verified.contains(try container.locator.text()),
                            let element = located[container.ref],
                            !scrolled.contains(element)
                        else { return nil }
                        return element
                    }
                    .compactMap(\.self)
                )
                let windows: Set<Int> = Set(app.values[.windows]?.elements ?? []).subtracting(kept)
                var read: AccessibilitySnapshot = try snapshot(of: app, full: windows, menus: menus)
                read.recognized = try await recognizeText(in: read.popUpWindows.map(\.number), labels: Array(known?.labels ?? []))
                let tree: InterfaceTree = try merged(read)
                let fresh: [Container] = tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                let held: [Container] = open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }
                let catalog = WindowCatalog(connection: connection)
                let records = catalog.allWindows(options: [.spaces])
                let draggingFrame = read.windows.first { row in row.layer == DesktopCursor.draggingWindowLevel && row.onScreen }?.frame
                let desktopCursor = instance.isActive ? await CursorController(connection: connection).currentCursor(windows: records) : nil
                let pointer = InterfaceTree.Pointer(desktopCursor: desktopCursor, draggingFrame: draggingFrame)
                return InterfaceTree(sequence: tree.sequence, containers: fresh + held, located: tree.located, pointer: pointer)
            case .container(let ref):
                guard let within = open[ref]?.locator, let root = root(of: within) else { throw stale(ref) }
                let tree = try merged(try snapshot(of: try application(), full: [root]))
                return InterfaceTree(sequence: tree.sequence, containers: tree.containers.filter { container in container.locator.steps.starts(with: within.steps) }, located: tree.located)
            case .menu(let ref):
                return try level(of: ref)
            case .rows(let ref, let from, let count):
                guard let collection = located[ref], let element = handles[collection], let held = controls[ref], let root = root(of: held.control.locator) else {
                    throw stale(ref)
                }
                let ancestorSteps = Swift.sequence(state: (active: Optional(element), seen: Set<AXUIElement>(), count: 0, failed: false)) { [self] state -> Result<Element, AutomationError>? in
                    guard !state.failed, state.count < maxLineageDepth, let active = state.active, active != applicationElement, state.seen.insert(active).inserted else { return nil }
                    switch Result(catching: { () throws(AutomationError) in try readAvailable(active) }) {
                        case .success(let node?):
                            state.count += 1
                            state.active = node.values[.parent]?.element.flatMap { id in handles[id] }
                            return .success(node)
                        case .success(nil):
                            state.active = nil
                            return nil
                        case .failure(let error):
                            state.failed = true
                            return .failure(error)
                    }
                }
                let ancestors: [Element] = try Array(ancestorSteps).map { step throws(AutomationError) in try step.get() }
                let barAttributes: [NSAccessibility.Attribute] = [.verticalScrollBar, .horizontalScrollBar]
                let barIDs: [Int] = ancestors.flatMap { node in barAttributes.compactMap { attribute in node.values[attribute]?.element } }
                let bars: [AXUIElement] = barIDs.compactMap { id in handles[id] }
                let positions: [(bar: AXUIElement, value: AttributeValue.Scalar?)] = try bars.map { bar throws(AutomationError) in
                    (bar, try bar.value(.value)?.scalar)
                }
                let tree: InterfaceTree = try page(collection, of: element, role: held.control.role, root: root, window: from..<(from + count))
                locate(tree)
                for (bar, value) in positions {
                    let restored: Result<Void, AutomationError> = Result { () throws(AutomationError) in
                        let now: AttributeValue.Scalar? = try bar.value(.value)?.scalar
                        guard let value, let boxed = value.accessibility, now != value else { return }
                        let subject = "scroll position of \(bar.diagnosticName)"
                        let written = bar.writeAttribute(.value, value: boxed as CFTypeRef)
                        guard written == .success else { throw AutomationError(written, subject: subject, process: bar.process, call: .action) }
                        let after: AttributeValue.Scalar? = try bar.value(.value)?.scalar
                        guard after == value else { throw AutomationError(subject: subject, reason: .readBack(after)) }
                    }
                    if case .failure(let failure) = restored { send(.failure(failure)) }
                }
                return InterfaceTree(sequence: sequence, containers: tree.containers.filter { read in read.ref == held.container }, located: tree.located)
            case .text(let ref):
                guard let id = located[ref], let element = handles[id], let held = controls[ref], let root = root(of: held.control.locator) else {
                    throw stale(ref)
                }
                let runs = try element.runs(of: readAvailable(element) ?? Element(id: id), interning: intern)
                var read = try snapshot(of: try application(), full: [root], reaching: id)
                read.runs = [id: runs]
                let tree = InterfaceTree(read, sequence: sequence, ref: intern)
                locate(tree)
                return InterfaceTree(sequence: sequence, containers: tree.containers.filter { container in container.ref == held.container }, located: tree.located)
            case .menus:
                let app = try application()
                let menuBars = [NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in app.values[attribute]?.element }
                let snap = try snapshot(of: app, full: Set(menuBars), menus: true)
                return try merged(snap)
        }
    }
}

extension Container {
    init(with existing: Self, controls: [Control]) {
        self = existing
        self.controls = controls
    }
}
