import AppKit
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import Foundation
import OrderedCollections
import Processes
import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]
private let walkBudget: Int = 4000
private let maxLineageDepth: Int = 256

// --- [SERVICES] ------------------------------------------------------------------------

extension ApplicationSession {
    // --- [READS]

    private enum Reach {
        case window
        case menu
        case web
    }

    private enum Opening: Sendable {
        case container(Container)
        case expanded
    }

    func read(_ element: AXUIElement) throws(ApplicationFailure) -> (answer: AXError, element: Element) {
        let id = intern(element)
        let asked: ContinuousClock.Instant = .now
        let (answer, read) = try element.element(id, interning: intern)
        unanswered = answer == .cannotComplete ? unanswered ?? asked : nil
        guard read.role == .textArea, let range = read.values[.visibleCharacterRange]?.range, let value = read.values[.value]?.text,
            let visible = Range(NSRange(location: range.location, length: range.length), in: value)
        else { return (answer, read) }
        var shown: Element = read
        shown.values[.value] = .text(value: String(value[visible]))
        return (answer, shown)
    }

    func readAvailable(_ element: AXUIElement) throws(ApplicationFailure) -> Element? {
        let (answer, read) = try read(element)
        switch answer {
            case .success: return read
            case .cannotComplete, .apiDisabled: throw element.failure(answer, reading: "attributes")
            default: return nil
        }
    }

    func application() throws(ApplicationFailure) -> Element {
        let (answer, app) = try read(applicationElement)
        guard answer == .success else { throw applicationElement.failure(answer, reading: NSAccessibility.Attribute.windows.rawValue) }
        guard let listed = app.values[.windows]?.list, !notifiedWindows.isEmpty else { return app }
        let windows: OrderedSet<Int> = OrderedSet(listed.compactMap(\.element) + notifiedWindows.values.map { element in intern(element) })
        var shown: Element = app
        shown.values[.windows] = .list(values: windows.map { id in AttributeValue.element(id: id) })
        return shown
    }

