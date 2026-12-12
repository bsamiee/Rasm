internal import Errors
internal import Algorithms
internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let menuRoles: Set<NSAccessibility.Role> = [.menuBar, .menuBarItem, .menu, .menuItem]

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        let (answer, read) = element.element(intern(element), interning: intern)
        reconciliation.unanswered = answer == .cannotComplete ? reconciliation.unanswered ?? asked : nil
        let visible: String? =
            switch (answer, read.role, read.values[.value]?.text, read.values[.visibleCharacterRange]?.range) {
            case let (.success, .textField?, value?, range?), let (.success, .textArea?, value?, range?):
                Range(NSRange(location: range.location, length: range.length), in: value).map { shown in String(value[shown]) }
            case (_, _, _, _): nil
            }
        return (answer, visible.map { text in read.merging([.value: .text(value: text)]) } ?? read)
    }

    func readAvailable(_ element: AXUIElement) throws(DomainError<AutomationReason>) -> AccessibilityElement? {
        let (answer, shown) = read(element)
        return try element.answered(answer, shown, reading: "element")
    }

    func application() throws(DomainError<AutomationReason>) -> AccessibilityElement {
        let (answer, app) = read(applicationElement)
        return switch answer {
        case .success:
            app.merging([
                .windows: .list(values: OrderedSet((app.values[.windows]?.elements ?? []) + reconciliation.notifiedWindows.values.map { element in intern(element) }).map(AttributeValue.element(id:)))
            ])
        case let refused: throw applicationElement.failure(refused, reading: "application")
        }
    }

    func hasOpenMenus() -> Bool { open.values.contains { container in container.kind == .menu } }

    func walk(
        _ starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)], page: AccessibilitySnapshot.Page?
    ) throws(DomainError<AutomationReason>) -> (elements: [AccessibilityElement.ID: AccessibilityElement], truncated: [AccessibilityElement.ID]) {
        let top: AccessibilityElement.ID = intern(applicationElement)
        let shared: Set<CGWindowID> = Set(reconciliation.rows.filter(\.shared).map(\.number))
        let pending = starts.reversed().map { start in (id: start.id, parent: AccessibilityElement.ID?.none, reach: start.reach, depth: start.depth) }
        let visits = Swift.sequence(state: (read: Set<AccessibilityElement.ID>(), pending: pending)) {
            [self] state -> Result<(node: AccessibilityElement?, cut: [AccessibilityElement.ID]), DomainError<AutomationReason>>? in
            state.pending.popLast().map { next -> Result<(node: AccessibilityElement?, cut: [AccessibilityElement.ID]), DomainError<AutomationReason>> in
                let room: Bool = state.read.count < policy.walkBudget && !Task.isCancelled
                let element: AXUIElement? = room && !state.read.contains(next.id) ? handleStore.handles[next.id] : nil
                let shown: (answer: AXError, element: AccessibilityElement)? = element.map { element in read(element) }
                let reach: Reach = next.reach == .menu && shown?.element.role.map(menuRoles.contains) == false ? .window : next.reach
                let depth: Int = reach == next.reach ? next.depth : .max
                let grown = Result { () throws(DomainError<AutomationReason>) -> AccessibilityElement? in
                    let expansion: (node: AccessibilityElement, children: [AccessibilityElement.ID], below: Reach)? =
                        switch (element, shown, reach) {
                        case let (_, (.success, node)?, .window) where next.parent != nil && node.role == .menu: nil
                        case let (_, (.success, node)?, .application): (node, [], .application)
                        case let (_, (.success, node)?, .window) where node.role == .menuBar || node.role == .menuBarItem: (node, node.elementChildren, .menu)
                        case let (element?, (.success, node)?, .window) where node.window.map(shared.contains) == true && element.isRemoteWebContent:
                            (node, try element.elements(matching: [.anyTypeSearchKey], containing: nil, visibleOnly: true).map { child in intern(child) }, .window)
                        case let (_, (.success, node)?, .window): (node, node.children(paging: page), .window)
                        case let (_, (.success, node)?, .menu): (node, depth > 0 ? node.elementChildren : [], .menu)
                        case (_, _, _): nil
                        }
                    _ = expansion.map { node, children, below in
                        state.read.insert(node.id)
                        let parents = [node.values[.parent]?.element].compactMap(\.self).filter { parent in reach != .menu && node.role != .window && parent != top && !state.read.contains(parent) }
                        let climb = parents.map { parent in (id: parent, parent: AccessibilityElement.ID?.none, reach: Reach.window, depth: 0) }
                        let descent = children.reversed().map { child in (id: child, parent: Optional(next.id), reach: below, depth: depth == .max ? Int.max : depth - 1) }
                        state.pending.append(contentsOf: climb + descent)
                    }
                    return expansion?.node
                }
                return switch (room, element, shown?.answer, grown) {
                case (false, _, _, _), (true, _, .cannotComplete, _): .success((nil, ([next] + exchange(&state.pending, with: [])).map { entry in entry.parent ?? entry.id }))
                case let (true, element?, .apiDisabled?, _): .failure(element.failure(.apiDisabled, reading: "element"))
                case let (true, _, _, .failure(failure)): .failure(failure)
                case let (true, _, _, .success(node)): .success((node, []))
                }
            }
        }
        let visited = try visits.map { visit throws(DomainError<AutomationReason>) in try visit.get() }
        return (visited.compactMap(\.node).keyed(by: \.id), visited.flatMap(\.cut))
    }

    func snapshot(
        of app: AccessibilityElement, full: Set<AccessibilityElement.ID>, reaching target: AccessibilityElement.ID? = nil, page: AccessibilitySnapshot.Page? = nil,
        runs: [AccessibilityElement.ID: [Control.Run]] = [:]
    ) throws(DomainError<AutomationReason>) -> AccessibilitySnapshot {
        let windows: [AccessibilityElement.ID] = app.values[.windows]?.elements ?? []
        let bars: [AccessibilityElement.ID] = app.menuBars.filter(full.contains)
        let starts: [(id: AccessibilityElement.ID, reach: Reach, depth: Int)] =
            windows.map { window in (window, full.contains(window) ? .window : .application, 0) } + bars.map { bar in (bar, .menu, 1) }
            + [page?.collection, target].compactMap(\.self).map { hit in (hit, .window, Int.max) }
        let (elements, truncated) = try walk(starts, page: page)
        var read = AccessibilitySnapshot(
            elements: Array(elements.values), roots: windows + bars, windows: self.windows(blocking: false), documents: Array(openCommandDocuments), regular: instance.activationPolicy == .regular,
            focused: app.values[.focusedUIElement]?.element, truncated: truncated, extras: app.values[.extrasMenuBar]?.element, full: full, runs: runs, page: page)
        let (described, hosts, _) = read.coverage
        let remote: [InstanceState.Window] = read.windows.filter { row in row.remote != nil && !described.contains(row.number) }
        let catalog = WindowCatalog(connection: connection)
        let records: [WindowRecord] = remote.isEmpty ? [] : catalog.allWindows(options: [.spaces])
        let served: [(id: AccessibilityElement.ID, host: AccessibilityElement.ID?)] = try remote.map {
            row throws(DomainError<AutomationReason>) -> (id: AccessibilityElement.ID, host: AccessibilityElement.ID?)? in
            try row.remote.flatMap { number in InstanceState.Window.described(number, in: catalog)?.owner }.map { owner throws(DomainError<AutomationReason>) in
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

    func merged(_ snapshot: AccessibilitySnapshot) throws(DomainError<AutomationReason>) -> InterfaceTree {
        reconciliation.scrolled.subtract(snapshot.full)
        let read = InterfaceTree(snapshot, sequence: sequence, ref: intern)
        let changes: [InstanceEvent.Change] = read.containers.flatMap(\.controls).flatMap { control -> [InstanceEvent.Change] in
            handleStore.controls[control.ref].map { held -> [InstanceEvent.Change] in
                let stated: [InstanceEvent.Change?] = [
                    control.value.flatMap { value in held.control.value == value ? nil : InstanceEvent.Change.value(control: control.ref, kind: control.kind, value: value) },
                    control.selected.flatMap { evidence in
                        held.control.selected == evidence && held.control.value == control.value ? nil : InstanceEvent.Change.selection(control: control.ref, kind: control.kind, evidence: evidence)
                    }, held.control.label == control.label ? nil : .title(control: control.ref), held.control.expanded == control.expanded ? nil : .expanded(control: control.ref)
                ]
                return stated.compactMap(\.self)
            } ?? []
        }
        changes.forEach(emit)
        locate(read)
        let roots: Set<AccessibilityElement.ID> = Set(snapshot.roots)
        let (contents, menuBars) = read.containers.partitioned { container in container.kind == .menuBar || container.kind == .statusItem }
        let fresh = OrderedDictionary(contents.filter { container in root(of: container.locator).map(snapshot.full.contains) == true }.map { container in (container.ref, container) }) { first, _ in
            first
        }
        let opened: Set<Int> = Set(fresh.keys.filter { ref in open[ref] == nil })
        shut(
            open.values.filter { container in
                container.kind != .menu && fresh[container.ref] == nil && root(of: container.locator).map { root in snapshot.full.contains(root) || !roots.contains(root) } != false
            })
        let answers: [(Int, InstanceEvent.Answer)?] = try fresh.values.filter { container in container.prompting && secured[container.ref] == nil }.map {
            container throws(DomainError<AutomationReason>) -> (Int, InstanceEvent.Answer)? in
            let field: Control? = container.controls.first { control in control.subrole == .secureTextField }
            let element: AXUIElement? = field.flatMap { field in handleStore.element(field.ref) }
            return switch (field, element.map { element in Result { () throws(DomainError<AutomationReason>) in try element.settable(.value) } }) {
            case let (field?, .success(false)?): (container.ref, InstanceEvent.Answer(ref: field.ref, label: field.label?.text))
            case let (_, .failure(failure)?) where !failure.reason.is(\.notOpen): throw failure
            case (_, _): nil
            }
        }
        let entered: [Int: InstanceEvent.Answer] = Dictionary(answers.compactMap(\.self)) { first, _ in first }
        fresh.values.filter { container in opened.contains(container.ref) || entered[container.ref] != nil }.forEach { container in
            let activation: ActivationState? = entered[container.ref].map { _ in instance.isActive ? .foreground : .background }
            emit(InstanceEvent.Change(opened: container, secure: entered[container.ref], activation: activation))
        }
        secured.merge(entered) { _, read in read }
        open.merge(fresh) { _, read in read }
        bars = menuBars.isEmpty ? bars : menuBars
        _ = try (fresh.values.filter { container in container.kind != .menu || opened.contains(container.ref) } + menuBars).map { container throws(DomainError<AutomationReason>) in
            try observe(container, opener: openedBy[container.ref])
        }
        return read
    }

    func observe(_ container: Container, opener: (control: Control, container: Int)?) throws(DomainError<AutomationReason>) {
        let observation = try InterfaceSnapshot(container, in: open, build: build, opener: opener, after: sent[container.ref], at: .now, locator: { ref in handleStore.locators[ref] })
        sent[container.ref] = observation
        send(.observation(SessionSnapshot(instance: instance.process, identifier: instance.bundleIdentifier, language: language.minimalIdentifier, observation: observation)))
    }

    func shut(_ containers: [Container]) {
        let refs = Set(containers.map(\.ref))
        let front: Result<String?, DomainError<AutomationReason>> =
            instance.isActive || refs.isEmpty
            ? .success(nil)
            : Result { () throws(DomainError<AutomationReason>) -> String? in
                try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }.flatMap(ServerConnection.processDisplayName(of:))
            }
        _ = front[case: \.failure].map { failure in send(.failure(failure)) }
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

    func interface(_ scope: InterfaceTree.ReadScope, known: InterfaceTree.CachedContainers? = nil) async throws(DomainError<AutomationReason>) -> InterfaceTree {
        try await settled()
        watch(.active)
        _ = update()
        let cached: InterfaceTree.CachedContainers? = shifted() ? nil : known
        switch scope {
        case .application:
            let verified: Set<Locator> = cached?.build == build ? cached?.containers ?? [] : []
            let app: AccessibilityElement = try application()
            let kept: Set<AccessibilityElement.ID> = Set(
                open.values.filter { container in container.parent == nil && verified.contains(container.locator.stored) }.compactMap { container in handleStore.located[container.ref] }
            ).subtracting(reconciliation.scrolled)
            let unverified: Bool = bars.isEmpty || bars.contains { bar in !verified.contains(bar.locator.stored) }
            var read: AccessibilitySnapshot = try snapshot(of: app, full: Set(app.values[.windows]?.elements ?? []).subtracting(kept).union(unverified ? app.menuBars : []))
            read.recognized = try await recognizeText(in: read.coverage.drawn.filter(\.popUp).map(\.window.number), labels: Array(cached?.labels ?? []))
            let tree: InterfaceTree = try merged(read)
            let cursor: DesktopCursor? =
                instance.isActive ? await CursorController(connection: connection).currentCursor(windows: WindowCatalog(connection: connection).allWindows(options: [.spaces])) : nil
            let pointer: InterfaceTree.Pointer? =
                switch (cursor?.shape, cursor?.draggingFrame ?? read.windows.first(where: { row in row.layer == DesktopCursor.draggingWindowLevel && row.onScreen })?.frame) {
                case (nil, nil): nil
                case let (shape, dragging): InterfaceTree.Pointer(cursor: shape, draggingFrame: dragging)
                }
            return InterfaceTree(
                sequence: tree.sequence,
                containers: tree.containers.filter { container in root(of: container.locator).map(kept.contains) != true }
                    + open.values.filter { container in container.kind != .menu && root(of: container.locator).map(kept.contains) == true }, located: tree.located, pointer: pointer)
        case .container(let ref):
            return switch open[ref].flatMap({ container in root(of: container.locator).map { root in (within: container.locator, root: root) } }) {
            case let (within, root)?: try merged(snapshot(of: application(), full: [root])).filter { container in container.locator.steps.starts(with: within.steps) }
            case nil: throw stale(ref)
            }
        case .menu(let ref): return try level(of: ref)
        case .rows(let ref, let from, let count):
            let (collection, element, control, container, root) = try held(ref)
            let window: Range<Int> = from..<(from + count)
            let positions: [(bar: AXUIElement, before: Double)] = try Array(
                element.ancestors.prefix(policy.lineageLimit).prefix { ancestor in ancestor != applicationElement }.map { ancestor throws(DomainError<AutomationReason>) in
                    try [NSAccessibility.Attribute.verticalScrollBar, .horizontalScrollBar].map { attribute throws(DomainError<AutomationReason>) in try ancestor.elements(attribute) }.joined()
                }.joined()
            ).map { bar throws(DomainError<AutomationReason>) in try bar.value(.value)?.number.map { before in (bar: bar, before: before) } }.compactMap(\.self)
            let source: (rows: [AXUIElement], members: Range<Int>?) =
                switch control.role {
                case .outline: (try element.elements(.children), window)
                default: (try element.elements(.rows, in: window), nil)
                }
            let read = try snapshot(of: application(), full: [root], page: AccessibilitySnapshot.Page(collection: collection, rows: source.rows.map { row in intern(row) }))
            let tree = InterfaceTree(read, sequence: sequence, ref: intern)
            locate(tree)
            positions.compactMap { bar, before -> DomainError<AutomationReason>? in
                switch Result(catching: { () throws(DomainError<AutomationReason>) -> Double? in try bar.value(.value)?.number == before ? before : bar.scroll(to: before) }) {
                case .success(before): nil
                case .success(let after): DomainError<AutomationReason>(subject: "scroll bar of \(bar.diagnosticName)", reason: .readBack(after.map(AttributeValue.Scalar.number)))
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
                ref: intern)
            locate(tree)
            return tree.filter { shown in shown.ref == container }
        case .menus:
            let app: AccessibilityElement = try application()
            return try merged(snapshot(of: app, full: Set(app.menuBars)))
        }
    }

    private func settled() async throws(DomainError<AutomationReason>) {
        switch (closed, Self.stepping, steps.running) {
        case (true, _, _): throw DomainError<AutomationReason>(subject: instance.displayName, reason: .system(.noSuchProcess))
        case (false, false, 1...):
            await withCheckedContinuation { waiter in steps.waiting.append(waiter) }
            try await settled()
        case (false, _, _): ()
        }
    }

    private func held(_ ref: Int) throws(DomainError<AutomationReason>) -> (id: AccessibilityElement.ID, element: AXUIElement, control: Control, container: Int, root: AccessibilityElement.ID) {
        let held: (control: Control, container: Int)? = handleStore.controls[ref]
        return switch (handleStore.located[ref], handleStore.element(ref), held, held.flatMap { held in root(of: held.control.locator) }) {
        case let (id?, element?, held?, root?): (id, element, held.control, held.container, root)
        case (_, _, _, _): throw stale(ref)
        }
    }
}

extension AccessibilityElement {
    var menuBars: [ID] { [NSAccessibility.Attribute.menuBar, .extrasMenuBar].compactMap { attribute in values[attribute]?.element } }

    func merging(_ patch: [NSAccessibility.Attribute: AttributeValue]) -> Self {
        var patched = self
        patched.values.merge(patch) { _, replaced in replaced }
        return patched
    }
}

extension InterfaceTree {
    func filter(_ isIncluded: (Container) -> Bool, controls shown: (Control) -> Bool = { _ in true }) -> Self {
        InterfaceTree(
            sequence: sequence,
            containers: containers.filter(isIncluded).map { container in
                var kept = container
                kept.controls = container.controls.filter(shown)
                return kept
            }, located: located, drawn: drawn, pointer: pointer)
    }
}
