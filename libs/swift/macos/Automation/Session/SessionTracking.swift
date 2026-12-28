internal import AccessibilityControl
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
internal import Keyboard
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    static var front: Self? {
        get async throws(AutomationError) {
            let pid = try AutomationError.catching { try ProcessSerial.frontProcess() }
            return try await AutomationError.catching { try await all { application in application.processIdentifier == pid }.first }
        }
    }
}

extension ElementSnapshot<ElementID> {
    fileprivate func restating(_ held: Control, showing projection: Control?) -> Control? {
        switch (canDisclose, projection) {
        case (false, _):
            var current = held.replacingContent()
            current.subrole = subrole ?? held.subrole
            return current
        case (true, let shown?) where shown.ref == held.ref && shown.role == held.role && shown.kind == held.kind:
            var current = held
            current.subrole = shown.subrole
            (current.interaction.value, current.interaction.valueDescription, current.interaction.composing) = (shown.value, shown.valueDescription, shown.composing)
            current.presentation.label = shown.label
            current.text = shown.text
            return current
        case (true, _) where role == held.role && subrole == held.subrole && held.kind.traits.holdsValueAttribute: break
        default: return nil
        }
        let count: Int? =
            switch held.kind {
            case .text: values[.numberOfCharacters]?.index
            default: nil
            }
        let scrollable = held.scroll?.verticalScrollBar != nil || held.scroll?.horizontalScrollBar != nil
        let value: AttributeValue<Int>? =
            switch visibleValue(scrollable: scrollable) {
            case let value? where value.references.isEmpty: value.resolving { _ in nil }
            default: nil
            }
        return held.replacingContent(with: value, characters: count)
    }
}

extension ApplicationSession {
    private enum AncestorScope: Sendable {
        case open(Int)
        case surface(AXUIElement)
    }

    private static let surfaceRoles: Set<NSAccessibility.Role> = [.sheet, .drawer, .popover]
    private static let dialogSubroles: Set<NSAccessibility.Subrole> = [.dialog, .systemDialog, .applicationDialog, .applicationAlertDialog]
    private static let unplacedRequest = ElementSnapshotRequest(attributes: [.role, .subrole, .parent, .topLevelUIElement, .window, .modal])
    static let contentRequest = ElementSnapshotRequest(
        attributes: [.role, .topLevelUIElement, .value, .visibleCharacterRange, .numberOfCharacters], retryingOmissions: true, excludingProtectedContent: true)

    // --- [EVENTS]

    func eventReports() async throws(AutomationError) -> AsyncStream<EventReceipt>? {
        await register()
        return switch observer {
        case .success(let registered)? where registered.receives(.eventProcessed): eventReceipts.stream()
        case .failure(let failure)?: throw failure
        default: nil
        }
    }

    nonisolated func next<Matched: Sendable>(
        _ match: @escaping @Sendable (Message) async -> Matched?, in stream: some AsyncSequence<Message, Never> & Sendable, clock: some Clock<Duration>, within timeout: Duration? = nil
    ) async throws(AutomationError) -> Matched? {
        let exited = AutomationError.system(.noSuchProcess)
        let matched = try await Task.withDeadline(in: timeout ?? policy.messagingTimeout, clock: clock) { () async throws(AutomationError) -> Matched? in
            let fresh = stream.reductions((newest: Int.min, message: Message?.none)) { (held: (newest: Int, message: Message?), message: Message) -> (newest: Int, message: Message?) in
                switch message.event?.sequence {
                case let replayed? where replayed <= held.newest: (held.newest, nil)
                case let sequence?: (sequence, message)
                case nil: (held.newest, message)
                }
            }
            let verdicts = fresh.compactMap { (held: (newest: Int, message: Message?)) async -> Result<Matched, AutomationError>? in
                switch held.message {
                case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                case .state(.exited): .failure(exited)
                case let message?: await match(message).map { matched in .success(matched) }
                case nil: nil
                }
            }
            return try await verdicts.first { _ in true }?.get()
        }
        try AutomationError.checkCancellation()
        return matched.flatMap(\.self)
    }