    private func walk(_ starts: [(id: Int, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?) throws(ApplicationFailure) -> (elements: [Int: Element], truncated: [Int]) {
        let top: Int = intern(applicationElement)
        var elements: [Int: Element] = [:]
        var pending: [(id: Int, parent: Int?, reach: Reach, depth: Int)] = starts.reversed().map { start in (start.id, nil, start.reach, start.depth) }
        while let next = pending.popLast() {
            guard elements.count < walkBudget, !Task.isCancelled else { return (elements, ([next] + pending).compactMap(\.parent)) }
            guard elements[next.id] == nil, let element = handles[next.id] else { continue }
            let (answer, node) = try read(element)
            if next.parent != nil, next.reach == .window, node.role == .menu { continue }
            switch answer {
                case .success: elements[next.id] = node
                case .cannotComplete, .apiDisabled: throw applicationElement.failure(answer, reading: NSAccessibility.Attribute.children.rawValue)
                default: continue
            }
            if node.role == .webAreaRole, node.values[.chromeAXNodeId] != nil { try enhance(element, complete: node.values[.language]?.text?.isEmpty == false) }
            let reach: Reach = next.reach == .menu && node.role.map(menuRoles.contains) == false ? .window : next.reach
            let depth: Int = reach == next.reach ? next.depth : Int.max
            let searched: Bool =
                try depth > 0 && node.role == .webAreaRole ? element.parameterizedAttributes().contains(.uiElementsForSearchPredicateParameterizedAttribute) : false
            let (children, below): ([Int], Reach) =
                switch (depth > 0, searched, reach, page?.collection == next.id) {
                    case (false, _, _, _), (true, false, .web, false): ([], reach)
                    case (true, true, _, _):
                        (try element.elements(matching: [.anyTypeSearchKey], containing: nil, visibleOnly: false).map { (found: AXUIElement) -> Int in intern(found) }, .web)
                    case (true, false, .web, true): (node.children(paging: page), .window)
                    case (true, false, .window, _), (true, false, .menu, _): (node.children(paging: page), reach)
                }
            pending += children.reversed().map { child in (child, next.id, below, depth - 1) }
            if let parent = node.values[.parent]?.element, reach != .menu, parent != top, elements[parent] == nil { pending.append((parent, nil, .window, 0)) }
        }
        return (elements, [])
    }

    func snapshot(
        of app: Element,
        full: Set<Int>,
        menus: Bool = false,
        page: AccessibilitySnapshot.Page? = nil,
        reaching target: Int? = nil,
    ) throws(ApplicationFailure) -> AccessibilitySnapshot {
        let windows: [Int] = app.values[.windows]?.elements ?? []
        let bars: [Int] = [NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in app.values[attribute]?.element }.filter { bar in menus || full.contains(bar) }
        let targets: [Int] = [page?.collection, target].compactMap(\.self)
        let starts: [(id: Int, reach: Reach, depth: Int)] =
            bars.map { bar in (id: bar, reach: Reach.menu, depth: 2) } + windows.map { window in (id: window, reach: Reach.window, depth: full.contains(window) ? Int.max : 0) }
            + targets.map { id in (id: id, reach: Reach.window, depth: Int.max) }
        let (elements, truncated) = try walk(starts, page: page)
        var read = AccessibilitySnapshot(
            elements: Array(elements.values),
            roots: windows + bars,
            windows: self.windows(blocking: false),
            documents: open.values.compactMap(\.document),
            regular: instance.application.activationPolicy == .regular,
            focused: app.values[.focusedUIElement]?.element,
            truncated: truncated + windows.filter { window in !full.contains(window) },
            extras: app.values[.extrasMenuBar]?.element,
            page: page,
        )
        let described: Set<CGWindowID> = read.described
        let hollow: [CGWindowID: Int] = read.opaqueContainers(excluding: described)
        let served: [(id: Int, host: Int?)] = try read.windows.filter { row in row.remote != nil && !described.contains(row.number) }.map {
            (row: InstanceState.Window) throws(ApplicationFailure) -> (id: Int, host: Int?)? in
            let server: pid_t? = try row.remote.flatMap { (remote: CGWindowID) throws(ApplicationFailure) -> pid_t? in
                try InstanceState.Window.all(.optionIncludingWindow, relativeTo: remote).first?.owner
            }
            let listed: [AXUIElement] =
                try server.map { (owner: pid_t) throws(ApplicationFailure) -> [AXUIElement] in
                    do throws(ApplicationFailure) {
                        return try AXUIElementCreateApplication(owner).elements(.windows)
                    } catch  where error.reason.is(\.notOpen) || error.reason == .system(.noSuchProcess) {
                        return []
                    }
                } ?? []
            for element in listed where try element.window == row.number { return (id: intern(element), host: hollow[row.number]) }
            return nil
        }
        .compactMap(\.self)
        let (reached, cut) = try walk(served.map { entry in (id: entry.id, reach: Reach.window, depth: Int.max) }, page: page)
        let links: [Int: [NSAccessibility.Attribute: AttributeValue]] = Dictionary(
            served.flatMap { (entry: (id: Int, host: Int?)) -> [(Int, [NSAccessibility.Attribute: AttributeValue])] in
                entry.host.map { host in
                    [(host, [.children: AttributeValue.list(values: [.element(id: entry.id)])]), (entry.id, [.parent: AttributeValue.element(id: host)])]
                } ?? []
            }
        ) { first, _ in first }
        read.elements = elements.merging(reached) { held, _ in held }.values.map { element in
            links[element.id].map { link in
                var linked: Element = element
                linked.values.merge(link) { _, linked in linked }
                return linked
            } ?? element
        }
        let unhosted: [Int] = served.filter { entry in entry.host == nil }.map(\.id)
        read.roots = windows + unhosted + bars
        read.truncated += cut
        read.full = full.union(unhosted)
        return read
    }

    private func page(_ collection: Int, of element: AXUIElement, role: NSAccessibility.Role, root: Int, window: Range<Int>) throws(ApplicationFailure) -> InterfaceTree {
        switch role {
            case .list:
                let children: [Int] = try element.elements(.children).map { (child: AXUIElement) -> Int in intern(child) }
                var read: AccessibilitySnapshot = try snapshot(of: try application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: children))
                let held: [Int: Element] = Dictionary(read.elements.map { (record: Element) -> (Int, Element) in (record.id, record) }) { first, _ in first }
                let members: [Int] = held[collection]?.members(in: held, paging: read.page, within: window) ?? []
                read.page = AccessibilitySnapshot.Page(collection: collection, rows: members)
                return InterfaceTree(read, sequence: sequence, ref: intern)
            default:
                let rows: [Int] = try element.elements(.rows, in: window).map { (row: AXUIElement) -> Int in intern(row) }
                return InterfaceTree(try snapshot(of: try application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: rows)), sequence: sequence, ref: intern)
        }
    }

    // --- [CHANGES]

