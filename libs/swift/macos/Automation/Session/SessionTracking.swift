internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Privacy
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    private enum AncestorScope: Sendable {
        case open(Int)
        case surface(Element)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    static var front: Self? {
        get throws(AutomationError) {
            do throws(AutomationError) {
                return try AutomationError.catching { () throws(any Error) -> Self? in
                    let serial = try ProcessSerial.front()
                    let owner = try serial?.owner()
                    let found = try owner.map { owner in try Self(ProcessInstance(of: owner.process)) }
                    let current = try ProcessSerial.front()
                    let holder = try current?.owner()
                    return serial == current && owner?.process == holder?.process && owner?.version == holder?.version && found?.isAlive == true ? found : nil
                }
            } catch .system(.noSuchProcess) { return nil }
        }
    }

    @MainActor func reveal(requiring admission: @Sendable () throws(AutomationError) -> Void) throws(AutomationError) {
        try AutomationError.catching(requireLive)
        try admission()
        try AutomationError.require(!application.isHidden || application.unhide() || !application.isHidden, .refused)
    }

    func bringForward(showing window: CGWindowID?, replacing holder: ProcessInstance? = nil, requiring admission: @Sendable () throws(AutomationError) -> Void) async throws(AutomationError) {
        let reply = try takingFront(from: holder, requiring: admission) {
            Result { () throws(WindowServerError) in try WindowServerError.require(ProcessSerial.of(process.pid), or: .absent).bringForward(showing: window) }
        }
        switch reply {
        case .failure(.absent)?, .failure(WindowServerError(CGError.notImplemented))?: try await activateCooperatively(replacing: holder, requiring: admission)
        case .failure(let refusal)?: throw AutomationError(refusal)
        case .success?, nil: ()
        }
    }

    @MainActor private func activateCooperatively(replacing holder: ProcessInstance?, requiring admission: @Sendable () throws(AutomationError) -> Void) throws(AutomationError) {
        try takingFront(from: holder, requiring: admission) { () throws(AutomationError) in try AutomationError.catching { try activate(unhide: false) } }
    }

    @discardableResult private func takingFront<Value>(
        from holder: ProcessInstance?, requiring admission: () throws(AutomationError) -> Void, _ submit: () throws(AutomationError) -> Value
    ) throws(AutomationError) -> Value? {
        try admission()
        try AutomationError.catching(requireLive)
        return switch try Self.front?.process {
        case process?: nil
        case let front where holder != nil && front != holder: nil
        default: try submit()
        }
    }
}