    func evidence(of message: Message, target: ActionTarget) -> ActionStep.StepOutcome.Evidence? {
        let (placed, bindings) = target.placed
        let windowed = { (number: CGWindowID?) -> Bool in
            target.window.map { expected in number == expected || self.reconciliation.rows.first { row in row.number == number }?.parent == expected } ?? true
        }
        let inside = { (container: Int) -> Bool in self.enclosing(container).contains { ancestor in windowed(self.open[ancestor]?.window ?? placed[ancestor].flatMap(\.self)) } }
        let owned = { (control: Int) -> Bool in self.elementReferences.controls[control].map { held in inside(held.container) } == true }
        let expected: Int? =
            switch number(of: target.control) {
            case let ref? where bindings[ref] == nil || bindings[ref] == elementReferences.located[ref]: ref
            default: nil
            }
        let aimed = { (control: Int) -> Bool in
            expected.map { expected in
                expected == control || self.elementReferences.optionOwners[expected]?.control == control || self.elementReferences.controls[expected]?.control.parent == control
                    || self.elementReferences.located[expected].map { id in self.elementReferences.located[control] == id } == true
            } ?? (target.control == nil && owned(control))
        }
        let placedWindows = Set(placed.values.compactMap(\.self))
        let surfaced = { (container: Int, kind: Container.Kind) -> Bool in
            switch (kind, target.control) {
            case (.menu, .some): self.openedBy[container]?.control.ref == expected && expected != nil
            case (_, _): !placed.keys.contains(container) || inside(container)
            }
        }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in
            switch (kind, target.control) {
            case (.menu, .some): self.openedBy[container].map { opener in opener.control.ref == expected } == true
            case (_, _): inside(container) || placed.keys.contains(container) || target.container == container
            }
        }
        return switch message {
        case .event(let event):
            switch event.change {
            case .value(let control, _, _) where aimed(control): .init(ref: control, change: .value)
            case .selection(let control, _, _) where aimed(control): .init(ref: control, change: .selection)
            case .focused(let control, _) where aimed(control): .init(ref: control, change: .focused)
            case .opened(let container, let kind, _, _, _) where surfaced(container, kind), .prompting(let container, let kind, _, _, _, _, _, _, _, _) where surfaced(container, kind):
                .init(ref: container, change: .opened)
            case .closed(let container, let kind, _, _) where shown(container, kind): .init(ref: container, change: .closed)
            case .started, .opened, .closed, .prompting, .consenting, .focused, .value, .selection, .hidden, .status, .announced, .reported, .sampled, .exited: nil
            }
        case .signal(let signal):
            switch signal {
            case .value(let control) where aimed(control): .init(ref: control, change: .value)
            case .retitled(let control) where aimed(control): .init(ref: control, change: .title)
            case .expanded(let control) where aimed(control): .init(ref: control, change: .expanded)
            case .moved(let container, let kind) where target.control == nil && shown(container, kind): .init(ref: container, change: .window)
            case .surfaced(let window) where !placedWindows.contains(window) || (target.control == nil && windowed(window)): .init(ref: nil, change: .window)
            case .vanished(let window) where target.control == nil && windowed(window): .init(ref: nil, change: .window)
            case .value, .retitled, .expanded, .moved, .surfaced, .vanished, .frontmost: nil
            }
        case .state, .observation, .failure: nil
        }
    }

    // --- [CONTAINERS]

    func requireReachable(control: ElementReference?, window: CGWindowID?, point: CGPoint? = nil) throws(AutomationError) {
        let owner = owner(of: control)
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
        case let modal?: throw .covered(by: modal.title ?? modal.kind.rawValue)
        case nil: ()
        }
    }

    func isUnopenedMenuItem(_ control: ElementReference) -> Bool {
        number(of: control).flatMap { ref in elementReferences.controls[ref] }.map { held in held.control.role == .menuItem && open[held.container]?.closed == true } == true
    }

    var hasPromptingContainer: Bool { open.values.contains { container in container.prompting && !container.closed } }

    func container(of control: ElementReference?) -> Int? { number(of: control).flatMap { ref in elementReferences.controls[ref]?.container ?? elementReferences.optionOwners[ref]?.container } }

    private func owner(of control: ElementReference?) -> Int? { container(of: control) ?? number(of: control).flatMap(holder) }

    func modalWindow(for control: ElementReference?) -> CGWindowID? {
        owner(of: control).flatMap { ref in
            enclosing(ref).lazy.compactMap { ancestor in self.open[ancestor].flatMap { candidate in candidate.modal && !candidate.closed ? candidate.window : nil } }.first
        }
    }

    func menuItem(matching chord: KeyChord) async throws(AutomationError) -> Int? {
        let find: () -> Int? = {
            let matches = self.elementReferences.controls.values.filter { held in
                switch (held.control.role, held.control.shortcut.map { shortcut in (shortcut.modifiers == chord.modifiers, shortcut.key) }) {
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
            let handles = unread.compactMap { opener in elementReferences.element(opener.ref).map { element in (opener: opener, element: element) } }
            let menus = try await menus(of: handles.map(\.element))
            let found: [(menu: AXUIElement, opener: Control?)] = zip(handles, menus).compactMap { pair, menu in menu.map { (menu: $0, opener: pair.opener) } }
            _ = try await track(found)
            return find()
        }
    }

    func placements() -> (windows: OrderedDictionary<Int, CGWindowID?>, elements: [Int: ElementID]) { (open.mapValues(\.window), elementReferences.located) }

    func pictured(_ control: ElementReference?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = number(of: control).flatMap { ref in elementReferences.controls[ref] }
        let drawn: Int? = held.flatMap { held in (open[held.container] ?? open[held.control.ref]).flatMap { reached in reached.kind == .menu || reached.opaque ? held.container : nil } }
        return drawn ?? window.flatMap { window in open.values.first { container in container.opaque && container.window == window } }?.ref ?? held?.control.ref
    }

    private func enclosing(_ ref: Int) -> [Int] { Array(Swift.sequence(first: ref) { held in self.open[held]?.parent.flatMap { parent in parent == held ? nil : parent } }.prefix(open.count + 1)) }

    private func holder(_ ref: Int) -> Int? { (open[ref] ?? bars[ref])?.ref ?? elementReferences.controls[ref]?.container }

    // --- [REFERENCES]

    func intern(_ element: AXUIElement) -> ElementID { elementReferences.intern(element) }

    func intern(_ element: Element) -> ElementID { elementReferences.intern(element) }

    func intern(_ locator: Locator) -> Int { elementReferences.intern(locator) }

    func intern(_ locators: [Locator]) -> [Int] {
        defer { saveLocators() }
        return locators.map { locator in intern(locator.stored) }
    }

    func saveLocators() { do throws(AutomationError) { try elementReferences.save() } catch { send(.failure(error)) } }

    var pasteboardReference: Int? { elementReferences.locators.firstIndex(of: Pasteboard.locator(of: .general).stored) }

    func number(of reference: ElementReference?) -> Int? {
        switch reference {
        case .control(let ref): ref
        case .bound(let slot): (try? element(.bound(slot))).flatMap { element in self.reference(of: element) }
        case nil: nil
        }
    }

    func reference(of element: AXUIElement) -> Int? {
        switch elementReferences.identities[element] {
        case let id?: elementReferences.referencesByElement()[id]
        case nil: nil
        }
    }

    func root(of locator: Locator, in locations: [Int: ElementID]? = nil) -> ElementID? {
        let root = Locator(steps: Array(locator.steps.prefix(1)))
        return elementReferences.locators.firstIndex(of: root).flatMap { (locations ?? elementReferences.located)[$0] }
    }

    func locate(_ tree: InterfaceTree, replacing scopes: Set<Int>? = nil) {
        elementReferences.place(tree, replacing: scopes)
        saveLocators()
        pruneHandles()
    }

    func pruneHandles() {
        let identities = elementReferences.identities
        switch (reconciliation.interfaceReads, steps, identities.count) {
        case (0, 0, let count) where count > policy.handleLimit:
            let roots = ([applicationElement] + reconciliation.notifiedWindows.values).compactMap { element in identities[element] }
            let live = Set(elementReferences.located.values).union(elementReferences.liveHandleIDs).union(roots)
            elementReferences.discard(identities.filter { _, id in !live.contains(id) }.keys)
            reconciliation.walked = reconciliation.walked.filter { id, _ in live.contains(id) }
            reconciliation.invalidated.formIntersection(live)
        default: ()
        }
    }

    // --- [RECONCILIATION]

    var absorbed: Bool { reconciling == 0 && !reconciliation.windowsChanged && reconciliation.deferredNotifications.isEmpty && pendingNotifications.withLock { $0?.marks.isEmpty != false } }

    func quiescence() -> AsyncStream<Bool> { absorbing.stream(initial: [absorbed]) }

    func hasCurrentElements(since asked: ContinuousClock.Instant) -> Bool {
        elementReferences.retiredAt.map { $0 >= asked } != true
            && !pendingNotifications.withLock { pending in pending?.marks.values.contains { $0.since >= asked && $0.names.contains(.uiElementDestroyed) } == true }
    }

    func retireElements(_ elements: some Collection<AXUIElement>) {
        switch elements.isEmpty {
        case true: ()
        case false:
            let (ids, removed, owners) = elementReferences.retire(elements)
            reconciliation.invalidated.formUnion(owners.compactMap { ref in (open[ref] ?? bars[ref]).flatMap { root(of: $0.locator) } })
            reconciliation.invalidated.subtract(ids)
            ids.forEach { reconciliation.walked[$0] = nil }
            shut(open.values.filter { !removed.isEmpty && !removed.isDisjoint(with: enclosing($0.ref)) })
            owners.forEach { ref in
                sent[ref] = nil
                open[ref]?.controls.removeAll { removed.contains($0.ref) }
                bars[ref]?.controls.removeAll { removed.contains($0.ref) }
            }
            secured = secured.filter { !removed.contains($0.value.ref) }
            removed.forEach { ref in bars[ref] = nil }
            accessibility.forget(elements)
        }
    }

    func collectNotifications() {
        let pending = pendingNotifications.withLock { buffer in
            let next = buffer.map { _ in NotificationBuffer() }
            return exchange(&buffer, with: next)
        }
        pending?.announcements.forEach(emit)
        let arrived: [(element: AXUIElement, mark: NotificationSummary)] = pending?.marks.map { ($0.key.element, $0.value) } ?? []
        let destroyed = Set(arrived.filter { $0.mark.names.contains(.uiElementDestroyed) }.map(\.element))
        let affected: [(ref: Int, mark: NotificationSummary, destroyed: Bool)] = arrived.compactMap { element, mark in
            reference(of: element).map { ref in (ref, mark, mark.names.contains(.uiElementDestroyed)) }
        }
        let closing = Set(affected.filter { $0.destroyed || (open[$0.ref]?.kind == .menu && $0.mark.names.contains(.menuClosed)) }.map(\.ref)).union(
            open.keys.filter { ref in elementReferences.located[ref].flatMap { elementReferences.handles[$0] }.map(destroyed.contains) == true })
        let parents: [(AXUIElement, NotificationSummary)] = affected.filter(\.destroyed).compactMap { entry in
            let parent =
                switch holder(entry.ref) {
                case let ref? where closing.contains(ref): open[ref]?.parent
                case let ref: ref
                }
            return parent.flatMap { ref in elementReferences.element(ref) }.map { element in (element, NotificationSummary(names: [.layoutChanged], since: entry.mark.since)) }
        }
        reconciliation.deferredNotifications.merge(arrived + parents) { earlier, later in earlier.followed(by: later) }
        destroyed.forEach { element in reconciliation.deferredNotifications[element] = nil }
        reconciliation.notifiedWindows.removeAll { _, element in destroyed.contains(element) }
        arrangement.elements.filter { _, element in destroyed.contains(element) }.keys.forEach { arrangement.remove($0) }
        retireElements(destroyed)
        shut(open.values.filter { container in !closing.isEmpty && !closing.isDisjoint(with: enclosing(container.ref)) })
        affected.filter { !$0.destroyed }.forEach { entry in
            switch open[entry.ref] {
            case let held? where entry.mark.includes(anyOf: movingNotifications): send(.signal(.moved(container: entry.ref, kind: held.kind)))
            default: ()
            }
            switch elementReferences.controls[entry.ref] {
            case let held? where entry.mark.names.contains(.selectedTextChanged): emit(.selection(control: entry.ref, kind: held.control.kind, evidence: .attribute))
            default: ()
            }
        }
        let changed = windowNamingNotifications.union(passiveSessionNotifications).union([.uiElementDestroyed])
        switch arrived.first(where: { $0.mark.includes(anyOf: changed) }) {
        case .some: windowUpdates.continuation.yield()
        case nil: ()
        }
    }

    func reconcile(_ marked: [AXUIElement: NotificationSummary]) async throws(AutomationError) -> [AXUIElement: NotificationSummary] {
        reconciliation.interfaceReads += 1
        defer {
            reconciliation.interfaceReads -= 1
            pruneHandles()
        }
        let noticed = { (names: Set<NSAccessibility.Notification>) in marked.filter { _, held in held.includes(anyOf: names) }.keys }
        let candidateWindows: [AXUIElement] = noticed(windowNamingNotifications).filter { element in !reconciliation.notifiedWindows.values.contains(element) }
        let selection: WindowSelection =
            switch candidateWindows.first {
            case .some: .all
            case nil: .ids([])
            }
        let records = try AutomationError.catching { try connection.windows(selection) }
        let namedResults: [Result<CGWindowID?, AccessibilityError>] = await accessibility.access(candidateWindows) { target throws(AccessibilityError) -> CGWindowID? in
            switch try target.value(.role)?.text {
            case let role? where role == NSAccessibility.Role.window.rawValue: target.drawingWindow(using: records)
            default: nil
            }
        }
        let namedWindows: [(CGWindowID, AXUIElement)] = try zip(candidateWindows, namedResults).map { element, outcome throws(AutomationError) -> (CGWindowID, AXUIElement)? in
            let number = try outcome.available(as: AutomationError.init).flatMap(\.self)
            return number.map { number in (number, element) }
        }.compactMap(\.self)
        reconciliation.notifiedWindows.merge(namedWindows) { _, element in element }
        _ = try await track(noticed([.menuOpened]).map { (menu: $0, opener: nil) })
        let content: Set<NSAccessibility.Notification> = [.valueChanged, .selectedTextChanged]
        let changed = marked.filter { _, held in held.includes(anyOf: content) && !held.names.contains(.uiElementDestroyed) }.map(\.key)
        let asked = ContinuousClock.now
        let generation = sequence
        let changedReads = await readBatch(changed.map { element in (element, Self.contentRequest) })
        try requireOpen()
        switch hasCurrentContent(changed, since: asked, at: generation) {
        case false where !changed.isEmpty: return marked
        default: ()
        }
        let (live, invalid) = zip(changed, changedReads).partitioned { _, result in result[case: \.failure]?.cause == .notOpen || result[case: \.success]?.invalidated == true }
        let retired = invalid.map(\.0)
        retireElements(retired)
        let read: [(element: AXUIElement, shown: ElementSnapshot<ElementID>)] = try live.map { element, result throws(AutomationError) -> (element: AXUIElement, shown: ElementSnapshot<ElementID>)? in
            try result.available(as: AutomationError.init).map { shown in (element, shown) }
        }.compactMap(\.self)
        let (values, scrollers) = read.partitioned { (entry: (element: AXUIElement, shown: ElementSnapshot<ElementID>)) -> Bool in entry.shown.role == .scrollBar }
        reconciliation.invalidated.formUnion(scrollers.compactMap { bar in bar.shown.values[.topLevelUIElement]?.element })
        let restated = try restate(values.map(\.shown))
        let settled = Set(retired + scrollers.map(\.element) + values.filter { restated.contains($0.shown.id) }.map(\.element))
        let rewalked: [AXUIElement] = marked.filter { element, held in
            let creation = held.includes(anyOf: passiveSessionNotifications)
            let read: Bool = !creation && elementReferences.identities[element].flatMap { id in reconciliation.walked[id] }.map { walked in walked > held.since } == true
            let unknownFocus: Bool = reference(of: element).flatMap(holder) == nil && (held.names.contains(.focusedUIElementChanged) || held.includes(anyOf: windowSelectionNotifications))
            return (!read && (held.includes(anyOf: tracking.invalidatingNotifications) || unknownFocus)) || (held.includes(anyOf: content) && !settled.contains(element))
        }.map(\.key)
        let selecting: Bool = marked.values.contains { held in held.includes(anyOf: windowSelectionNotifications) }
        let rereading: Bool = reconciliation.windowsChanged || marked.isEmpty || selecting || !rewalked.isEmpty || marked.values.contains { held in held.names.contains(.focusedUIElementChanged) }
        return switch rereading {
        case false: [:]
        case true: try await reread(marked, rewalked: rewalked)
        }
    }

    func hasCurrentContent(_ elements: [AXUIElement], since asked: ContinuousClock.Instant, at generation: Int) -> Bool {
        let deferred = reconciliation.deferredNotifications
        return generation == sequence && hasCurrentElements(since: asked)
            && !pendingNotifications.withLock { pending in elements.contains { element in (pending?.marks[AXElementHandle(element)] ?? deferred[element]).map { $0.since >= asked } == true } }
    }

    func restate(_ values: [ElementSnapshot<ElementID>], showing projection: Control? = nil) throws(AutomationError) -> Set<ElementID> {
        switch values {
        case []: return []
        default: break
        }
        let samples: [ElementID: ElementSnapshot<ElementID>] = values.keyed(by: \.id) { _, first, _ in first }
        let restated = elementReferences.located.compactMap { ref, id -> (sample: ElementSnapshot<ElementID>, container: Int, prior: Control, current: Control)? in
            switch (samples[id], elementReferences.controls[ref]) {
            case (let sample?, let held?): sample.restating(held.control, showing: projection).map { (sample, held.container, held.control, $0) }
            default: nil
            }
        }
        let updates = restated.filter { $0.prior != $0.current }
        let replacements: [Int: Control] = updates.map(\.current).keyed(by: \.ref)
        let refreshed = updates.map(\.container).uniqued().compactMap { ref -> Container? in
            switch open[ref] ?? bars[ref] {
            case var held? where held.controls.contains(where: { replacements[$0.ref] != nil }):
                held.controls = held.controls.map { replacements[$0.ref] ?? $0 }
                return held
            default: return nil
            }
        }
        replacements.forEach { ref, current in elementReferences.controls[ref]?.control = current }
        refreshed.forEach { container in
            open[container.ref]?.controls = container.controls
            bars[container.ref]?.controls = container.controls
        }
        updates.forEach { change in
            let (prior, current) = (change.prior, change.current)
            let cleared = prior.value != nil && change.sample.observations.contains { $0.name == .value && $0.observation == .refused(.noValue) }
            let counted = prior.numberOfCharacters != nil && current.numberOfCharacters != nil && prior.numberOfCharacters != current.numberOfCharacters
            switch (change.sample.canDisclose, current.value) {
            case (true, let value?) where value != prior.value: emit(.value(control: current.ref, kind: current.kind, value: value))
            case (true, _) where cleared || counted:
                sequence += 1
                send(.signal(.value(control: current.ref)))
            default: sequence += 1
            }
        }
        let changed = Set(updates.filter { $0.prior.value != $0.current.value }.map(\.container))
        let descendants = open.values.filter { !changed.isEmpty && !changed.isDisjoint(with: enclosing($0.ref).dropFirst()) }
        let roots = updates.compactMap { root(of: $0.current.locator) }
        reconciliation.invalidated.formUnion(roots)
        try AutomationError.catching { try (refreshed + descendants).uniqued(on: \.ref).forEach(observe) }
        return Set(restated.map(\.sample.id))
    }

    private func reread(_ marked: [AXUIElement: NotificationSummary], rewalked: [AXUIElement]) async throws(AutomationError) -> [AXUIElement: NotificationSummary] {
        let creations = merge(merge(notices(of: .windowCreated), notices(of: .sheetCreated)), merge(notices(of: .drawerCreated), windowAppeared.stream()))
        let app = try await application()
        let focus: ElementID? =
            switch app.element.observations.first(where: { $0.name == .focusedUIElement })?.observation {
            case .value(.element(let id))?: id
            case .refused(.noValue)?: nil
            default: focused
            }
        let previous = exchange(&focused, with: focus)
        let focusedOwners = elementReferences.referencesByElement()
        switch focus.flatMap({ focusedOwners[$0] }).flatMap({ elementReferences.controls[$0] }) {
        case let held? where focus != previous: emit(.focused(control: held.control.ref, kind: held.control.kind))
        default: ()
        }
        let windows = Set(self.windows(of: app.element))
        let known: Set<ElementID> = Set(open.values.filter { container in container.kind != .menu }.compactMap { container in elementReferences.located[container.ref] })
        let vanished = listedWindows(in: app, including: windows).map { listed in !reconciliation.listedWindows.intersection(known).isSubset(of: listed.ids) } == true
        let (touched, surfacing) = rewalked.partitioned { element in marked[element].map { held in held.includes(anyOf: passiveSessionNotifications) } == true }
        let placed: [(element: AXUIElement, scope: ElementID, above: [Int], created: Bool)] = touched.compactMap { element in
            reference(of: element).flatMap(holder).flatMap { ref in elementReferences.located[ref].map { scope in (element, scope, Array(enclosing(ref).dropFirst()), false) } }
        }
        let covered: Bool = windows.isSubset(of: placed.map(\.scope))
        let focusing = { (element: AXUIElement) -> Bool in marked[element].map { held in held.names.contains(.focusedUIElementChanged) || held.includes(anyOf: windowSelectionNotifications) } == true }
        let unplaced: [AXUIElement] = surfacing + touched.filter { element in reference(of: element).flatMap(holder) == nil && (!covered || focusing(element)) }
        let unplacedReads = await readBatch(unplaced.map { element in (element, Self.unplacedRequest) })
        let (locations, handles) = (elementReferences.located, elementReferences.handles)
        let owners = elementReferences.referencesByElement()
        let decoded = try zip(unplaced, unplacedReads).map {
            element, result throws(AutomationError) -> (
                element: AXUIElement, shown: ElementSnapshot<ElementID>?, parent: Int?, freshSurface: Bool, within: (ref: Int, scope: ElementID)?, top: ElementID?, topIsNew: Bool,
                parentElement: AXUIElement?
            ) in
            let shown = try result.available(as: AutomationError.init)
            let parentID: ElementID? = shown?.values[.parent]?.element
            let parent = parentID.flatMap { owners[$0] }.flatMap(holder)
            let creation = marked[element].map { held in held.includes(anyOf: passiveSessionNotifications) } == true
            let isSurface: Bool =
                shown.map { shown in
                    shown.role.map(Self.surfaceRoles.contains) == true || (shown.role == .window && (shown.flag(.modal) == true || shown.subrole.map(Self.dialogSubroles.contains) == true || creation))
                } == true
            let top: ElementID? = [NSAccessibility.Attribute.topLevelUIElement, .window].firstNonNil { attribute in shown?.values[attribute]?.element }
            let topIsNew = top.map { id in owners[id].flatMap { open[$0] } == nil } ?? false
            let openRef = shown.flatMap { owners[$0.id] }.flatMap(holder)
            let freshSurface: Bool = isSurface && openRef.flatMap { ref in open[ref] } == nil
            let within: (ref: Int, scope: ElementID)? = parent.flatMap { ref in locations[ref].map { scope in (ref, scope) } }
            let parentElement: AXUIElement? =
                switch (parentID, within, freshSurface, topIsNew) {
                case (let id?, nil, false, false): handles[id]
                default: nil
                }
            return (element, shown, parent, freshSurface, within, top, topIsNew, parentElement)
        }
        let climbTargets = Array(decoded.compactMap(\.parentElement).uniqued())
        let climbed = await accessibility.access(climbTargets) {
            [table = elementReferences.identities, containers = open, limit = policy.lineageLimit, surfaceRoles = Self.surfaceRoles, dialogSubroles = Self.dialogSubroles] target
                throws(AccessibilityError) -> AncestorScope? in
            let ancestor = target.ancestry(reading: [.role, .subrole, .modal], limit: limit).lazy.map { reply in
                reply.map { current, read -> (scope: AncestorScope?, reachedRoot: Bool) in
                    let container = table[current].flatMap { owners[$0] }.flatMap { containers[$0] }
                    let role = read.values.role
                    let isSurface = role.map(surfaceRoles.contains) == true || (role == .window && (read.values[.modal]?.flag == true || read.values.subrole.map(dialogSubroles.contains) == true))
                    let scope: AncestorScope? =
                        switch (container, isSurface) {
                        case (let container?, _) where container.kind != .menu: .open(container.ref)
                        case (_, true): .surface(current)
                        default: nil
                        }
                    return (scope, role == .application)
                }
            }.first { reply in
                switch reply {
                case .success((nil, false)): false
                default: true
                }
            }
            return try ancestor?.get().scope
        }
        let ancestors = try zip(climbTargets, climbed).map { element, outcome throws(AutomationError) -> (AXUIElement, AncestorScope)? in
            let scope = try outcome.available(as: AutomationError.init).flatMap(\.self)
            return scope.map { scope in (element, scope) }
        }
        let climbedMap = Dictionary(uniqueKeysWithValues: ancestors.compactMap { $0 })
        let current = elementReferences.referencesByElement()
        let found: [(element: AXUIElement, scope: ElementID, above: [Int], created: Bool)] = decoded.compactMap { entry in
            let ancestor = entry.parentElement.flatMap { parent in climbedMap[parent] }
            return switch (entry.shown, entry.top, entry.within, ancestor) {
            case (let shown?, _, _, _) where entry.freshSurface: (entry.element, shown.id, entry.parent.map(enclosing) ?? [], true)
            case (_, let top?, _, _) where entry.topIsNew: (entry.element, top, [], true)
            case (_, _, let within?, _): (entry.element, within.scope, Array(enclosing(within.ref).dropFirst()), false)
            case (_, _, nil, .surface(let surface)?): (entry.element, intern(surface), [], true)
            case (_, _, nil, .open(let ref)?): elementReferences.located[ref].map { scope in (entry.element, scope, Array(enclosing(ref).dropFirst()), false) }
            case (_, let top?, nil, nil): (entry.element, top, current[top].flatMap(holder).map { ref in Array(enclosing(ref).dropFirst()) } ?? [], false)
            case (_, nil, nil, nil): nil
            }
        }
        let units = placed + found
        let scopes: Set<ElementID> = Set(units.map(\.scope))
        let kept = units.filter { unit in unit.created || !unit.above.contains { ref in elementReferences.located[ref].map(scopes.contains) == true } }
        let (rest, created) = kept.partitioned(by: \.created)
        let surfacedScopes: Set<ElementID> = Set(created.map(\.scope))
        let newWindows: Set<ElementID> = windows.subtracting(known).subtracting(surfacedScopes)
        let opening =
            switch surfacedScopes.first {
            case nil: newWindows
            case .some: surfacedScopes
            }
        let remaining = Set(rest.map(\.scope)).union(newWindows).subtracting(opening)
        let deferring = !opening.isEmpty && !remaining.isEmpty
        let content: Set<ElementID>? =
            switch opening.first {
            case nil where vanished || !remaining.isEmpty: remaining
            default: nil
            }
        switch opening.isEmpty {
        case true: ()
        case false: _ = try await merged(try await snapshot(of: app, full: opening))
        }
        let surfaced: Bool = pendingNotifications.withLock { $0?.marks.values.contains { held in held.includes(anyOf: passiveSessionNotifications) } == true }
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
        switch number.flatMap({ number in open.values.first { container in container.window == number } }).flatMap({ container in elementReferences.located[container.ref] }) {
        case let element?: reconciliation.invalidated.insert(element)
        case nil: ()
        }
    }

    // --- [ACTIVATION]

    func activationMessages(frontmost expected: Bool) throws(AutomationError) -> some AsyncSequence<Message, Never> & Sendable {
        let pid = instance.process.pid
        let session = messages()
        let changes = try AutomationError.catching { try connection.notifications(for: [.frontmostApplicationChanged]) }
        let notifications = changes.results().compactMap { change -> Message? in
            switch change {
            case .success(.frontmostApplicationChanged(let front)): .signal(.frontmost(active: front == pid))
            case .success: nil
            case .failure(let failure): .failure(AutomationError(failure))
            }
        }
        return merge(session, notifications).filter { ($0.signal?.frontmost ?? expected) == expected }
    }

    func activate(_ consent: ForegroundConsent, clock: some Clock<Duration>) async throws(AutomationError) -> ActivationState {
        try requireOpen()
        let expiry = clock.now.advanced(by: policy.messagingTimeout)
        let pid = instance.process.pid
        try await foregroundGrant.permit(pid, consent)
        func requireTime() throws(AutomationError) {
            switch clock.now {
            case ..<expiry: ()
            default: throw .unanswered
            }
        }
        func isFront() throws(AutomationError) -> Bool {
            try requireOpen()
            let front = try AutomationError.catching { try ProcessSerial.front() }
            return switch serial {
            case let serial?: front == serial
            case nil: try AutomationError.catching { try front?.owner()?.process } == pid
            }
        }
        let active = try isFront()
        let hidden = instance.isHidden
        switch (active, hidden) {
        case (true, false): break
        default:
            try requireTime()
            activation.active = active
            let signals = try activationMessages(frontmost: true)
            switch hidden {
            case true where !instance.application.unhide(): throw .refused
            case true: _ = await Task.withDeadline(in: clock.now.duration(to: expiry), clock: clock) { [instance] in await instance.wait(for: \.isHidden, equals: false) }
            case false: ()
            }
            switch try isFront() {
            case true: ()
            case false:
                try requireTime()
                refresh()
                let frontWindow = InstanceState.Window.front(among: windows(blocking: false))
                let fronted = (serial ?? ProcessSerial.of(pid)).map { target in Result { () throws(WindowServerError) in try target.bringForward(showing: frontWindow) } }
                switch fronted {
                case .success?: ()
                case .failure(let error)? where error != .absent && error[case: \.windowServer]?.code != .notImplemented: throw AutomationError(error)
                case nil, .failure?: try await AutomationError.catching { try await instance.activate(unhide: false) }
                }
                updates.continuation.yield()
                switch try isFront() {
                case true: ()
                case false: _ = try await next({ $0.signal?.frontmost }, in: signals, clock: clock, within: clock.now.duration(to: expiry))
                }
            }
        }
        _ = await update(reconciling: false)
        return switch (try isFront(), instance.isHidden) {
        case (true, false): .foreground
        default: throw .unanswered
        }
    }

    // --- [EXECUTION]

    func press(_ element: Element, action: NSAccessibility.Action) async throws(AutomationError) {
        let asked = ContinuousClock.now
        let outcome = await Result { () async throws(AccessibilityError) in try await element.perform(action) }
        switch (element.process == instance.process, outcome) {
        case (true, .success): recordAccessibilityReply(true, asked: asked)
        case (true, .failure(let failure)) where failure.cause == .unansweredMayHaveRun: recordAccessibilityReply(false, asked: asked)
        case (_, _): ()
        }
        try outcome.mapError(AutomationError.init).get()
    }

    func step<Value: Sendable>(_ body: @concurrent @Sendable () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        try requireOpen()
        steps += 1
        defer {
            steps -= 1
            pruneHandles()
            await watch(mode)
            stepped.yield(())
        }
        demanded.yield(())
        reconciliation.stepWindows = []
        await register()
        updates.continuation.yield()
        let result = await Self.$stepping.withValue(true) {
            await Result { () async throws(AutomationError) in
                try requireOpen()
                return try await body()
            }
        }
        return try result.get()
    }

    func perform<Value: Sendable>(
        on control: ElementReference?, call: AccessibilityCall = .read, _ body: @escaping @Sendable (AXUIElement?) throws(AutomationError) -> Value
    ) async throws(AutomationError) -> Value {
        let target =
            switch control {
            case let reference?: try await resolveTarget(reference).bound(to: accessibility)
            case nil: applicationRoot
            }
        return try await target.access(call: call, mapping: AutomationError.init, observing: { $0.accessibilityFailure }) { raw throws(AutomationError) in try body(control.map { _ in raw }) }
    }

    @concurrent public nonisolated func scriptingDictionary(within limit: Duration? = nil) async throws(AutomationError) -> ScriptingDictionary {
        let deadline = ContinuousClock.now.advanced(by: limit ?? policy.foregroundHoldLimit)
        try await requireOpen()
        return try await AutomationError.catching { try await dictionaries.dictionary(of: instance, by: deadline) }
    }

    @concurrent public nonisolated func execute(
        command: String?, arguments: [String: AppleEventValue] = [:], within deadline: Duration? = nil
    ) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?) {
        let query: ScriptingDictionary.Command.Query =
            switch (command, command.flatMap(ScriptingDictionary.Command.Query.init(eventCode:))) {
            case (_, let query?): query
            case (nil, nil): .script
            case (.some, nil): throw .event(.invalidData)
            }
        return try await execute(query, arguments: arguments, within: deadline)
    }

    @concurrent public nonisolated func execute(
        _ query: ScriptingDictionary.Command.Query = .script, arguments: [String: AppleEventValue] = [:], within deadline: Duration? = nil
    ) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?) {
        let limit = deadline ?? policy.foregroundHoldLimit
        let expires = ContinuousClock.now.advanced(by: limit)
        try await requireOpen()
        let (dictionary, command) = try await AutomationError.catching { try await dictionaries.command(query, taking: Set(arguments.keys), of: instance, prompting: true, by: expires) }
        func status(prompting: Bool) async throws(AutomationError) -> Permission.Status {
            try await requireOpen()
            return try await AutomationError.catching { try await instance.automationStatus(eventClass: command.eventClass, eventID: command.eventID, prompting: prompting, by: expires) }
        }
        let initial = try await status(prompting: false)
        let access: Permission.Status
        switch initial {
        case .notDetermined:
            await emit(.consenting(granted: nil))
            access = try await status(prompting: true)
            await emit(.consenting(granted: access == .granted))
        case .granted, .denied, .restricted: access = initial
        }
        try AutomationError.catching(access.requireAutomation)
        switch ContinuousClock.now {
        case ..<expires: ()
        default: throw .pastReplyDeadline(limit)
        }
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await foregroundGrant.holding(excluding: { [instance] in instance.application.isEqual($0) && instance.isAlive }) { () async throws(AutomationError) in
                try await requireOpen()
                return try await AutomationError.catching { try await dictionary.send(command, arguments, to: instance, by: expires) }
            }
        }
        let reply = try hold.value.mapError { $0.adding([hold.released]) }.get()
        return (reply, written.mapError(AutomationError.file), hold.released)
    }

    // --- [DOCUMENTS]

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { url in (window, url) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) { openCommandDocuments.append(contentsOf: documents) }

    var documentFiles: [URL] { openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL) }
}