    func merged(_ snapshot: AccessibilitySnapshot) throws(ApplicationFailure) -> InterfaceTree {
        scrolled.subtract(snapshot.full)
        let read = InterfaceTree(snapshot, sequence: sequence, ref: intern)
        for control in read.containers.flatMap(\.controls) {
            guard let held = controls[control.ref]?.control else { continue }
            if let value = control.value, held.value != value { emit(.value(control: control.ref, kind: control.kind, value: value)) }
            if let evidence = control.selected, held.selected != evidence || held.value != control.value { emit(.selection(control: control.ref, kind: control.kind, evidence: evidence)) }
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
        let fresh: OrderedDictionary<Int, Container> = OrderedDictionary(within.map { container in (container.ref, container) }) { first, _ in first }
        let closed: OrderedDictionary<Int, Container> = open.filter { ref, container in
            container.kind != .menu && fresh[ref] == nil && root(of: container.locator).map { root in snapshot.full.contains(root) || !windows.contains(root) } != false
        }
        let opened: OrderedDictionary<Int, Container> = fresh.filter { ref, _ in open[ref] == nil }
        for container in closed.values { shut(container) }
        for ref in opened.keys { openedBy[ref] = pressed }
        var entered: [Int: InstanceEvent.Answer] = [:]
        for container in fresh.values where container.prompting && secured[container.ref] == nil {
            let field: Control? = container.controls.first { control in control.subrole == .secureTextField }
            let element: AXUIElement? = field.flatMap { field in located[field.ref].flatMap { id in handles[id] } }
            guard let field, let element else { continue }
            let writable: Bool
            do throws(ApplicationFailure) { writable = try element.settable(.value) } catch  where error.reason.is(\.notOpen) { continue }
            guard !writable else { continue }
            entered[container.ref] = InstanceEvent.Answer(ref: field.ref, label: field.label?.text)
        }
        for (ref, container) in fresh where opened[ref] != nil || entered[ref] != nil {
            let activation: ActivationState? = entered[ref].map { _ in instance.application.isActive ? .foreground : .background }
            let prompting = InstanceEvent.Change(prompting: container, secure: entered[ref], activation: activation)
            emit(container.prompting ? prompting : .opened(container: ref, kind: container.kind, title: container.title))
        }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        if !closed.isEmpty || !opened.isEmpty { refresh() }
        bars = menuBars + bars.filter { held in !menuBars.contains { read in read.kind == held.kind } }
        let records: [Int: Element] = Dictionary(snapshot.elements.map { element in (element.id, element) }) { first, _ in first }
        for container in fresh.values + menuBars {
            let popover: Element? = container.kind == .popover ? located[container.ref].flatMap { id in records[id] } : nil
            let linked: Int? = popover?.values[.linkedUIElements]?.elements.first
            let anchor: (control: Control, container: Int)? = linked.flatMap { id in owners[id] }.flatMap { ref in controls[ref] }
            try observe(container, opener: anchor ?? openedBy[container.ref])
        }
        let existing: Set<Int> = Set(read.containers.map(\.ref))
        return InterfaceTree(sequence: sequence, containers: read.containers + open.values.filter { container in container.kind == .menu && !existing.contains(container.ref) }, located: read.located)
    }

    func observe(_ container: Container, opener: (control: Control, container: Int)?) throws(ApplicationFailure) {
        guard let observation = try InterfaceSnapshot(container, in: open, build: build, opener: opener, after: sent[container.ref], at: .now, locator: { ref in locators[ref] }) else { return }
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.application.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    func shut(_ container: Container) {
        let ref = container.ref
        let front: String? = instance.application.isActive ? nil : NSWorkspace.shared.frontmostApplication?.localizedName
        emit(.closed(container: ref, kind: container.kind, title: container.title, front: front))
        sent[ref] = nil
        open[ref] = nil
        secured[ref] = nil
        openedBy[ref] = nil
        var removedControls: [Int] = []
        for (controlRef, entry) in controls where entry.container == ref { removedControls.append(controlRef) }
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

    package func interface(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers? = nil) async throws(ApplicationFailure) -> InterfaceTree {
        while !closed, !Self.stepping, steps.running > 0 { await withCheckedContinuation { waiter in steps.waiting.append(waiter) } }
        guard !closed else { throw ApplicationFailure(subject: instance.application.name, reason: .system(.noSuchProcess)) }
        setActive()
        update()
        return try await tree(scope, known: try shifted() ? nil : known)
    }

    private func tree(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers?) async throws(ApplicationFailure) -> InterfaceTree {
        switch scope {
            case .application:
                let verified: Set<String> = known?.build == build ? known?.containers ?? [] : []
                var menus: Bool = bars.isEmpty
                for bar in bars where !verified.contains(try bar.locator.text()) { menus = true }
                let app: Element = try application()
                var kept: Set<Int> = []
                for container in open.values where container.parent == nil {
                    if verified.contains(try container.locator.text()), let element = located[container.ref], !scrolled.contains(element) { kept.insert(element) }
                }
                let windows: Set<Int> = Set(app.values[.windows]?.elements ?? []).subtracting(kept)
                var read: AccessibilitySnapshot = try snapshot(of: app, full: windows, menus: menus)
                read.recognized = try await recognizeText(in: read.popUpWindows.map(\.number), labels: known?.labels ?? [])
                let tree: InterfaceTree = try merged(read)
                let fresh: [Container] = tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                let held: [Container] = open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }
                return InterfaceTree(sequence: tree.sequence, containers: fresh + held, located: tree.located, pointer: try Pointer(of: instance.application, windows: read.windows))
            case .container(let ref):
                guard let within = open[ref]?.locator, let root = root(of: within) else { throw stale(ref) }
                let tree = try merged(try snapshot(of: try application(), full: [root]))
                return InterfaceTree(sequence: tree.sequence, containers: tree.containers.filter { container in container.locator.steps.starts(with: within.steps) }, located: tree.located)
            case .menu(let ref):
                return try level(of: ref)
            case .rows(let ref, let from, let count):
                guard let collection = located[ref], let element = handles[collection], let held = controls[ref], let root = root(of: held.control.locator) else { throw stale(ref) }
                var ancestors: [Element] = []
                var seen: Set<AXUIElement> = []
                var current: AXUIElement? = element
                while let active = current, active != applicationElement, ancestors.count < maxLineageDepth, seen.insert(active).inserted {
                    guard let node = try readAvailable(active) else { break }
                    ancestors.append(node)
                    current = node.values[.parent]?.element.flatMap { id in handles[id] }
                }
                let barAttributes: [NSAccessibility.Attribute] = [.verticalScrollBar, .horizontalScrollBar]
                let barIDs: [Int] = ancestors.flatMap { node in barAttributes.compactMap { attribute in node.values[attribute]?.element } }
                let bars: [AXUIElement] = barIDs.compactMap { id in handles[id] }
                let positions: [(bar: AXUIElement, value: AttributeValue.Scalar?)] = try bars.map { (bar: AXUIElement) throws(ApplicationFailure) in
                    (bar, try bar.value(.value)?.scalar)
                }
                let tree: InterfaceTree = try page(collection, of: element, role: held.control.role, root: root, window: from..<from + count)
                locate(tree)
                for (bar, value) in positions {
                    let restored: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in
                        let now: AttributeValue.Scalar? = try bar.value(.value)?.scalar
                        guard let value, let boxed = value.accessibility, now != value else { return }
                        let subject = "scroll position of \(bar.name)"
                        let written: AXError = AXUIElementSetAttributeValue(bar, NSAccessibility.Attribute.value.rawValue as CFString, boxed as CFTypeRef)
                        guard written == .success else { throw ApplicationFailure(written, subject: subject, process: bar.process, call: .action) }
                        let after: AttributeValue.Scalar? = try bar.value(.value)?.scalar
                        guard after == value else { throw ApplicationFailure(subject: subject, reason: .readBack(after)) }
                    }
                    if case .failure(let failure) = restored { send(.failure(failure)) }
                }
                return InterfaceTree(sequence: sequence, containers: tree.containers.filter { read in read.ref == held.container }, located: tree.located)
            case .text(let ref):
                let scope: (locator: Locator, container: Int)? =
                    controls[ref].map { (held: (control: Control, container: Int)) -> (locator: Locator, container: Int) in (held.control.locator, held.container) }
                    ?? open[ref].map { (held: Container) -> (locator: Locator, container: Int) in (held.locator, held.ref) }
                guard let id = located[ref], let element = handles[id], let scope, let root = root(of: scope.locator) else { throw stale(ref) }
                var read = try snapshot(of: try application(), full: [root], reaching: id)
                let record: Element? = read.elements.first { record in record.id == id }
                read.runs[id] = try record.map { (record: Element) throws(ApplicationFailure) in try element.runs(of: record, interning: intern) } ?? []
                let tree = InterfaceTree(read, sequence: sequence, ref: intern)
                return InterfaceTree(sequence: sequence, containers: tree.containers.filter { container in container.ref == scope.container }, located: tree.located)
            case .menus:
                return InterfaceTree(sequence: sequence, containers: bars + levels.values, located: [:])
        }
    }

    private func level(of ref: Int) throws(ApplicationFailure) -> InterfaceTree {
        guard let item = located[ref].flatMap({ id in handles[id] }), let opener = controls[ref], let opens = opener.control.opens else { throw stale(ref) }
        let (answer, itemElement) = try read(item)
        guard answer == .success else { throw item.failure(answer, reading: "attributes") }
        let children: [Int] = itemElement.values[.children]?.elements ?? []
        let held: [Int] = try children.filter { (child: Int) throws(ApplicationFailure) -> Bool in
            let role: NSAccessibility.Role? = try handles[child]?.role
            return role == .menu
        }
        let menus: [Int] = Array(held.prefix(1))
        let (elements, truncated) = try walk(menus.map { menu in (id: menu, reach: .menu, depth: 2) }, page: nil)
        let snap = AccessibilitySnapshot(
            elements: Array(elements.values),
            roots: menus,
            windows: [],
            documents: open.values.compactMap(\.document),
            regular: true,
            focused: nil,
            truncated: truncated,
            extras: nil,
        )
        let level = InterfaceTree(snap, sequence: sequence, under: Dictionary(uniqueKeysWithValues: menus.map { menu in (menu, locators[opens]) }), ref: intern)
        if let held = level.containers.first, !held.controls.isEmpty {
            levels[ref] = held
            locate(level)
            try observe(held, opener: opener)
        }
        return level
    }

    // --- [MENUS]

    func track(_ menu: AXUIElement, openedBy control: Control? = nil) throws(ApplicationFailure) {
        guard let head = try readAvailable(menu) else { return }
        guard head.role == .menu, let frame = head.frame, !frame.isEmpty else { return }
        let row: InstanceState.Window? = try InstanceState.Window.all(.optionOnScreenOnly, of: instance.process.pid, remote: true)
            .filter { row in row.layer >= CGWindowLevelForKey(.popUpMenuWindow) && row.frame.contains(frame) }
            .min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
        let listing: Int? = owners[head.id].flatMap { ref in locators.firstIndex(of: Locator(steps: Array(locators[ref].steps.dropLast()))) }
        let parent: Int? = head.values[.parent]?.element.flatMap { id in owners[id] }
        let opener: (control: Control, container: Int)? = [control?.ref, listing, parent].compactMap { ref in ref.flatMap { ref in controls[ref] } }.first ?? pressed
        let (elements, truncated) = try walk([(id: head.id, reach: .menu, depth: 2)], page: nil)
        let shown: [Element] = elements.values.map { element in
            guard element.id == head.id else { return element }
            var placed: Element = element
            placed.window = row?.number
            return placed
        }
        let snap = AccessibilitySnapshot(
            elements: shown,
            roots: [head.id],
            windows: row.map { row in [row] } ?? [],
            documents: open.values.compactMap(\.document),
            regular: true,
            focused: nil,
            truncated: truncated,
            extras: nil,
        )
        let address: Locator? = opener.map { entry in
            entry.control.opens.map { ref in locators[ref] } ?? entry.control.locator.appending(Locator.Step(role: .element(.menu), key: .sole))
        }
        let tree = InterfaceTree(snap, sequence: sequence, under: address.map { locator in [head.id: locator] } ?? [:], ref: intern)
        guard let container = tree.containers.first(where: { container in container.kind == .menu && !container.controls.isEmpty }) else { return }
        let appeared: Bool = open[container.ref] == nil
        locate(tree)
        open[container.ref] = container
        if let opener { openedBy[container.ref] = opener }
        if appeared { emit(.opened(container: container.ref, kind: .menu, title: container.title)) }
        try observe(container, opener: opener)
    }

    nonisolated func presenting<Value>(
        _ ref: Int?,
        by opening: NSAccessibility.Action? = nil,
        keeping: Bool = false,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(ApplicationFailure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Value, activation: ActivationState?, restored: ApplicationFailure?) {
        guard let ref else { return (try await body([]), nil, nil) }
        let process: pid_t = instance.process.pid
        let front: NSRunningApplication? = try WindowServerConnection.frontProcess().flatMap(NSRunningApplication.init(processIdentifier:))
        var levels: [(container: Container?, activation: ActivationState?, keeping: Bool)] = []
        let value: Result<Value, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> Value in
            while let level = try await self.popUp(toward: ref, by: opening, keeping: keeping, past: levels.count, clock: clock) { levels.append(level) }
            return try await body(levels.compactMap(\.container))
        }
        let kept: Bool = value.is(\.success) && levels.contains(where: \.keeping)
        let keptMenu: Bool = kept && levels.last?.container?.kind == .menu
        let opened: Int? = keptMenu ? nil : levels.first { level in level.container?.kind == .menu && level.activation != nil }?.container?.ref
        let closed: Result<Void, ApplicationFailure> = await withTaskCancellationShield { await Result { () async throws(ApplicationFailure) in try await self.cancel(opened, clock: clock) } }
        let standing: Bool = kept || levels.contains { level in level.container.map { container in container.kind != .menu } == true }
        let restoring: Result<Bool?, ApplicationFailure> = await withTaskCancellationShield {
            await Result { () async throws(ApplicationFailure) -> Bool? in
                let fronted: pid_t? = try WindowServerConnection.frontProcess()
                guard !standing, let front, front.processIdentifier != process, fronted == process else { return nil }
                let activations = await self.messages()
                guard front.activate(from: self.instance.application, options: []) else { return false }
                let receded: Void? = try await self.next({ change in change[case: \.frontmost] == false ? () : nil }, in: activations, clock: clock)
                return receded != nil
            }
        }
        let (back, unrestored): (Bool?, ApplicationFailure?) =
            switch restoring {
                case .success(let back): (back, nil)
                case .failure(let failure): (false, failure)
            }
        let unclosed: ApplicationFailure? =
            switch closed {
                case .success: nil
                case .failure(let failure): failure
            }
        let presented: Value = try value.get()
        let shown: [ActivationState] = levels.compactMap(\.activation)
        let fronted: pid_t? = try WindowServerConnection.frontProcess()
        let ahead: Bool = standing && !shown.isEmpty && front?.processIdentifier != process && fronted == process
        let stated: ActivationState? = ahead ? .foreground : shown.first { held in held == .foreground } ?? shown.first
        let activation: ActivationState? = back.map(ActivationState.restored(back:)) ?? stated
        return (presented, activation, unclosed ?? unrestored)
    }

    nonisolated func presenting<Value>(
        _ refs: ArraySlice<Int>,
        clock: some Clock<Duration> = SuspendingClock(),
        _ body: ([Container]) async throws(ApplicationFailure) -> Value,
    ) async throws(ApplicationFailure) -> (value: Value, activation: ActivationState?, restored: ApplicationFailure?) {
        guard let ref = refs.first else { return (try await body([]), nil, nil) }
        let reached = try await presenting(ref, clock: clock) {
            (outer: [Container]) async throws(ApplicationFailure) -> (value: Value, activation: ActivationState?, restored: ApplicationFailure?) in
            try await presenting(refs.dropFirst(), clock: clock) { (inner: [Container]) async throws(ApplicationFailure) -> Value in try await body(outer + inner) }
        }
        return (reached.value.value, reached.activation ?? reached.value.activation, reached.value.restored ?? reached.restored)
    }

    private func popUp(
        toward ref: Int,
        by opening: NSAccessibility.Action?,
        keeping: Bool,
        past count: Int,
        clock: some Clock<Duration>,
    ) async throws(ApplicationFailure) -> (container: Container?, activation: ActivationState?, keeping: Bool)? {
        guard locators.indices.contains(ref) else { throw stale(ref) }
        let openers: [(control: Control, action: NSAccessibility.Action)] = Array(openers(along: locators[ref].steps, by: opening))
        guard openers.indices.contains(count) else { return nil }
        let (opener, requested): (Control, NSAccessibility.Action) = openers[count]
        let terminal: Bool = opener.ref == ref && opening != nil
        let kept: Bool = keeping && terminal
        let extra: Bool = bars.contains { bar in bar.kind == .statusItem && opener.locator.steps.starts(with: bar.locator.steps) }
        let native: Bool = bars.contains { bar in bar.kind == .menuBar && opener.locator.steps.starts(with: bar.locator.steps) }
        guard !extra || opening != nil || opener.ref != ref else { return nil }
        let element: AXUIElement = try await resolve(opener.ref)
        let (answer, shown) = try read(element)
        guard answer == .success else { throw element.failure(answer, reading: "attributes") }
        let anchored: [Container] = open.values.filter { (held: Container) -> Bool in
            held.kind == .menu ? held.locator.steps.dropLast().elementsEqual(opener.locator.steps) : openedBy[held.ref]?.control.ref == opener.ref
        }
        for standing in anchored where try usable(standing) { return (standing, nil, kept) }
        let action: NSAccessibility.Action = !terminal && !shown.actions.contains(requested) && shown.actions.contains(.showMenu) ? .showMenu : requested
        let subject: String = "\(action.rawValue) on \(element.name)"
        guard action != .showMenu || shown.actions.contains(.showMenu) else { throw ApplicationFailure(subject: subject, reason: .refused) }
        let process: pid_t = instance.process.pid
        if shown.frame?.isEmpty != false, extra { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .absent) }
        if native, opener.role == .menuBarItem {
            let owner: NSRunningApplication? = NSWorkspace.shared.menuBarOwningApplication
            guard owner?.processIdentifier == process else { throw ApplicationFailure(subject: subject, reason: .frontElsewhere(owner?.localizedName)) }
        }
        let events = messages(replaying: false)
        let before: Set<CGWindowID> = try Set(InstanceState.Window.all([.optionOnScreenOnly, .excludeDesktopElements], of: process).map(\.number))
        let existing: Set<Int> = Set(open.values.filter { held in held.kind != .menu || !held.locator.steps.dropLast().elementsEqual(opener.locator.steps) }.map(\.ref))
        let collapsed: Bool = shown.flag(.expanded) == false
        let (replies, reply) = AsyncStream<Result<AXError, ApplicationFailure>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pressing(opener.ref)
        defer { pressing(nil) }
        let hold = try await ForegroundGrant.shared.holding(
            excluding: { application in application.processIdentifier == process },
            { () async throws(ApplicationFailure) -> (readback: Opening?, pressed: Task<Result<AXError, ApplicationFailure>, Never>) in
                let pressed: Task<Result<AXError, ApplicationFailure>, Never> = Task(executorPreference: Self.actions) {
                    let answer = Result { () throws(ApplicationFailure) -> AXError in try Self.press(element, action: action) }
                    reply.yield(answer)
                    reply.finish()
                    return answer
                }
                let readback: Opening? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(ApplicationFailure) -> Opening in
                    let states = events.filter { message in message.is(\.state) }.map { _ in Result<AXError, ApplicationFailure>?.none }
                    for await wake in chain([Result<AXError, ApplicationFailure>?.none].async, merge(states, replies.map(Optional.some))) {
                        _ = try wake?.get()
                        guard let read = try await self.opening(of: opener, after: existing, windows: before, collapsed: collapsed) else { continue }
                        return read
                    }
                    throw ApplicationFailure(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
                }
                return (readback, pressed)
            },
        )
        if let released = hold.released { send(.failure(released)) }
        let (readback, pressed) = try hold.value.get()
        let activation: ActivationState = instance.application.isActive ? .foreground : .background
        switch readback {
            case .container(let container): return (container, activation, kept)
            case .expanded: return (nil, activation, kept)
            case .none:
                let replied: AXError = try await pressed.value.get()
                throw replied == .cannotComplete ? ApplicationFailure(replied, subject: subject, process: process, call: .action) : ApplicationFailure(subject: subject, reason: .noChangeSeen)
        }
    }