extension SessionPolicy {
    func next<Matched: Sendable, C: Clock<Duration>>(
        _ match: @escaping @Sendable (ApplicationSession.Message) async -> Matched?, in stream: some AsyncSequence<ApplicationSession.Message, Never> & Sendable, clock: C,
        until deadline: C.Instant? = nil
    ) async throws(AutomationError) -> Matched?? {
        let exited = AutomationError.system(.noSuchProcess)
        let matched = try await Task.withDeadline(at: deadline ?? clock.now.advanced(by: timing.messaging), clock: clock) { () async throws(AutomationError) -> Matched? in
            let fresh = stream.reductions(into: (newest: Int.min, prompts: Set<Int>(), message: ApplicationSession.Message?.none)) { held, message in
                switch message.event {
                case let event? where event.sequence < held.newest: held.message = nil
                case let event?:
                    let advanced = event.sequence > held.newest
                    held.newest = event.sequence
                    held.prompts = advanced ? [] : held.prompts
                    let fresh = event.change.prompting.map { held.prompts.insert($0.container).inserted } ?? advanced
                    held.message = fresh ? message : nil
                case nil: held.message = message
                }
            }
            let verdicts = fresh.compactMap { held async -> Result<Matched, AutomationError>? in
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
        return matched
    }
}

extension ElementSnapshot {
    var isTransientSurface: Bool {
        switch role {
        case .sheet?, .drawer?, .popover?: true
        default: false
        }
    }
    private static var dialogSubroles: Set<NSAccessibility.Subrole> { [.dialog, .systemDialog, .applicationDialog, .applicationAlertDialog] }

    var withholding: Int {
        switch isProtected {
        case .success(true): 2
        case .failure: 1
        case .success(false): 0
        }
    }

    fileprivate func isSurface(created: Bool = false) -> Bool { isTransientSurface || (role == .window && (flag(.modal) == true || subrole.map(Self.dialogSubroles.contains) == true || created)) }
}

extension ElementSnapshot<ElementID> {
    fileprivate func restating(_ held: Control, showing projection: Control?) -> Control? {
        switch (canDisclose, projection) {
        case (false, _):
            var current = held
            current.subrole = subrole ?? held.subrole
            return current
        case (true, let shown?) where shown.ref == held.ref && shown.role == held.role && shown.kind == held.kind: return held.showing(shown)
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
    static let contentRequest = ElementSnapshotRequest(
        attributes: [.role, .topLevelUIElement, .value, .visibleCharacterRange, .numberOfCharacters], retryingOmissions: true, excludingProtectedContent: true)

    private static let unplacedRequest = ElementSnapshotRequest(attributes: [.role, .subrole, .parent, .topLevelUIElement, .window, .modal])

    // --- [EVENTS]

    func eventReports() async throws(AutomationError) -> AsyncStream<EventReceipt>? {
        await register()
        try requireOpen()
        return switch (observation.receiptSupport, observation.subscriptions) {
        case (.success(false)?, _): nil
        case (.failure(let failure)?, _): throw AutomationError(failure)
        case (_, .failure(let failure)?): throw failure
        case (_, .success(let registered)?) where registered.observer.receives(.eventProcessed): channels.eventReceipts.stream()
        case (_, .success(let registered)?) where registered.isUnsupported(.eventProcessed): nil
        case (_, .success(let registered)?): throw AutomationError(registered.failure(of: .eventProcessed))
        case (_, nil): throw .unanswered
        }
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

    var hasPromptingContainer: Bool { open.values.contains { container in container.prompting && !container.closed } }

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
        try blocking.map { modal in AutomationError.covered(by: modal.title ?? modal.kind.rawValue) }?.raise()
    }

    func isUnopenedMenuItem(_ control: ElementReference) -> Bool {
        number(of: control).flatMap { ref in elementReferences.controls[ref] }.map { held in held.control.role == .menuItem && open[held.container]?.closed == true } == true
    }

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
            try await readMenuBars()
            let openers = bars.values.filter { bar in bar.kind == .menuBar }.flatMap(\.controls).filter { control in control.opens != nil || control.opensPopup == true }
            let tracked = Set(openedBy.values.map(\.control.ref))
            let unread = openers.filter { opener in opener.opens.flatMap { ref in open[ref] } == nil && !tracked.contains(opener.ref) }
            let handles = unread.compactMap { opener in elementReferences.element(opener.ref).map { element in (opener: opener, element: element) } }
            let (asked, revision) = (accessibility.currentInstant(), sequence)
            let menus = try await menus(of: handles.map(\.element))
            try requireOpen(at: revision, since: asked)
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

    var pasteboardReference: Int? { elementReferences.locators.firstIndex(of: Pasteboard.locator(of: .general).stored) }

    func intern(_ element: Element) -> ElementID {
        switch elementReferences.identities[element.element] {
        case let id? where elementReferences.bindings[id] == element: return id
        case let id? where elementReferences.bindings[id] != nil: retireElements([element.element])
        default: break
        }
        return elementReferences.intern(element)
    }

    func intern(_ locator: Locator) -> Int { elementReferences.table.intern(locator) }

    func intern(_ locators: [Locator]) -> [Int] {
        defer { saveLocators() }
        return locators.map(reference(for:))
    }

    func saveLocators() { do throws(AutomationError) { try elementReferences.table.save() } catch { send(.failure(error)) } }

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
        case (0, 0, let count) where count > policy.limits.handles:
            let roots = ([applicationElement] + reconciliation.notifiedWindows.values).compactMap { element in identities[element] }
            let live = Set(elementReferences.located.values).union(elementReferences.liveHandleIDs).union(roots)
            reconciliation.forget(elementReferences.discard(identities.filter { _, id in !live.contains(id) }.keys))
            reconciliation.invalidated.formIntersection(live)
        default: ()
        }
    }

    // --- [RECONCILIATION]

    var absorbed: Bool { reconciling == 0 && !reconciliation.windowsChanged && reconciliation.deferredNotifications.isEmpty && !channels.hasPendingMark() }

    func quiescence() -> AsyncStream<Bool> { channels.absorbing.stream(initial: [absorbed]) }

    func hasCurrentElements(since asked: ContinuousClock.Instant) -> Bool {
        elementReferences.retiredAt.map { $0 >= asked } != true && !channels.hasPendingMark { mark in mark.since >= asked && mark.names.contains(.uiElementDestroyed) }
    }

    func retireElements(_ elements: some Collection<AXUIElement>) {
        let retired = elements.isEmpty ? nil : elementReferences.retire(elements)
        switch retired {
        case nil: return
        case (let ids, let removed, let owners)?:
            reconciliation.invalidated.formUnion(owners.compactMap { ref in (open[ref] ?? bars[ref]).flatMap { root(of: $0.locator) } })
            reconciliation.invalidated.subtract(ids)
            reconciliation.forget(ids)
            shut(open.values.filter { !removed.isEmpty && !removed.isDisjoint(with: enclosing($0.ref)) })
            owners.forEach { ref in
                publication.sent[ref]?.snapshot = nil
                open[ref]?.controls.removeAll { removed.contains($0.ref) }
                bars[ref]?.controls.removeAll { removed.contains($0.ref) }
            }
            publication.secured = publication.secured.filter { !removed.contains($0.value.ref) }
            removed.forEach { ref in
                bars[ref] = nil
                publication.sent[ref] = nil
            }
            accessibility.forget(elements)
        }
    }

    func invalidate(window number: CGWindowID?) {
        let container = number.flatMap { number in open.values.first { container in container.window == number } }
        reconciliation.invalidated.formUnion([container.flatMap { elementReferences.located[$0.ref] }].compactMap(\.self))
    }

    func collectNotifications() {
        let pending = channels.takeNotifications()
        pending?.announcements.forEach(emit)
        let arrived: [(key: AXUIElement, value: NotificationSummary)] = pending?.marks.map { ($0.key.element, $0.value) } ?? []
        let destroyed = Set(arrived.lazy.filter { $0.value.names.contains(.uiElementDestroyed) }.map(\.key))
        let affected: [(ref: Int, mark: NotificationSummary, destroyed: Bool)] = arrived.compactMap { element, mark in
            reference(of: element).map { ref in (ref, mark, mark.names.contains(.uiElementDestroyed)) }
        }
        let closing = Set(affected.filter { $0.destroyed || (open[$0.ref]?.kind == .menu && $0.mark.menu?.name == .menuClosed) }.map(\.ref)).union(
            open.keys.filter { ref in elementReferences.located[ref].flatMap { elementReferences.handles[$0] }.map(destroyed.contains) == true })
        let parents: [(key: AXUIElement, value: NotificationSummary)] = affected.filter(\.destroyed).compactMap { entry in
            let parent =
                switch holder(entry.ref) {
                case let ref? where closing.contains(ref): open[ref]?.parent
                case let ref: ref
                }
            return parent.flatMap { ref in elementReferences.element(ref) }.map { element in (element, NotificationSummary(names: [.layoutChanged], since: entry.mark.since)) }
        }
        reconciliation.deferredNotifications.merge(chain(arrived, parents)) { earlier, later in earlier.followed(by: later) }
        reconciliation.deferredNotifications.removeAll { element, _ in destroyed.contains(element) }
        reconciliation.notifiedWindows.removeAll { _, element in destroyed.contains(element) }
        arrangement.elements.filter { _, held in destroyed.contains(held.element) }.keys.forEach { arrangement.remove($0) }
        retireElements(destroyed)
        shut(open.values.filter { container in !closing.isEmpty && !closing.isDisjoint(with: enclosing(container.ref)) })
        affected.filter { !$0.destroyed }.forEach { entry in
            switch open[entry.ref] {
            case let held? where entry.mark.includes(anyOf: movingNotifications): send(.signal(.moved(container: entry.ref, kind: held.kind)))
            case .some, nil: ()
            }
            let selected = entry.mark.names.contains(.selectedTextChanged) ? elementReferences.controls[entry.ref] : nil
            emit(selected.map { held in .selection(control: entry.ref, kind: held.control.kind, evidence: .attribute) })
        }
        let changed = windowNamingNotifications.union(passiveSessionNotifications).union([.uiElementDestroyed])
        channels.wake(arrived.contains { $0.value.includes(anyOf: changed) } ? [.windows] : [])
    }

    func reconcile(_ marked: OrderedDictionary<AXUIElement, NotificationSummary>) async throws(AutomationError) -> OrderedDictionary<AXUIElement, NotificationSummary> {
        reconciliation.interfaceReads += 1
        defer {
            reconciliation.interfaceReads -= 1
            pruneHandles()
        }
        let candidateWindows: [AXUIElement] = marked.compactMap { element, held in
            held.includes(anyOf: windowNamingNotifications) && !reconciliation.notifiedWindows.values.contains(element) ? element : nil
        }
        let records: IdentifiedArrayOf<WindowRecord> = try candidateWindows.isEmpty ? [] : AutomationError.catching { try connection.windows() }
        let start = accessibility.currentInstant()
        let namedResults: [Result<CGWindowID?, AccessibilityError>] = await accessibility.access(candidateWindows) { target throws(AccessibilityError) -> CGWindowID? in
            try target.role == .window ? target.drawingWindow(using: records) : nil
        }
        let namedWindows: [(CGWindowID, AXUIElement)] = try zip(candidateWindows, namedResults).map { element, outcome throws(AutomationError) -> (CGWindowID, AXUIElement)? in
            let number = try outcome.available(as: AutomationError.init).flatMap(\.self)
            return number.map { number in (number, element) }
        }.compactMap(\.self)
        try requireOpen(since: start)
        reconciliation.notifiedWindows.merge(namedWindows) { _, element in element }
        let opened: [(menu: AXUIElement, opener: Control?)] = marked.compactMap { element, mark in
            switch mark.menu?.name {
            case .menuOpened?: (element, nil)
            case nil where mark.names.contains(.menuItemSelected) && tracking == .active:
                reference(of: element).flatMap(holder).flatMap { ref in open[ref]?.kind == .menu ? elementReferences.element(ref).map { ($0, openedBy[ref]?.control) } : nil }
            default: nil
            }
        }
        _ = try await track(opened)
        let changed = marked.compactMap { element, held in held.changesContent ? element : nil }
        let asked = accessibility.currentInstant()
        let generation = sequence
        let changedReads = await readBatch(changed.map { element in (element, Self.contentRequest) }, startingAt: asked)
        try requireOpen()
        return try await changed.isEmpty || hasCurrentContent(changed, since: asked, at: generation) ? reconcile(marked, reading: Array(zip(changed, changedReads)), asked: asked) : marked
    }

    private func reconcile(
        _ marked: OrderedDictionary<AXUIElement, NotificationSummary>, reading changed: [(AXUIElement, Result<ElementSnapshot<ElementID>, AccessibilityError>)], asked: ContinuousClock.Instant
    ) async throws(AutomationError) -> OrderedDictionary<AXUIElement, NotificationSummary> {
        let (live, invalid) = changed.partitioned { _, result in result.failure?.cause == .notOpen || result.success?.invalidated == true }
        let retired = invalid.map(\.0)
        retireElements(retired)
        let read: [(element: AXUIElement, shown: ElementSnapshot<ElementID>)] = try live.map { element, result throws(AutomationError) -> (element: AXUIElement, shown: ElementSnapshot<ElementID>)? in
            try result.available(as: AutomationError.init).map { shown in (element, shown) }
        }.compactMap(\.self)
        let (values, scrollers) = read.partitioned { (entry: (element: AXUIElement, shown: ElementSnapshot<ElementID>)) -> Bool in entry.shown.role == .scrollBar }
        reconciliation.invalidated.formUnion(scrollers.compactMap { bar in bar.shown.values[.topLevelUIElement]?.element })
        let restated = try restate(values.map(\.shown), asked: asked)
        let settled = Set(retired + scrollers.map(\.element) + values.filter { restated.contains($0.shown.id) }.map(\.element))
        let invalidating = tracking.invalidatingNotifications
        let rewalked: [AXUIElement] = marked.compactMap { element, held in
            let creation = held.createsSurface
            let read: Bool = !creation && elementReferences.identities[element].flatMap { id in reconciliation.walked[id] }.map { walked in walked > held.since } == true
            let unknownFocus: Bool = reference(of: element).flatMap(holder) == nil && held.changesFocus
            let needed = (!read && (held.includes(anyOf: invalidating) || unknownFocus)) || (held.changesContent && !settled.contains(element))
            return needed ? element : nil
        }
        let windowsChanged = exchange(&reconciliation.windowsChanged, with: false)
        let isRereading = windowsChanged || marked.isEmpty || !rewalked.isEmpty || marked.values.contains(where: \.changesFocus)
        do throws(AutomationError) { return try await isRereading ? reread(marked, rewalked: rewalked) : [:] } catch {
            reconciliation.windowsChanged = reconciliation.windowsChanged || windowsChanged
            throw error
        }
    }

    func hasCurrentContent(_ elements: [AXUIElement], since asked: ContinuousClock.Instant, at generation: Int) -> Bool {
        let targets = Set(elements)
        return generation == sequence && hasCurrentElements(since: asked) && !channels.hasPendingMark(on: targets, since: asked)
            && !reconciliation.deferredNotifications.contains { element, mark in mark.since >= asked && targets.contains(element) }
    }

    @discardableResult func restate(_ values: [ElementSnapshot<ElementID>], showing projection: Control? = nil, asked: ContinuousClock.Instant) throws(AutomationError) -> Set<ElementID> {
        let samples = reconciliation.admit(values, asked: asked)
        let withheld = Set(samples.values.lazy.filter { !$0.canDisclose }.map(\.id))
        let located = elementReferences.located
        let restated = elementReferences.controls.values.compactMap { held -> (sample: ElementSnapshot<ElementID>?, container: Int, prior: Control, current: Control)? in
            let sample = located[held.control.ref].flatMap { samples[$0] }
            let current: Control? =
                switch sample {
                case let sample?: sample.restating(held.control, showing: projection)
                case nil: withheld.isEmpty ? nil : held.control
                }
            return current.map { (sample, held.container, held.control, $0.withholding(withheld, located: located)) }
        }
        let updates = restated.filter { $0.prior != $0.current }
        let replacements: [Int: Control] = updates.map(\.current).keyed(by: \.ref)
        let scopes = withheld.isEmpty ? OrderedSet(updates.map(\.container)) : open.keys.union(bars.keys)
        let refreshed = scopes.compactMap { ref -> Container? in
            (open[ref] ?? bars[ref]).flatMap { held in
                let current = held.replacing(replacements, withholding: withheld)
                return current == held ? nil : current
            }
        }
        replacements.forEach { ref, current in elementReferences.controls[ref]?.control = current }
        refreshed.forEach { container in
            open[container.ref] = open[container.ref].map { _ in container }
            bars[container.ref] = bars[container.ref].map { _ in container }
        }
        updates.forEach { change in
            let (prior, current) = (change.prior, change.current)
            let cleared = prior.value != nil && change.sample?.observations.contains { $0.name == .value && $0.observation == .refused(.noValue) } == true
            let counted = prior.numberOfCharacters != nil && current.numberOfCharacters != nil && prior.numberOfCharacters != current.numberOfCharacters
            switch (change.sample?.canDisclose, current.value) {
            case (true?, let value?) where value != prior.value: emit(.value(control: current.ref, kind: current.kind, value: value))
            case (true?, _) where cleared || counted:
                sequence += 1
                send(.signal(.value(control: current.ref)))
            default: sequence += 1
            }
        }
        let changed = Set(updates.filter { $0.prior.value != $0.current.value }.map(\.container))
        let descendants = open.values.filter { !changed.isEmpty && !changed.isDisjoint(with: enclosing($0.ref).dropFirst()) }
        reconciliation.invalidated.formUnion(updates.compactMap { root(of: $0.current.locator) })
        let affected = Array((refreshed + descendants).uniqued(on: \.ref))
        affected.forEach { container in publication.sent[container.ref]?.snapshot = nil }
        try AutomationError.catching { try affected.forEach(observe) }
        return Set(restated.compactMap(\.sample?.id)).union(values.lazy.map(\.id).filter { samples[$0] == nil })
    }

    private func reread(_ marked: OrderedDictionary<AXUIElement, NotificationSummary>, rewalked: [AXUIElement]) async throws(AutomationError) -> OrderedDictionary<AXUIElement, NotificationSummary> {
        let creations = channels.windowAppeared.stream(bufferingPolicy: .bufferingNewest(1))
        let app = try await application()
        let focus: ElementID? =
            switch app.element.observations.first(where: { $0.name == .focusedUIElement })?.observation {
            case .value(.element(let id))?: id
            case .refused(.noValue)?: nil
            default: focused
            }
        let previous = exchange(&focused, with: focus)
        let focusedOwners = elementReferences.referencesByElement()
        let refocused = focus != previous ? focus.flatMap { focusedOwners[$0] }.flatMap { elementReferences.controls[$0] } : nil
        emit(refocused.map { held in .focused(control: held.control.ref, kind: held.control.kind) })
        let generation = sequence
        let windows = Set(self.windows(of: app.element))
        let known: Set<ElementID> = Set(open.values.filter { container in container.kind != .menu }.compactMap { container in elementReferences.located[container.ref] })
        let vanished = listedWindows(in: app, including: windows).map { listed in !reconciliation.listedWindows.intersection(known).isSubset(of: listed.ids) } == true
        let (touched, surfacing) = rewalked.partitioned { element in marked[element]?.createsSurface == true }
        let placed: [(element: AXUIElement, scope: ElementID, above: [Int], created: Bool)] = touched.compactMap { element in
            reference(of: element).flatMap(holder).flatMap { ref in elementReferences.located[ref].map { scope in (element, scope, Array(enclosing(ref).dropFirst()), false) } }
        }
        let covered: Bool = windows.isSubset(of: placed.map(\.scope))
        let unplaced: [AXUIElement] = surfacing + touched.filter { element in reference(of: element).flatMap(holder) == nil && (!covered || marked[element]?.changesFocus == true) }
        let unplacedReads = await readBatch(unplaced.map { element in (element, Self.unplacedRequest) })
        try requireOpen(at: generation, since: app.asked)
        let (locations, bindings) = (elementReferences.located, elementReferences.bindings)
        let owners = elementReferences.referencesByElement()
        let decoded = try zip(unplaced, unplacedReads).map {
            element, result throws(AutomationError) -> (
                element: AXUIElement, shown: ElementSnapshot<ElementID>?, parent: Int?, freshSurface: Bool, within: (ref: Int, scope: ElementID)?, top: ElementID?, topIsNew: Bool,
                parentElement: Element?
            ) in
            let shown = try result.available(as: AutomationError.init)
            let parentID: ElementID? = shown?.values[.parent]?.element
            let parent = parentID.flatMap { owners[$0] }.flatMap(holder)
            let creation = marked[element]?.createsSurface == true
            let isSurface = shown?.isSurface(created: creation) == true
            let top: ElementID? = [NSAccessibility.Attribute.topLevelUIElement, .window].firstNonNil { attribute in shown?.values[attribute]?.element }
            let topIsNew = top.map { id in owners[id].flatMap { open[$0] } == nil } ?? false
            let openRef = shown.flatMap { owners[$0.id] }.flatMap(holder)
            let freshSurface: Bool = isSurface && openRef.flatMap { ref in open[ref] } == nil
            let within: (ref: Int, scope: ElementID)? = parent.flatMap { ref in locations[ref].map { scope in (ref, scope) } }
            let parentElement = within == nil && !freshSurface && !topIsNew ? parentID.flatMap { bindings[$0] } : nil
            return (element, shown, parent, freshSurface, within, top, topIsNew, parentElement)
        }
        let climbTargets = Array(decoded.compactMap(\.parentElement).uniqued())
        let climbed = await climbTargets.concurrentMap(maxConcurrent: accessibility.policy.maxConcurrentRequests) {
            [table = elementReferences.identities, containers = open, limit = policy.limits.lineage] target async -> Result<AncestorScope?, AccessibilityError> in
            await Result { () async throws(AccessibilityError) in
                try await target.firstAncestor(reading: ElementSnapshotRequest(attributes: [.role, .subrole, .modal]), includingRoot: true, budget: limit) {
                    sample async throws(AccessibilityError) -> AncestorScope?? in
                    let container = table[sample.id.element].flatMap { owners[$0] }.flatMap { containers[$0] }
                    return switch (container, sample.isSurface(), sample.role) {
                    case (let container?, _, _) where container.kind != .menu: .some(.open(container.ref))
                    case (_, true, _): .some(.surface(sample.id))
                    case (_, false, .application?): .some(nil)
                    case (_, false, _): nil
                    }
                }.flatMap(\.self)
            }
        }
        try requireOpen(at: generation, since: app.asked)
        let ancestors = try zip(climbTargets, climbed).map { element, outcome throws(AutomationError) -> (Element, AncestorScope)? in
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
        let opening = surfacedScopes.isEmpty ? newWindows : surfacedScopes
        let remaining = Set(rest.map(\.scope)).union(newWindows).subtracting(opening)
        let deferring = !opening.isEmpty && !remaining.isEmpty
        let content = opening.isEmpty && (vanished || !remaining.isEmpty) ? remaining : nil
        let _: InterfaceTree? = try await opening.isEmpty ? nil : merged(snapshot(of: app, full: opening))
        let surfaced: Bool = channels.hasPendingMark(where: \.createsSurface)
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
        reconciliation.windowsChanged = reconciliation.windowsChanged || (!newWindows.isEmpty && !surfacedScopes.isEmpty) || preempted
        let waiting: Set<AXUIElement> = deferring || preempted ? Set(rest.map(\.element)) : []
        return marked.filter { element, _ in waiting.contains(element) }
    }

    // --- [ACTIVATION]

    func changingFront<C: Clock<Duration>>(to expected: Bool, clock: C, until expiry: C.Instant, _ change: () async throws(AutomationError) -> Void) async throws(AutomationError) {
        let pid = instance.process.pid
        let changes = try AutomationError.catching { try connection.notifications(for: [.frontmostApplicationChanged]) }
        defer { changes.cancel() }
        try await change()
        channels.wake([.update])
        let settled = try isFront() == expected && (!expected || !instance.isHidden)
        let notifications = changes.results().compactMap { change -> Message? in
            switch change {
            case .success(.frontmostApplicationChanged(let front)): .signal(.frontmost(active: front == pid))
            case .success: nil
            case .failure(let failure): .failure(AutomationError(failure))
            }
        }
        let _: Bool?? =
            try await settled
            ? nil : policy.next({ message in message.signal?.frontmost == expected ? expected : nil }, in: merge(messages(), notifications, channels.termination), clock: clock, until: expiry)
    }

    func activate<C: Clock<Duration>>(_ consent: ForegroundConsent, clock: C, until end: C.Instant? = nil) async throws(AutomationError) -> ActivationState {
        try requireOpen()
        let cutoff = clock.now.advanced(by: policy.timing.messaging)
        let expiry = end.map { min($0, cutoff) } ?? cutoff
        let requireTime = { @Sendable () throws(AutomationError) in
            try AutomationError.checkCancellation()
            try AutomationError.require(clock.now < expiry, .unanswered)
        }
        try requireTime()
        try await foregroundGrant.permit(instance, consent)
        try requireTime()
        let active = try isFront()
        activation.active = active
        return try await active && !instance.isHidden ? .foreground : bringForward(clock: clock, until: expiry, requiring: requireTime)
    }

    private func isFront() throws(AutomationError) -> Bool {
        try requireOpen()
        return try RunningApplication.front?.process == instance.process
    }

    private func bringForward<C: Clock<Duration>>(
        clock: C, until expiry: C.Instant, requiring requireTime: @Sendable () throws(AutomationError) -> Void
    ) async throws(AutomationError) -> ActivationState {
        try await changingFront(to: true, clock: clock, until: expiry) { () async throws(AutomationError) in
            try requireOpen()
            try await instance.reveal(requiring: requireTime)
            _ = await Task.withDeadline(at: expiry, clock: clock) { [instance, channels] in
                await Task.race({ await instance.wait(for: \.isHidden, equals: false) }, against: { await channels.termination.first { _ in true }.map { _ in .success(false) } })
            }
            try requireOpen()
            try requireTime()
            try AutomationError.require(!instance.isHidden, .unanswered)
            let rows = try InstanceState.Window.listed(in: connection, of: instance.process.pid, reading: [])
            let frontWindow = InstanceState.Window.front(among: windows(rows, blocking: false))
            try requireOpen()
            try await instance.bringForward(showing: frontWindow, requiring: requireTime)
        }
        try AutomationError.require(isFront() && !instance.isHidden, .unanswered)
        return .foreground
    }

    // --- [EXECUTION]

    @concurrent public nonisolated func scriptingDictionary(within limit: Duration? = nil) async throws(AutomationError) -> ScriptingDictionary {
        let deadline = ContinuousClock.now.advanced(by: limit ?? policy.timing.foregroundHold)
        try await requireOpen()
        return try await AutomationError.catching { try await policy.dictionaries.dictionary(of: instance, by: deadline) }
    }

    @concurrent public nonisolated func execute(
        command: String?, arguments: [String: AppleEventValue] = [:], within deadline: Duration? = nil
    ) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?) {
        let query = try command.map { code throws(AutomationError) in try AutomationError.require(ScriptingDictionary.Command.Query(eventCode: code), or: .event(.invalidData)) }
        return try await execute(query ?? .script, arguments: arguments, within: deadline)
    }

    @concurrent public nonisolated func execute(
        _ query: ScriptingDictionary.Command.Query = .script, arguments: [String: AppleEventValue] = [:], within deadline: Duration? = nil
    ) async throws(AutomationError) -> (reply: AppleEventValue, written: Result<[URL], AutomationError>, released: AutomationError?) {
        let limit = deadline ?? policy.timing.foregroundHold
        let expires = ContinuousClock.now.advanced(by: limit)
        try await requireOpen()
        let (dictionary, command) = try await AutomationError.catching { try await policy.dictionaries.command(query, taking: Set(arguments.keys), of: instance, prompting: true, by: expires) }
        try await Self.requireConsent { prompting async throws(AutomationError) in
            try await requireOpen()
            return try await AutomationError.catching { try await instance.automationStatus(eventClass: command.eventClass, eventID: command.eventID, prompting: prompting, by: expires) }
        } consenting: { granted in
            await emit(.consenting(granted: granted))
        }
        try AutomationError.require(ContinuousClock.now < expires, .pastReplyDeadline(limit))
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await foregroundGrant.holding(excluding: instance.matches) { () async throws(AutomationError) in
                try await requireOpen()
                return try await AutomationError.catching { try await policy.dictionaries.send(command, arguments, using: dictionary, to: instance, by: expires) }
            }
        }
        let reply = try hold.value.mapError { $0.adding([hold.released]) }.get()
        return (reply, written.mapError(AutomationError.file), hold.released)
    }

    static func requireConsent(status: (Bool) async throws(AutomationError) -> Permission.Status, consenting: (Bool?) async -> Void) async throws(AutomationError) {
        func prompt() async throws(AutomationError) -> Permission.Status {
            await consenting(nil)
            let answer = try await status(true)
            await consenting(answer == .granted)
            return answer
        }
        let silent = try await status(false)
        let access = try await silent == .notDetermined ? prompt() : silent
        try AutomationError.catching(access.requireAutomation)
    }

    func press(_ element: Element, action: NSAccessibility.Action) async throws(AutomationError) {
        let asked = accessibility.currentInstant()
        let outcome = await Result { () async throws(AccessibilityError) in try await element.action(action)() }
        let answered: Bool? =
            switch outcome {
            case _ where element.process != instance.process: nil
            case .success: true
            case .failure(let failure): failure.cause == .unansweredMayHaveRun ? false : nil
            }
        recordAccessibilityReply(answered, asked: asked)
        try outcome.mapError(AutomationError.init).get()
    }

    func step<Value: Sendable>(_ body: @concurrent @Sendable () async throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        try requireOpen()
        steps += 1
        defer {
            steps -= 1
            pruneHandles()
            await withTaskCancellationShield { await watch(observation.mode) }
            channels.stepped.yield(())
        }
        channels.demanded.yield(())
        reconciliation.stepWindows = []
        await register()
        channels.wake([.update])
        let result = await Self.$stepping.withValue(true) {
            await Result { () async throws(AutomationError) in
                try requireOpen()
                return try await body()
            }
        }
        return try result.get()
    }

    // --- [DOCUMENTS]

    var documentFiles: [URL] { publication.openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL) }

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { url in (window, url) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) { publication.openCommandDocuments.append(contentsOf: documents) }
}
