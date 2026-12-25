internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    static var front: Self? {
        get throws(AutomationError) {
            try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess).flatMap { pid throws(AutomationError) in
                try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try all { application in application.processIdentifier == pid }.first }
            }
        }
    }
}

extension ApplicationSession {
    private enum AncestorScope: Sendable {
        case open(Int)
        case surface(AXElementHandle)
    }

    private static let surfaceRoles: Set<NSAccessibility.Role> = [.sheet, .drawer, .popover]
    private static let dialogSubroles: Set<NSAccessibility.Subrole> = [.dialog, .systemDialog, .applicationDialog, .applicationAlertDialog]
    private static let unplacedRequest = AXElementRequest(
        attributes: [.role, .subrole, .parent, .topLevelUIElement, .window, .modal], includeActions: false, includeSettableValue: false, includeRowCount: false, includeWindowID: false)
    private static let valueChangedRequest = AXElementRequest(
        attributes: [.role, .topLevelUIElement, .value, .visibleCharacterRange, .numberOfCharacters], includeActions: false, includeSettableValue: false, includeRowCount: false, includeWindowID: false
    )

    // --- [EVENTS]

    func eventReports() async -> AsyncStream<EventReceipt>? {
        await register()
        return observer?[case: \.success] != nil && answered.contains(.eventProcessed) ? eventReceipts.stream() : nil
    }

    nonisolated func delivered(_ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, in reports: AsyncStream<EventReceipt>?, clock: some Clock<Duration>) async throws(AutomationError) -> Bool {
        switch (proving, reports) {
        case (let proving?, let reports?):
            let receipt = await Task.withDeadline(clock.now.advanced(by: policy.messagingTimeout), clock: clock) { () async -> EventReceipt? in
                await reports.first { report in proving.userData.contains(report.userData) && report.stateID == proving.stateID }
            }
            return switch receipt {
            case .some(.some): true
            case .some(nil): throw AutomationError(Task.isCancelled ? .cancelled : .system(.noSuchProcess))
            case nil: throw AutomationError(.unansweredMayHaveRun)
            }
        case (nil, _), (_, nil): return false
        }
    }

    nonisolated func next<Matched: Sendable>(
        _ match: @escaping @Sendable (InstanceEvent.Change) async -> Matched?, in stream: some AsyncSequence<Message, Never> & Sendable, clock: some Clock<Duration>, within timeout: Duration? = nil
    ) async throws(AutomationError) -> Matched? {
        let exited = AutomationError(.system(.noSuchProcess))
        return try await Task.withDeadline(clock.now.advanced(by: timeout ?? policy.messagingTimeout), clock: clock) { () async throws(AutomationError) -> Matched? in
            let fresh = stream.reductions((newest: Int.min, message: Message?.none)) { (held: (newest: Int, message: Message?), message: Message) -> (newest: Int, message: Message?) in
                switch message.event?.sequence {
                case let replayed? where replayed <= held.newest: (held.newest, nil)
                case let sequence?: (sequence, message)
                case nil: (held.newest, message)
                }
            }
            let verdicts = fresh.compactMap { (held: (newest: Int, message: Message?)) async -> Result<Matched, AutomationError>? in
                switch held.message {
                case .event(let event): await match(event.change).map { matched in .success(matched) }
                case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                case .state(.exited): .failure(exited)
                case .state(.running), .observation, nil: nil
                }
            }
            return try await verdicts.first { _ in true }?.get()
        }.flatMap(\.self)
    }