    private func opening(of opener: Control, after existing: Set<Int>, windows: Set<CGWindowID>, collapsed: Bool) throws(ApplicationFailure) -> Opening? {
        guard let element = located[opener.ref].flatMap({ id in handles[id] }) else { return nil }
        let (answer, shown) = try read(element)
        if answer == .apiDisabled { throw element.failure(answer, reading: "attributes") }
        guard answer == .success else { return nil }
        let children = Set(shown.children)
        let linked = Set(shown.values[.linkedUIElements]?.elements ?? [])
        for id in children {
            guard let child = handles[id] else { continue }
            do throws(ApplicationFailure) {
                try track(child, openedBy: opener)
            } catch  where error.reason == .unanswered {}
        }
        let fresh = open.values.filter { held in !existing.contains(held.ref) }
        let attached: [Container] = fresh.filter { (held: Container) -> Bool in
            guard let id = located[held.ref] else { return false }
            let addressed: Bool = held.kind == .menu && held.locator.steps.dropLast().elementsEqual(opener.locator.steps)
            return addressed || children.contains(id) || linked.contains(id)
        }
        for scope in attached where try usable(scope) { return .container(scope) }
        let appeared: [Container] = try fresh.filter { (held: Container) throws(ApplicationFailure) -> Bool in
            guard held.parent == nil, openedBy[held.ref]?.control.ref == opener.ref, held.window.map({ number in !windows.contains(number) }) == true else { return false }
            return try usable(held)
        }
        if appeared.count == 1 { return appeared.first.map(Opening.container) }
        let expanded: Bool? = shown.flag(.expanded)
        guard collapsed, expanded == true else { return nil }
        if let root = root(of: opener.locator) { scrolled.insert(root) }
        return .expanded
    }

    private func usable(_ container: Container) throws(ApplicationFailure) -> Bool {
        guard !container.opaque, !container.closed, !container.controls.isEmpty || !container.text.isEmpty,
            let element = located[container.ref].flatMap({ id in handles[id] })
        else { return false }
        if let number = container.window {
            let row: InstanceState.Window? = try InstanceState.Window.all(.optionIncludingWindow, relativeTo: number).first { row in row.number == number }
            guard row?.onScreen == true else { return false }
        }
        return try element.frame?.isEmpty == false
    }

    private func openers(along steps: [Locator.Step], by opening: NSAccessibility.Action?) -> some Sequence<(control: Control, action: NSAccessibility.Action)> {
        steps.indices.lazy.compactMap { index -> (control: Control, action: NSAccessibility.Action)? in
            let control: Control? = self.locators.firstIndex(of: Locator(steps: Array(steps[...index]))).flatMap { ref in self.controls[ref]?.control }
            return switch (control, index < steps.count - 1, opening) {
                case (.some(let control), false, .some(let action)): (control, action)
                case (.some(let control), _, _) where control.opens != nil || control.opensPopup == true: (control, .press)
                case (.some(let control), true, _) where steps[index + 1].role == .element(.menu): (control, .showMenu)
                case (.some, _, _), (.none, _, _): nil
            }
        }
    }