    func evidence(of change: InstanceEvent.Change, target: ActionTarget) -> ActionStep.StepOutcome.Evidence? {
        let windowed = { (number: CGWindowID?) -> Bool in
            target.window.map { expected in number == expected || self.reconciliation.rows.first { row in row.number == number }?.parent == expected } ?? true
        }
        let inside = { (container: Int) -> Bool in self.enclosing(container).contains { ancestor in windowed(self.open[ancestor]?.window ?? target.placed[ancestor].flatMap(\.self)) } }
        let owned = { (control: Int) -> Bool in self.handleStore.controls[control].map { held in inside(held.container) } == true }
        let aimed = { (control: Int) -> Bool in
            target.control.map { expected in
                expected == control || self.handleStore.optionOwners[expected]?.control == control || self.handleStore.controls[expected]?.control.parent == control
                    || self.handleStore.located[expected].flatMap { id in self.handleStore.located[control] == id ? true : nil } == true
                    || (self.handleStore.controls[expected]?.control.kind.traits.valued != true && owned(control))
            } ?? owned(control)
        }
        let placedWindows = Set(target.placed.values.compactMap(\.self))
        let surfaced = { (container: Int, kind: Container.Kind) -> Bool in
            switch (kind, target.control) {
            case (.menu, let opener?): self.openedBy[container]?.control.ref == opener || !target.placed.keys.contains(container)
            case (_, _): !target.placed.keys.contains(container) || inside(container)
            }
        }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in
            switch (kind, target.control) {
            case (.menu, let opener?): self.openedBy[container]?.control.ref == opener
            case (_, _): inside(container) || target.placed.keys.contains(container) || target.container == container
            }
        }
        return switch change {
        case .value(let control, _, _) where aimed(control): .init(ref: control, change: .value)
        case .selection(let control, _, _) where aimed(control): .init(ref: control, change: .selection)
        case .title(let control) where aimed(control): .init(ref: control, change: .title)
        case .expanded(let control) where aimed(control): .init(ref: control, change: .expanded)
        case .focused(let control, _) where aimed(control): .init(ref: control, change: .focused)
        case .opened(let container, let kind, _, _, _) where surfaced(container, kind), .prompting(let container, let kind, _, _, _, _, _, _, _, _) where surfaced(container, kind):
            .init(ref: container, change: .opened)
        case .closed(let container, let kind, _, _) where shown(container, kind): .init(ref: container, change: .closed)
        case .moved(let container, let kind, _) where target.control == nil && shown(container, kind): .init(ref: container, change: .window)
        case .window(.shown, let window) where !placedWindows.contains(window.number) || (target.control == nil && windowed(window.number)),
            .window(.created, let window) where !placedWindows.contains(window.number) || (target.control == nil && windowed(window.number)):
            .init(ref: nil, change: .window)
        case .window(.destroyed, let window) where target.control == nil && windowed(window.number): .init(ref: nil, change: .window)
        case .started, .opened, .closed, .prompting, .consenting, .focused, .value, .selection, .title, .expanded, .moved, .window, .frontmost, .hidden, .status, .announced, .reported, .sampled,
            .exited:
            nil
        }
    }

    // --- [CONTAINERS]

    func requireReachable(control: Int?, window: CGWindowID?, point: CGPoint? = nil) throws(AutomationError) {
        let owner = container(of: control) ?? control.flatMap(holder)
        let container = owner.flatMap { ref in open[ref] }
        let lineage = Set(owner.map(enclosing) ?? [])
        let aimed = window ?? container?.window
        let blocking = open.values.reversed().first { held in
            let host = held.parent.flatMap { ref in enclosing(ref).lazy.compactMap { ancestor in self.open[ancestor]?.window }.first }
            let separate = held.window.map { number in number == aimed && number != host } == true
            let within = held.window == aimed && point.map { point in held.frame?.contains(point) == true } == true
            return container?.kind != .menu && held.modal && !held.closed && !lineage.contains(held.ref) && !separate && !within && (host.map { number in number == aimed } ?? true)
        }
        switch blocking {
        case let modal?: throw .init(.covered(by: modal.title ?? modal.kind.rawValue))
        case nil: ()
        }
    }

    func isUnopenedMenuItem(_ ref: Int) -> Bool { handleStore.controls[ref].map { held in held.control.role == .menuItem && open[held.container]?.closed == true } == true }

    var hasPromptingContainer: Bool { open.values.contains { container in container.prompting && !container.closed } }

    func container(of control: Int?) -> Int? {
        let live = control.flatMap { ref in ref < 0 ? handleStore.target(in: ~ref, ownedBy: instance.process).flatMap { reference(of: $0.element) } : ref }
        return live.flatMap { ref in handleStore.controls[ref]?.container ?? handleStore.optionOwners[ref]?.container }
    }

    func modalWindow(for control: Int?) -> CGWindowID? {
        (container(of: control) ?? control.flatMap(holder)).flatMap { ref in
            enclosing(ref).lazy.compactMap { ancestor in self.open[ancestor].flatMap { candidate in candidate.modal && !candidate.closed ? candidate.window : nil } }.first
        }
    }

    func menuItem(matching chord: KeyChord) async throws(AutomationError) -> Int? {
        let find: () -> Int? = {
            let matches = self.handleStore.controls.values.filter { held in
                switch (held.control.role, held.control.shortcut.map { shortcut in (Set(shortcut.modifiers) == chord.modifiers, shortcut.key) }) {
                case (.menuItem, (true, let shown)?):
                    switch (shown, chord.key) {
                    case (.character(let shown), .character(let typed)): shown.lowercased() == typed.lowercased()
                    default: shown == chord.key
                    }
                case (_, _): false
                }
            }.map(\.control.ref)
            return matches.count == 1 ? matches.first : nil
        }
        switch find() {
        case let ref?: return ref
        case nil:
            switch bars.isEmpty ? InterfaceTree.ReadScope.menus : nil {
            case let scope?: _ = try await interface(scope)
            case nil: ()
            }
            let openers = bars.values.filter { bar in bar.kind == .menuBar }.flatMap(\.controls).filter { control in control.opens != nil || control.opensPopup == true }
            let tracked = Set(openedBy.values.map(\.control.ref))
            let unread = openers.filter { opener in opener.opens.flatMap { ref in open[ref] } == nil && !tracked.contains(opener.ref) }
            let handles = unread.compactMap { opener in handleStore.element(opener.ref).map { element in (opener: opener, element: element) } }
            let menus =
                handles.isEmpty
                ? []
                : await axWorkers.accessBatch(of: handles.map(\.element)) { target throws(WindowServerError) -> AXElementHandle? in
                    let batch = target.attributeBatch([.role, .children])
                    let values = try batch.answer.answered(batch.values, process: target.process)
                    let role = values?[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
                    let children = (values?[.children]?.elements ?? []).lazy.map { id in batch.handles[id.rawValue] }
                    return switch role {
                    case .menu?: AXElementHandle(target)
                    default: children.first { child in child.role == .menu }.map(AXElementHandle.init)
                    }
                }
            try await zip(handles, menus).async.forEach { pair, outcome async throws(AutomationError) in
                switch outcome {
                case .success(let menu?): _ = try await self.track(menu.element, openedBy: pair.opener)
                case .success(nil): ()
                case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: ()
                case .failure(let failure): throw AutomationError(failure)
                }
            }
            return find()
        }
    }

    func placements() -> [Int: CGWindowID?] { Dictionary(uniqueKeysWithValues: open.map { ref, container in (ref, container.window) }) }

    func pictured(_ control: Int?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = control.flatMap { ref in handleStore.controls[ref] }
        let drawn: Int? = held.flatMap { held in (open[held.container] ?? open[held.control.ref]).flatMap { reached in reached.kind == .menu || reached.opaque ? held.container : nil } }
        return drawn ?? window.flatMap { window in open.values.first { container in container.opaque && container.window == window } }?.ref ?? held?.control.ref
    }

    private func enclosing(_ ref: Int) -> [Int] { Array(Swift.sequence(first: ref) { held in self.open[held]?.parent.flatMap { parent in parent == held ? nil : parent } }.prefix(open.count + 1)) }

    private func holder(_ ref: Int) -> Int? { open[ref] != nil || bars[ref] != nil ? ref : handleStore.controls[ref]?.container }

    // --- [HANDLES]

    func intern(_ element: AXUIElement) -> AccessibilityElement.ID { handleStore.intern(element) }

    func intern(_ locator: Locator) -> Int {
        let (ref, refused) = handleStore.intern(locator)
        switch refused {
        case let failure?: send(.failure(failure))
        case nil: ()
        }
        return ref
    }

    func intern(_ locators: [Locator]) -> [Int] { locators.map { locator in intern(locator.stored) } }

    var pasteboardReference: Int? { handleStore.locators.firstIndex(of: Pasteboard.locator(of: .general).stored) }

    func reference(of element: AXUIElement) -> Int? { handleStore.table[element].flatMap { id in handleStore.owners[id] } }

    func root(of locator: Locator) -> AccessibilityElement.ID? { handleStore.locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in handleStore.located[ref] } }

    func locate(_ tree: InterfaceTree) {
        handleStore.located.merge(tree.located) { _, read in read }
        handleStore.drawn.merge(tree.drawn) { _, read in read }
        handleStore.owners.merge(tree.located.map { ref, element in (element, ref) }) { _, read in read }
        handleStore.controls.merge(tree.containers.flatMap { container in container.controls.map { control in (control.ref, (control: control, container: container.ref)) } }) { _, read in read }
        handleStore.optionOwners.merge(
            tree.containers.flatMap { container in container.controls.flatMap { control in (control.options ?? []).map { option in (option.ref, (control: control.ref, container: container.ref)) } } }
        ) { _, read in read }
        let listed: [(Int, Int)] = tree.containers.flatMap { (container: Container) -> [(Int, Int)] in
            let unparented: [Control] = container.controls.filter { (control: Control) -> Bool in control.parent == nil || control.parent == control.ref }
            return unparented.chunked { (_: Control, next: Control) -> Bool in next.kind == .row }.flatMap { (run: ArraySlice<Control>) -> [(Int, Int)] in
                run.first.map { (collection: Control) -> [(Int, Int)] in collection.kind == .collection ? run.dropFirst().map { (row: Control) -> (Int, Int) in (row.ref, collection.ref) } : [] } ?? []
            }
        }
        handleStore.lists.merge(listed) { _, read in read }
        pruneHandles()
    }

    func pruneHandles() {
        let live: Set<AccessibilityElement.ID>? =
            handleStore.table.count > policy.handleLimit
            ? Set(handleStore.located.values).union(handleStore.liveHandleIDs).union(
                ([applicationElement] + reconciliation.notifiedWindows.values).compactMap { element in handleStore.table[element] }) : nil
        switch live {
        case let live?:
            handleStore.table.compactMap { element, id in live.contains(id) ? nil : element }.forEach { element in handleStore.forget(element) }
            reconciliation.walked = reconciliation.walked.filter { id, _ in live.contains(id) }
        case nil: ()
        }
    }

    // --- [RECONCILIATION]

    var absorbed: Bool { reconciling == 0 && !reconciliation.windowsChanged && reconciliation.deferredNotifications.isEmpty && pendingNotifications.withLock { queued in queued.isEmpty } }

    func quiescence() -> AsyncStream<Bool> { absorbing.stream(initial: [absorbed]) }

    func reconcile(
        _ marked: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)]
    ) async throws(AutomationError) -> [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] {
        let noticed = { (names: Set<NSAccessibility.Notification>) -> [AXUIElement] in marked.filter { _, held in !held.names.isDisjoint(with: names) }.map(\.key) }
        let referenced = { (names: Set<NSAccessibility.Notification>) in noticed(names).compactMap { element in self.reference(of: element).map { ref in (element: element, ref: ref) } } }
        let destroyed: Set<AXUIElement> = Set(noticed([.uiElementDestroyed]))
        let gone: Set<Int> = Set(destroyed.compactMap { element in reference(of: element).flatMap { ref in open[ref].flatMap { held in held.kind == .menu ? nil : ref } } })
        shut(open.values.filter { container in !gone.isDisjoint(with: enclosing(container.ref)) })
        reconciliation.notifiedWindows.removeAll { _, element in marked[element]?.names.contains(.uiElementDestroyed) == true }
        let candidateWindows: [AXUIElement] = noticed(windowNamingNotifications).filter { element in !reconciliation.notifiedWindows.values.contains(element) }
        let records: IdentifiedArrayOf<WindowRecord> = candidateWindows.isEmpty ? [] : connection.windows()
        let namedResults: [Result<CGWindowID?, WindowServerError>] =
            candidateWindows.isEmpty
            ? []
            : await axWorkers.accessBatch(of: candidateWindows) { target throws(WindowServerError) -> CGWindowID? in
                let role: (answer: AXError, value: AttributeValue?) = target.value(.role)
                let isWindow = try role.answer.answered(role.value, process: target.process)?.text == NSAccessibility.Role.window.rawValue
                return isWindow ? target.drawingWindow(using: records) : nil
            }
        let namedWindows: [(CGWindowID, AXUIElement)] = try zip(candidateWindows, namedResults).map { element, outcome throws(AutomationError) -> (CGWindowID, AXUIElement)? in
            switch outcome {
            case .success(let number?): (number, element)
            case .success(nil): nil
            case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }.compactMap(\.self)
        reconciliation.notifiedWindows.merge(namedWindows) { _, element in element }
        let moved = referenced(movingNotifications)
        let movedFrames: [CGRect?] = try await axWorkers.readAttributes(of: moved.map(\.element), attributes: [.position, .size]).map { outcome throws(AutomationError) -> CGRect? in
            switch outcome {
            case .success(let read): read.values.frame
            case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        zip(moved, movedFrames).compactMap { pair, frame in
            open[pair.ref].flatMap { container in frame.map { frame in InstanceEvent.Change.moved(container: pair.ref, kind: container.kind, frame: frame) } }
        }.forEach(emit)
        shut(referenced([.menuClosed]).compactMap { _, ref in open[ref] }.filter { menu in menu.kind == .menu })
        try await noticed([.menuOpened]).async.forEach { menu async throws(AutomationError) in _ = try await track(menu) }
        referenced([.selectedTextChanged]).compactMap { _, ref in handleStore.controls[ref].map { held in InstanceEvent.Change.selection(control: ref, kind: held.control.kind, evidence: .attribute) }
        }.forEach(emit)
        let changed: [AXUIElement] = marked.filter { (_: AXUIElement, held: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)) -> Bool in
            held.names.contains(.valueChanged) && held.names.isDisjoint(with: invalidatingNotifications)
        }.map(\.key)
        let settledRead = { (result: Result<AccessibilityElement, WindowServerError>) throws(AutomationError) -> AccessibilityElement? in
            switch result {
            case .success(let shown): shown
            case .failure(let failure) where failure.reason == .notOpen || failure.reason.isAbsent || [.illegalArgument, .failure].contains(failure.reason[case: \.accessibility]?.code): nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let changedReads = await readBatch(changed.map { element in (element, Self.valueChangedRequest) })
        let read: [(element: AXUIElement, shown: AccessibilityElement)] = try zip(changed, changedReads).map {
            element, result throws(AutomationError) -> (element: AXUIElement, shown: AccessibilityElement)? in try settledRead(result).map { shown in (element: element, shown: shown) }
        }.compactMap(\.self)
        let (values, scrollers) = read.partitioned { (entry: (element: AXUIElement, shown: AccessibilityElement)) -> Bool in entry.shown.role == .scrollBar }
        reconciliation.scrolled.formUnion(scrollers.compactMap { bar in bar.shown.values[.topLevelUIElement]?.element })
        let restated = values.compactMap { element, shown -> (element: AXUIElement, held: (control: Control, container: Int), index: Int, value: AttributeValue?, characters: Int?)? in
            let held: (control: Control, container: Int)? = reference(of: element).flatMap { ref in handleStore.controls[ref] }.flatMap { held in
                held.control.kind.traits.holdsValueAttribute && held.control.subrole != .secureTextField ? held : nil
            }
            return held.flatMap { held in
                open[held.container]?.controls.firstIndex { control in control.ref == held.control.ref }.map { index in
                    let scrollable = held.control.scroll?.verticalScrollBar != nil || held.control.scroll?.horizontalScrollBar != nil
                    return (
                        element, held, index, shown.visibleValue(scrollable: scrollable).flatMap { value in value.elements.isEmpty ? value : nil },
                        held.control.numberOfCharacters.flatMap { _ in shown.values[.numberOfCharacters]?.index }
                    )
                }
            }
        }
        let updates = restated.filter { entry in entry.value != entry.held.control.value }
        updates.forEach { entry in
            handleStore.controls[entry.held.control.ref]?.control.value = entry.value
            handleStore.controls[entry.held.control.ref]?.control.numberOfCharacters = entry.characters
            open[entry.held.container]?.controls[entry.index].value = entry.value
            open[entry.held.container]?.controls[entry.index].numberOfCharacters = entry.characters
        }
        updates.compactMap { entry in entry.value.map { value in InstanceEvent.Change.value(control: entry.held.control.ref, kind: entry.held.control.kind, value: value) } }.forEach(emit)
        _ = try updates.map(\.held.container).uniqued().compactMap { container in open[container] }.map { container throws(AutomationError) in try observe(container) }
        let settled: Set<AXUIElement> = Set(scrollers.map(\.element) + restated.map(\.element))
        let rewalked: [AXUIElement] = marked.filter { element, held in
            let creation = !held.names.isDisjoint(with: passiveSessionNotifications)
            let read: Bool = !creation && handleStore.table[element].flatMap { id in reconciliation.walked[id] }.map { walked in walked > held.since } == true
            let unknownFocus: Bool = reference(of: element).flatMap(holder) == nil && (held.names.contains(.focusedUIElementChanged) || !held.names.isDisjoint(with: windowSelectionNotifications))
            return !read && (!held.names.isDisjoint(with: invalidatingNotifications) || unknownFocus || (held.names.contains(.valueChanged) && !settled.contains(element)))
        }.map(\.key)
        let selecting: Bool = marked.values.contains { held in !held.names.isDisjoint(with: windowSelectionNotifications) }
        let rereading: Bool = reconciliation.windowsChanged || marked.isEmpty || selecting || !rewalked.isEmpty || marked.values.contains { held in held.names.contains(.focusedUIElementChanged) }
        let left: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] =
            switch rereading {
            case false: [:]
            case true: try await reread(marked, rewalked: rewalked, destroyed: destroyed, settledRead: settledRead)
            }
        let forgotten: [AXUIElement] = Array(destroyed)
        forgotten.forEach { element in handleStore.forget(element) }
        Dictionary(grouping: forgotten) { element in element.process ?? instance.process.pid }.forEach { pid, elements in axWorkers.forget(elements, of: pid) }
        return left
    }

    private func reread(
        _ marked: [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)], rewalked: [AXUIElement], destroyed: Set<AXUIElement>,
        settledRead: (Result<AccessibilityElement, WindowServerError>) throws(AutomationError) -> AccessibilityElement?
    ) async throws(AutomationError) -> [AXUIElement: (names: Set<NSAccessibility.Notification>, since: ContinuousClock.Instant)] {
        let creations = merge(merge(notices(of: .windowCreated), notices(of: .sheetCreated)), merge(notices(of: .drawerCreated), windowAppeared.stream()))
        let app = try await application()
        let focus: AccessibilityElement.ID? = app.values[.focusedUIElement]?.element.flatMap { element in element == focused ? nil : element }
        focused = focus ?? focused
        switch focus.flatMap({ element in handleStore.owners[element] }).flatMap({ control in
            handleStore.controls[control].map { held in InstanceEvent.Change.focused(control: control, kind: held.control.kind) }
        }) {
        case let change?: emit(change)
        case nil: ()
        }
        let windows = Set(self.windows(of: app))
        let known: Set<AccessibilityElement.ID> = Set(open.values.filter { container in container.kind != .menu }.compactMap { container in handleStore.located[container.ref] })
        let vanished = app.values[.windows]?.list != nil && !reconciliation.listedWindows.intersection(known).isSubset(of: windows)
        let (touched, surfacing) = rewalked.partitioned { element in marked[element].map { held in !held.names.isDisjoint(with: passiveSessionNotifications) } == true }
        let placed: [(element: AXUIElement, scope: AccessibilityElement.ID, above: [Int], created: Bool)] = touched.compactMap { element in
            reference(of: element).flatMap(holder).flatMap { ref in handleStore.located[ref].map { scope in (element, scope, Array(enclosing(ref).dropFirst()), false) } }
        }
        let covered: Bool = windows.isSubset(of: placed.map(\.scope))
        let focusing = { (element: AXUIElement) -> Bool in
            marked[element].map { held in held.names.contains(.focusedUIElementChanged) || !held.names.isDisjoint(with: windowSelectionNotifications) } == true
        }
        let unplaced: [AXUIElement] =
            surfacing.filter { element in !destroyed.contains(element) }
            + touched.filter { element in reference(of: element).flatMap(holder) == nil && !destroyed.contains(element) && (!covered || focusing(element)) }
        let unplacedReads = await readBatch(unplaced.map { element in (element, Self.unplacedRequest) })
        let decoded = try zip(unplaced, unplacedReads).map {
            element, result throws(AutomationError) -> (
                element: AXUIElement, shown: AccessibilityElement?, parent: Int?, freshSurface: Bool, within: (ref: Int, scope: AccessibilityElement.ID)?, top: AccessibilityElement.ID?,
                topIsNew: Bool, parentElement: AXUIElement?
            ) in
            let shown: AccessibilityElement? = try settledRead(result)
            let parentID: AccessibilityElement.ID? = shown?.values[.parent]?.element
            let parent: Int? = parentID.flatMap { parent in handleStore.owners[parent] }.flatMap(holder)
            let creation = marked[element].map { held in !held.names.isDisjoint(with: passiveSessionNotifications) } == true
            let isSurface: Bool =
                shown.map { shown in
                    shown.role.map(Self.surfaceRoles.contains) == true || (shown.role == .window && (shown.flag(.modal) == true || shown.subrole.map(Self.dialogSubroles.contains) == true || creation))
                } == true
            let top: AccessibilityElement.ID? = [NSAccessibility.Attribute.topLevelUIElement, .window].firstNonNil { attribute in shown?.values[attribute]?.element }
            let topIsNew: Bool = top.map { top in handleStore.owners[top].flatMap { ref in open[ref] } == nil } ?? false
            let openRef: Int? = shown.flatMap { shown in handleStore.owners[shown.id] }.flatMap(holder)
            let freshSurface: Bool = isSurface && openRef.flatMap { ref in open[ref] } == nil
            let within: (ref: Int, scope: AccessibilityElement.ID)? = parent.flatMap { ref in handleStore.located[ref].map { scope in (ref, scope) } }
            let parentElement: AXUIElement? = !freshSurface && within == nil && !topIsNew ? parentID.flatMap { id in handleStore.handles[id] } : nil
            return (element, shown, parent, freshSurface, within, top, topIsNew, parentElement)
        }
        let climbTargets: [AXUIElement] = decoded.compactMap(\.parentElement)
        let climbed = await axWorkers.accessBatch(of: climbTargets) {
            [table = handleStore.table, owners = handleStore.owners, containers = open, limit = policy.lineageLimit, surfaceRoles = Self.surfaceRoles, dialogSubroles = Self.dialogSubroles] target
                throws(WindowServerError) -> AncestorScope? in
            Swift.sequence(state: (next: Optional(target), seen: Set<AXUIElement>(), steps: limit)) { state -> AncestorScope?? in
                switch (state.next, state.steps > 0) {
                case (let current?, true) where state.seen.insert(current).inserted:
                    state.steps -= 1
                    switch table[current].flatMap({ id in owners[id] }).flatMap({ ref in containers[ref].flatMap { container in container.kind == .menu ? nil : ref } }) {
                    case let ref?:
                        state.next = nil
                        return .some(.open(ref))
                    case nil:
                        let batch = current.attributeBatch([.role, .subrole, .modal, .parent])
                        let values = batch.values
                        let role = values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
                        let subrole = values[.subrole]?.text.map(NSAccessibility.Subrole.init(rawValue:))
                        let isSurface = role.map(surfaceRoles.contains) == true || (role == .window && (values[.modal]?.bool == true || subrole.map(dialogSubroles.contains) == true))
                        let nextParent = values[.parent]?.element.map { id in batch.handles[id.rawValue] }
                        state.next = isSurface || role == .application ? nil : nextParent
                        return isSurface ? .some(.surface(AXElementHandle(current))) : .some(nil)
                    }
                default: return nil
                }
            }.lazy.compactMap(\.self).first { _ in true }
        }
        let climbedMap: [AXUIElement: AncestorScope] = Dictionary(
            zip(climbTargets, climbed).compactMap { element, outcome in outcome[case: \.success].flatMap(\.self).map { scope in (element, scope) } }
        ) { first, _ in first }
        let found: [(element: AXUIElement, scope: AccessibilityElement.ID, above: [Int], created: Bool)] = decoded.compactMap { entry in
            let shown = entry.freshSurface ? entry.shown : nil
            let freshTop = entry.topIsNew ? entry.top : nil
            let ancestor = entry.parentElement.flatMap { parent in climbedMap[parent] }
            return switch (shown, freshTop, entry.within, ancestor, entry.top) {
            case (let shown?, _, _, _, _): (entry.element, shown.id, entry.parent.map(enclosing) ?? [], true)
            case (nil, let top?, _, _, _): (entry.element, top, [], true)
            case (nil, nil, let within?, _, _): (entry.element, within.scope, Array(enclosing(within.ref).dropFirst()), false)
            case (nil, nil, nil, .surface(let surface)?, _): (entry.element, intern(surface.element), [], true)
            case (nil, nil, nil, .open(let ref)?, _): handleStore.located[ref].map { scope in (entry.element, scope, Array(enclosing(ref).dropFirst()), false) }
            case (nil, nil, nil, nil, let top?): (entry.element, top, handleStore.owners[top].flatMap(holder).map { ref in Array(enclosing(ref).dropFirst()) } ?? [], false)
            case (nil, nil, nil, nil, nil): nil
            }
        }
        let units = placed + found
        let scopes: Set<AccessibilityElement.ID> = Set(units.map(\.scope))
        let kept = units.filter { unit in unit.created || !unit.above.contains { ref in handleStore.located[ref].map(scopes.contains) == true } }
        let (rest, created) = kept.partitioned(by: \.created)
        let surfacedScopes: Set<AccessibilityElement.ID> = Set(created.map(\.scope))
        let newWindows: Set<AccessibilityElement.ID> = windows.subtracting(known).subtracting(surfacedScopes)
        let opening: Set<AccessibilityElement.ID> = surfacedScopes.isEmpty ? newWindows : surfacedScopes
        let remaining: Set<AccessibilityElement.ID> = Set(rest.map(\.scope)).subtracting(opening).union(surfacedScopes.isEmpty ? [] : newWindows)
        let deferring: Bool = !opening.isEmpty && !remaining.isEmpty
        let content: Set<AccessibilityElement.ID>? = !deferring && (!remaining.isEmpty || (opening.isEmpty && vanished)) ? remaining : nil
        switch opening.isEmpty {
        case true: ()
        case false: _ = try await merged(try await snapshot(of: app, full: opening))
        }
        let surfaced: Bool = pendingNotifications.withLock { queued in queued.values.contains { held in !held.names.isDisjoint(with: passiveSessionNotifications) } }
        let preempted: Bool =
            switch (content, surfaced) {
            case (nil, _): false
            case (.some, true): true
            case (let scopes?, false):
                try await Task.race(
                    { () async throws(AutomationError) -> Bool in
                        let read = try await self.snapshot(of: app, full: scopes, preferNewSurfaces: true)
                        try await self.requireOpen()
                        _ = try await withTaskCancellationShield { () async throws(AutomationError) in try await self.merged(read) }
                        return read.prioritized
                    }, against: { () async -> Result<Bool, AutomationError>? in await creations.first { _ in true }.map { _ in .success(true) } })
            }
        reconciliation.windowsChanged = (!newWindows.isEmpty && !surfacedScopes.isEmpty) || preempted
        let waiting: Set<AXUIElement> = deferring || preempted ? Set(rest.map(\.element)) : []
        return marked.filter { element, _ in waiting.contains(element) }
    }

    func invalidate(window number: CGWindowID?) {
        switch number.flatMap({ number in open.values.first { container in container.window == number } }).flatMap({ container in handleStore.located[container.ref] }) {
        case let element?: reconciliation.scrolled.insert(element)
        case nil: ()
        }
    }

    // --- [ACTIVATION]

    func activate(_ consent: ForegroundConsent, clock: some Clock<Duration>) async throws(AutomationError) -> ActivationState {
        try requireOpen()
        let pid = instance.process.pid
        try await foregroundGrant.permit(pid, consent)
        let isFront: () throws(AutomationError) -> Bool = { try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.frontProcess) == pid }
        let alreadyFront = try isFront()
        switch alreadyFront && !instance.isHidden ? ActivationState.foreground : nil {
        case let ready?:
            _ = await update(reconciling: false)
            return ready
        case nil:
            activation.active = alreadyFront
            let activations = messages()
            let frontChanges = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try connection.notifications(for: [.frontmostApplicationChanged]) }
            let hidden = instance.isHidden
            switch hidden && !instance.application.unhide() ? AutomationError(.refused) : nil {
            case let refusal?: throw refusal
            case nil: ()
            }
            _ = hidden ? await Task.withDeadline(clock.now.advanced(by: policy.messagingTimeout), clock: clock) { [instance] in await instance.wait(for: \.isHidden, equals: false) } : nil
            refresh()
            let frontWindow = InstanceState.Window.front(among: windows(blocking: false), in: connection)
            let fronted: Result<Void, WindowServerError>? = (serial ?? ProcessSerial.of(pid)).map { target in Result { () throws(WindowServerError) in try target.bringForward(showing: frontWindow) } }
            switch fronted {
            case .success?: ()
            case .failure(let error)? where error.reason != .absent && error.reason[case: \.windowServer]?.code != .notImplemented: throw AutomationError(error)
            case nil, .failure?: try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(ApplicationError) in try await instance.activate(unhide: false) }
            }
            updates.continuation.yield()
            let awaited: ActivationState? =
                switch try isFront() ? ActivationState.foreground : nil {
                case let ready?: ready
                case nil:
                    try await Task.race(
                        { () async throws(AutomationError) -> ActivationState? in
                            try await self.next({ change in change[case: \.frontmost] == true ? ActivationState.foreground : nil }, in: activations, clock: clock)
                        },
                        against: { () async -> Result<ActivationState?, AutomationError>? in
                            var arrivals = frontChanges.filter { event in event == .frontmostApplicationChanged(pid: pid) }.makeAsyncIterator()
                            return switch await Result(catching: { () async throws(WindowServerError) -> WindowServerEvent? in try await arrivals.next(isolation: #isolation) }) {
                            case .success(.some): .success(.foreground)
                            case .success(nil), .failure: nil
                            }
                        })
                }
            let result: ActivationState =
                switch awaited {
                case let ready?: ready
                case nil:
                    switch try isFront() ? ActivationState.foreground : nil {
                    case let ready?: ready
                    case nil: throw AutomationError(.unanswered)
                    }
                }
            _ = await update(reconciling: false)
            return result
        }
    }

    func reveal() -> Bool? {
        let hidden: Bool = instance.isHidden
        revealing = revealing || hidden
        return hidden ? instance.application.unhide() : nil
    }

    // --- [EXECUTION]

    func press(_ element: AXUIElement, action: NSAccessibility.Action) async throws(AutomationError) -> AXError {
        let worker = try worker(for: element)
        let asked = ContinuousClock.now
        let outcome = await Result { () async throws(WindowServerError) in try await worker.access(element) { target in target.performAction(action) } }
        switch (element.process == instance.process.pid, outcome) {
        case (true, .success(.success)): recordAccessibilityReply(true, asked: asked)
        case (true, .success(.cannotComplete)): recordAccessibilityReply(false, asked: asked)
        case (_, _): ()
        }
        return try outcome.mapError(AutomationError.init).get()
    }

    func step<Value: Sendable>(_ body: @concurrent @Sendable () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        try requireOpen()
        steps += 1
        reconciliation.stepWindows = []
        await register()
        updates.continuation.yield()
        let result = await Self.$stepping.withValue(true) { await Result(catching: body) }
        steps -= 1
        switch closed ? nil : mode {
        case let active?: await watch(active)
        case nil: ()
        }
        stepped.yield(())
        return try result.get()
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @escaping @Sendable (AXUIElement?) throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        let element: AXUIElement? =
            switch ref {
            case let ref?: try await resolve(ref)
            case nil: nil
            }
        let root = element ?? applicationElement
        let worker = try worker(for: root)
        let outcome = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) -> Result<Value, AutomationError> in
            try await worker.access(root) { target in Result { () throws(AutomationError) in try body(ref == nil ? nil : target) } }
        }
        return try outcome.get()
    }

    @concurrent public nonisolated func scriptingDictionary() async throws(AutomationError) -> ScriptingDictionary {
        try await dictionaries.dictionary(of: AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in try instance.installation })
    }

    @concurrent public nonisolated func execute(
        _ query: ScriptingDictionary.Command.Query = .script, arguments: [String: AppleEventValue] = [:], within deadline: Duration? = nil
    ) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?) {
        let pid = instance.process.pid
        let dictionary = try await scriptingDictionary()
        let lift = { (failures: AggregateError<ApplicationError>) in
            AutomationError(failures.remaining.isEmpty ? .event(failures.first) : .attempts(failures.errors.map { error in AutomationError(.event(error)) }))
        }
        let command = try dictionary.command(query, taking: Set(arguments.keys)).mapError(lift).get()
        let status = { [instance] (prompting: Bool) async -> Result<Permission.Status, ApplicationError> in
            await Result { () async throws(ApplicationError) in try await instance.automationStatus(eventClass: command.eventClass, eventID: command.eventID, prompting: prompting) }
        }
        switch await status(false) {
        case .success(.notDetermined):
            await emit(.consenting(granted: nil))
            await emit(.consenting(granted: status(true) == .success(.granted)))
        case .success(.granted), .success(.denied), .success(.restricted), .failure: ()
        }
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }) { () async throws(AggregateError<ApplicationError>) in
                try await dictionary.send(command, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid), within: deadline)
            }
        }
        let reply = hold.value.mapError(lift)
        return (try reply.get(), written.mapError { error in AutomationError(.file(error)) }, hold.released)
    }

    // --- [DOCUMENTS]

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { url in (window, url) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) { openCommandDocuments.append(contentsOf: documents) }

    var documentFiles: [URL] { openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL) }
}