    private func cancel(_ level: Int?, clock: some Clock<Duration>) async throws(ApplicationFailure) {
        guard let level, open[level] != nil, let element = located[level].flatMap({ id in handles[id] }) else { return }
        let events = messages()
        let answer = AXUIElementPerformAction(element, NSAccessibility.Action.cancel.rawValue as CFString)
        guard try await next({ change in change[case: \.closed]?.container == level ? () : nil }, in: events, clock: clock) != nil else {
            let subject = "\(NSAccessibility.Action.cancel.rawValue) on \(element.name)"
            throw answer == .success
                ? ApplicationFailure(subject: subject, reason: .noChangeSeen)
                : ApplicationFailure(answer, subject: subject, process: instance.process.pid)
        }
    }

    // --- [RESOLUTION]

    func resolve(_ ref: Int) async throws(ApplicationFailure) -> AXUIElement {
        guard locators.indices.contains(ref) else { throw stale(ref) }
        let live = { () -> AXUIElement? in self.located[ref].flatMap { id in self.handles[id] } }
        let steps: [Locator.Step] = locators[ref].steps
        let within: InterfaceTree.ReadScope? = open.values.last { container in steps.starts(with: container.locator.steps) }.map { container in .container(ref: container.ref) }
        let scope: InterfaceTree.ReadScope? = within ?? (open.isEmpty && bars.isEmpty ? .application : nil)
        if live() == nil, let scope { _ = try await interface(scope) }
        for (opener, _) in openers(along: locators[ref].steps, by: nil)
        where live() == nil && opener.ref != ref && opener.opens != nil && located[opener.ref].flatMap({ id in handles[id] }) != nil {
            _ = try level(of: opener.ref)
        }
        let row: (control: Control, container: Int)?
        if let held = controls[ref] {
            row = held.control.kind == .row ? held : held.control.parent.flatMap { parent in controls[parent] }
        } else {
            row = nil
        }
        let collection: Int? = row.flatMap { row in self.lists[row.control.ref] }.flatMap { list in self.controls[list]?.control.role == .list ? nil : list }
        let list: AXUIElement? = collection.flatMap { list in self.located[list] }.flatMap { id in self.handles[id] }
        if live() == nil, let row, let index = row.control.index, let list {
            let fetched: AXUIElement? = try list.elements(.rows, in: index..<index + 1).first
            let scrolling: NSAccessibility.Action = .scrollToVisibleAction
            let shown: AXError? = fetched.map { row in AXUIElementPerformAction(row, scrolling.rawValue as CFString) }
            if let fetched, let shown, shown != .success { throw ApplicationFailure(shown, subject: "\(scrolling.rawValue) on \(fetched.name)", process: fetched.process, call: .action) }
            if shown == .success { _ = try await interface(.container(ref: row.container)) }
        }
        guard let element = live() else { throw stale(ref) }
        return element
    }

    func frame(of ref: Int) async throws(ApplicationFailure) -> (window: CGWindowID?, frame: CGRect) {
        if let shown = drawn[ref] {
            guard rows.contains(where: { row in row.number == shown.window }) else { throw stale(ref) }
            return (shown.window, shown.frame)
        }
        let element = try await resolve(ref)
        let (answer, values) = element.attributes([.position, .size], interning: intern)
        guard answer == .success else { throw element.failure(answer, reading: "frame") }
        guard let frame = values.frame else { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .absent) }
        return (open[controls[ref]?.container ?? ref]?.window, frame)
    }

    private func stale(_ ref: Int) -> ApplicationFailure {
        let steps: [Locator.Step] = locators.indices.contains(ref) ? locators[ref].steps : []
        let reached: Container? = open.values.lazy.filter { container in steps.starts(with: container.locator.steps) }.max { first, second in first.locator.steps.count < second.locator.steps.count }
        let control: Control? = controls[ref]?.control
        let role: String = control.flatMap { control in control.role.description(with: control.subrole) } ?? "reference"
        let subject: String = (control?.label?.text ?? open[ref]?.title).map { label in "\(role) \(String(reflecting: label))" } ?? role
        return ApplicationFailure(subject: subject, reason: .notOpen(nearest: reached?.controls.compactMap(\.label?.text) ?? []))
    }
}
