import AppKit
package import AppleEvents
import Applications
@unsafe @preconcurrency import ApplicationServices
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import Diagnostics
import Encoding
import Errors
import Files
package import Foundation
import OrderedCollections
import Processes
import Synchronization
import System
import WindowLayout
import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [REPORTS]

    func report(_ found: Result<CrashReport, DiagnosticError>) {
        emit(found.map(InstanceEvent.Change.reported(report:)))
    }

    func mark(quitSent sent: Bool) {
        quitSent = sent
    }

    func processed() -> (reports: AsyncStream<Processed>, idling: Bool)? {
        guard !closed, case .success = observer, answered.contains(.eventProcessed) else { return nil }
        let (reports, continuation) = AsyncStream<Processed>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self, updates] _ in
            _ = self?.processing.withLock { held in held?[id] = nil }
            updates.continuation.yield()
        }
        let listening: Bool = processing.withLock { held in
            guard held != nil else { return false }
            held?[id] = continuation
            return true
        }
        if !listening {
            continuation.finish()
            return nil
        }
        register()
        return (reports, answered.contains(.mainThreadIdle))
    }

    nonisolated func delivered(
        _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?,
        in reports: AsyncStream<Processed>?,
        clock: some Clock<Duration>,
    ) async throws(AutomationError) -> Bool {
        guard let proving, let reports else { return false }
        let subject = "events delivered to \(instance.displayName)"
        return try await Task.withTimeout(messagingTimeout, expired: AutomationError(subject: subject, reason: .unansweredMayHaveRun), clock: clock) {
            () async throws(AutomationError) -> Bool in
            for await case .event(proving.userData, proving.stateID) in reports { return true }
            throw AutomationError(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        }
    }

    nonisolated func drained(_ reports: AsyncStream<Processed>?, clock: some Clock<Duration>, within limit: Duration) async throws(AutomationError) -> Bool {
        guard let reports else { return false }
        let subject = "main thread of \(instance.displayName)"
        return try await Task.withTimeout(limit, clock: clock) { () async throws(AutomationError) -> Bool in
            for await case .idle in reports { return true }
            throw AutomationError(subject: subject, reason: Task.isCancelled ? .cancelled : .system(.noSuchProcess))
        } ?? false
    }

    // --- [TABLES]

    func intern(_ element: AXUIElement) -> Int {
        if let id = table[element] { return id }
        table[element] = handles.count
        handles.append(element)
        return handles.count - 1
    }

    func reference(of element: AXUIElement) -> Int? {
        table[element].flatMap { id in owners[id] }
    }

    func intern(_ locator: Locator) -> Int {
        let (inserted, ref) = locators.append(locator)
        guard inserted else { return ref }
        switch tableFile.handle {
            case .success(let handle):
                do { _ = try handle.raw.writeAll(JSONLines.encode(locator.steps)) } catch {
                    send(.failure(AutomationError(subject: tableFile.url.path(percentEncoded: false), cause: error)))
                }
            case .failure(let failure): send(.failure(failure))
        }
        return ref
    }

    package func intern(_ locators: [Locator]) -> [Int] {
        locators.map { locator in intern(locator.stored) }
    }

    func root(of locator: Locator) -> Int? {
        locators.firstIndex(of: Locator(steps: Array(locator.steps.prefix(1)))).flatMap { ref in located[ref] }
    }

    func locate(_ tree: InterfaceTree) {
        located.merge(tree.located) { _, read in read }
        drawn.merge(tree.drawn) { _, read in read }
        owners.merge(tree.located.map { ref, element in (element, ref) }) { _, read in read }
        controls.merge(tree.containers.flatMap { container in container.controls.map { control in (control.ref, (control: control, container: container.ref)) } }) { _, read in read }
        for container in tree.containers {
            var list: Int?
            for control in container.controls where control.parent == nil || control.parent == control.ref {
                list = control.kind == .row ? list : control.kind == .collection ? control.ref : nil
                if control.kind == .row, let list { lists[control.ref] = list }
            }
        }
        pruneHandlesIfNeeded()
    }

    func pruneHandlesIfNeeded() {
        guard table.count > maxSessionHandleEntries else { return }
        let live: Set<Int> = Set(located.values)
            .union(notifiedWindows.values.compactMap { element in table[element] })
            .union([table[applicationElement]].compactMap(\.self))
        let stale: [(AXUIElement, Int)] = table.filter { _, id in !live.contains(id) }.map { element, id in (element, id) }
        for (element, id) in stale {
            table.removeValue(forKey: element)
            handles[id] = nil
            owners.removeValue(forKey: id)
        }
    }

    // --- [ENHANCED_UI]

    func enhanced(_ enabled: Bool) throws(AutomationError) -> AutomationError? {
        let flag = applicationElement.rawAttribute(.enhancedUserInterface)
        let prior: Bool? =
            switch flag.answer {
                case .success: flag.value.flatMap { value in AttributeValue(value) { _ in nil } }?.bool
                case .noValue, .attributeUnsupported: nil
                case let error: throw applicationElement.failure(error, reading: NSAccessibility.Attribute.enhancedUserInterface.rawValue)
            }
        guard prior != enabled else { return nil }
        let answer = applicationElement.writeAttribute(.enhancedUserInterface, value: enabled as CFBoolean)
        if answer == .success { return nil }
        return AutomationError(answer, subject: "\(NSAccessibility.Attribute.enhancedUserInterface.rawValue) of \(instance.displayName)", process: instance.process.pid)
    }

    func enhance(_ area: AXUIElement, complete: Bool) throws(AutomationError) {
        let activeAssistive = complete || NSWorkspace.shared.isVoiceOverEnabled
        switch (assistance, mode, activeAssistive) {
            case (.manual, _, true), (.manual, .passive, _):
                guard let unrequested = manuallyAccessible(false) else {
                    assistance = .undecided
                    return
                }
                send(.failure(unrequested))
            case (.undecided, .active, false):
                let accepts = try applicationElement.settable(.manualAccessibility)
                let refused = accepts ? manuallyAccessible(true) : nil
                assistance = accepts && refused == nil ? .manual : .unmanaged
                if let refused { send(.failure(refused)) }
            case (_, _, _):
                if !complete, let text = try area.value(.numberOfCharacters)?.integer, text > 0 { return }
                let accepts = try applicationElement.settable(.manualAccessibility)
                if accepts, let refused = manuallyAccessible(true) { send(.failure(refused)) }
                if complete, !accepts, let refused = try enhanced(true) { send(.failure(refused)) }
        }
    }

    func shifted() -> Bool {
        let read = applicationElement.attributes([.enhancedUserInterface, .manualAccessibility])
        guard read.answer == .success else { return false }
        let now: Bool = read.values[.enhancedUserInterface]?.bool == true || read.values[.manualAccessibility]?.bool == true
        let changed: Bool = now != (assistance == .manual)
        if now { assistance = .manual }
        return changed
    }

    // --- [RECONCILIATION]

    func reconcile(_ marked: [AXUIElement: Set<NSAccessibility.Notification>]) throws(AutomationError) {
        register()
        notifiedWindows = notifiedWindows.filter { _, element in marked[element]?.contains(.uiElementDestroyed) != true }
        let windowRecords = WindowCatalog(connection: connection).allWindows(options: [.spaces])
        for (element, names) in marked where !names.isDisjoint(with: windowNamingNotifications) && !notifiedWindows.values.contains(element) {
            if element.role == .window, let number = element.drawingWindow(using: windowRecords) { notifiedWindows[number] = element }
        }
        for (element, names) in marked where !names.isDisjoint(with: movingNotifications) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let container = open[ref], let frame = element.frame else { continue }
            emit(.moved(container: ref, kind: container.kind, frame: frame))
        }
        for (element, names) in marked where names.contains(.menuClosed) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let menu = open[ref], menu.kind == .menu else { continue }
            shut(menu)
        }
        for (element, names) in marked where names.contains(.menuOpened) { try track(element) }
        for (element, names) in marked where names.contains(.selectedTextChanged) {
            guard let ref = table[element].flatMap({ id in owners[id] }), let held = controls[ref] else { continue }
            emit(.selection(control: ref, kind: held.control.kind, evidence: .attribute))
        }
        let changed: [AXUIElement: Element] = Dictionary(
            uniqueKeysWithValues: try marked.map { entry throws(AutomationError) -> (AXUIElement, Element)? in
                guard entry.value.contains(.valueChanged), entry.value.isDisjoint(with: invalidatingNotifications) else { return nil }
                return try readAvailable(entry.key).map { element in (entry.key, element) }
            }.compactMap(\.self)
        )
        let scrollBars: [AXUIElement: Element] = changed.filter { entry in entry.value.role == .scrollBar }
        scrolled.formUnion(scrollBars.values.compactMap { bar in bar.values[.topLevelUIElement]?.element })
        var restated: Set<AXUIElement> = Set(scrollBars.keys)
        for (element, shown) in changed where scrollBars[element] == nil {
            guard let ref = table[element].flatMap({ id in owners[id] }), let held = controls[ref], held.control.kind.holdsValueAttribute, held.control.subrole != .secureTextField,
                let index = open[held.container]?.controls.firstIndex(where: { control in control.ref == ref })
            else { continue }
            restated.insert(element)
            let value: AttributeValue? = shown.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
            guard value != held.control.value else { continue }
            let characters: Int? = held.control.numberOfCharacters.flatMap { _ in shown.values[.numberOfCharacters]?.integer }
            controls[ref]?.control.value = value
            controls[ref]?.control.numberOfCharacters = characters
            open[held.container]?.controls[index].value = value
            open[held.container]?.controls[index].numberOfCharacters = characters
            if let value { emit(.value(control: ref, kind: held.control.kind, value: value)) }
            if let container = open[held.container] { try observe(container, opener: nil) }
        }
        let rewalked: [AXUIElement: Set<NSAccessibility.Notification>] = marked.filter { element, names in
            !names.isDisjoint(with: invalidatingNotifications) || (names.contains(.valueChanged) && !restated.contains(element))
        }
        let touched: Set<Int> = Set(
            try rewalked.keys.map { element throws(AutomationError) -> Int? in
                guard let rooted = table[element].flatMap({ id in owners[id] }).flatMap({ ref in root(of: locators[ref]) }) else {
                    return try readAvailable(element).flatMap { read in read.values[.window]?.element ?? read.values[.topLevelUIElement]?.element }
                }
                return rooted
            }.compactMap(\.self)
        )
        let selectedWindow: Bool = marked.values.contains { names in !names.isDisjoint(with: windowSelectionNotifications) }
        let refocused: Bool = marked.values.contains { names in names.contains(.focusedUIElementChanged) }
        if windowsChanged || marked.isEmpty || selectedWindow || refocused || !rewalked.isEmpty {
            let app = try application()
            windowsChanged = false
            if let element = app.values[.focusedUIElement]?.element, element != focused {
                focused = element
                if let control = owners[element], let held = controls[control] { emit(.focused(control: control, kind: held.control.kind)) }
            }
            let windows: Set<Int> = Set(app.values[.windows]?.elements ?? [])
            let known: Set<Int> = Set(open.values.filter { container in container.parent == nil && container.kind != .menu }.compactMap { container in located[container.ref] })
            let selected: [Int] = selectedWindow ? [NSAccessibility.Attribute.mainWindow, .focusedWindow].compactMap { attribute in app.values[attribute]?.element }.filter(windows.contains) : []
            let full: Set<Int> = touched.union(windows.subtracting(known)).union(selected)
            if windows != known || !full.isEmpty { _ = try merged(try snapshot(of: app, full: full)) }
        }
        for (element, names) in marked where names.contains(.uiElementDestroyed) {
            guard let id = table.removeValue(forKey: element) else { continue }
            handles[id] = nil
            owners.removeValue(forKey: id)
        }
    }

    // --- [EXECUTION_AND_OBSERVATION]

    package func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(AutomationError) -> ActivationState {
        let subject = "activating \(instance.displayName)"
        let ahead: Bool = instance.isActive
        let activations: AsyncStream<Message> = messages()
        let frontPID: pid_t = try ProcessSerial.frontProcess() ?? instance.process.pid
        let front = try Result { () throws(ApplicationError) in try RunningApplication.all { app in app.processIdentifier == frontPID }.first }
            .mapError(AutomationError.init)
            .get()
        if !ahead {
            guard instance.activate() else { throw AutomationError(subject: subject, reason: .refused) }
        }
        let seen: Void? = if ahead { () } else { try await next({ change in change[case: \.frontmost] == true ? () : nil }, in: activations, clock: clock) }
        if seen == nil { throw AutomationError(subject: subject, reason: .unanswered) }
        if !ahead, let front, front != instance { _ = front.activate() }
        return ahead ? .foreground : .restored(back: front != nil && front != instance)
    }

    func reveal() -> Bool? {
        guard instance.isHidden else { return nil }
        revealing = true
        return instance.unhide()
    }

    func consent() async {
        let process: pid_t = instance.process.pid
        let read: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: false)
        let answer: OSStatus = await NSAppleEventDescriptor(processIdentifier: process).consent(to: AEEventClass(kAECoreSuite), AEEventID(kAEGetData), asking: true)
        emit(.consenting(granted: read == noErr ? true : (answer == noErr ? true : (answer == OSStatus(errAEEventNotPermitted) ? false : nil))))
    }

    func forgetArrangement(of number: CGWindowID) {
        windowLedger = windowLedger.removing(number)
        stashLedger = stashLedger.clearingPersistedCommand(for: number)
        motionCoordinator.cancel(windowID: number)
        arrangementWindows.removeValue(forKey: number)
    }

    nonisolated func next<Matched: Sendable>(
        _ match: @escaping @Sendable (InstanceEvent.Change) -> Matched?,
        in stream: AsyncStream<Message>,
        clock: some Clock<Duration>,
    ) async throws(AutomationError) -> Matched? {
        let subject = "waiting on \(instance.displayName)"
        let found: Matched?? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(AutomationError) -> Matched? in
            var replayed: Int = .min
            for await message in stream {
                switch message {
                    case .event(let event):
                        if event.sequence > replayed, let matched = match(event.change) { return matched }
                        replayed = max(replayed, event.sequence)
                    case .failure(let failure): throw failure
                    case .state(.failed(let failure)): throw failure
                    case .state(.exited): throw AutomationError(subject: subject, reason: .system(.noSuchProcess))
                    case .state, .observation: continue
                }
            }
            return nil
        }
        return found.flatMap(\.self)
    }

    func placements() -> [Int: CGWindowID] {
        Dictionary(open.values.compactMap { container in container.window.map { window in (container.ref, window) } }) { first, _ in first }
    }

    func evidence(of change: InstanceEvent.Change, target: ActionTarget) -> ActionStep.StepOutcome.Evidence? {
        let windowed = { (number: CGWindowID?) -> Bool in
            target.window.map { expected in number == expected || self.rows.first { row in row.number == number }?.parent == expected } ?? true
        }
        let inside = { (container: Int) -> Bool in windowed(self.open[container]?.window ?? target.placed[container]) }
        let owned = { (control: Int) -> Bool in self.controls[control].map { held in inside(held.container) } == true }
        let shown = { (container: Int, kind: Container.Kind) -> Bool in inside(container) || kind == .menu }
        return switch change {
            case .value(let control, _, _) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .value)
            case .selection(let control, _, _) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .selection)
            case .title(let control) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .title)
            case .expanded(let control) where target.control == control || owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .expanded)
            case .focused(let control, _) where owned(control):
                ActionStep.StepOutcome.Evidence(ref: control, change: .focused)
            case .opened(let container, let kind, _, _, _) where shown(container, kind),
                .prompting(let container, let kind, _, _, _, _, _, _, _, _) where shown(container, kind):
                ActionStep.StepOutcome.Evidence(ref: container, change: .opened)
            case .closed(let container, let kind, _, _) where shown(container, kind):
                ActionStep.StepOutcome.Evidence(ref: container, change: .closed)
            case .window(.shown, let window), .window(.created, let window), .window(.destroyed, let window):
                windowed(window.number) ? ActionStep.StepOutcome.Evidence(ref: nil, change: .window) : nil
            case .moved(let container, let kind, _) where shown(container, kind):
                ActionStep.StepOutcome.Evidence(ref: container, change: .window)
            default: nil
        }
    }

    func pictured(_ control: Int?, in window: CGWindowID?) -> Int? {
        let held: (control: Control, container: Int)? = control.flatMap { ref in controls[ref] }
        let reached: Container? = held.flatMap { held in open[held.container] } ?? control.flatMap { ref in open[ref] }
        let hollow: Container? = open.values.first { container in container.opaque && container.window != nil && container.window == window }
        return switch (held, reached) {
            case (.some(let held), .some(let container)) where container.kind == .menu: held.container
            case (.some(let held), .some(let container)) where container.opaque: held.container
            case (_, _): hollow?.ref ?? held?.control.ref
        }
    }

    @concurrent
    nonisolated static func press(_ element: AXUIElement, action: NSAccessibility.Action) async throws(AutomationError) -> AXError {
        _ = element.setMessagingTimeout(Float(messagingTimeout / 2 / .seconds(1)))
        let answer = element.performAction(action)
        _ = element.setMessagingTimeout(0)
        return answer
    }

    func pressing(_ ref: Int?) {
        pressed = ref.flatMap { ref in controls[ref] }
    }

    nonisolated func step<Value: Sendable, Failure: Error>(_ body: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value {
        await hold(1)
        let outcome: Result<Value, Failure> = await Self.$stepping.withValue(true) { await Result(catching: body) }
        await hold(-1)
        return try outcome.get()
    }

    private func hold(_ change: Int) {
        steps.running += change
        if change > 0 { stepWindows.removeAll() }
        if steps.running == 0 {
            register()
            for waiter in exchange(&steps.waiting, with: []) { waiter.resume() }
        }
    }

    func invalidate(window number: CGWindowID) {
        let ref: Int? = open.values.first { container in container.window == number }?.ref
        if let ref { scrolled.insert(ref) }
    }

    func perform<Value: Sendable>(on ref: Int?, _ body: @Sendable (AXUIElement?) throws(AutomationError) -> Value) async throws(AutomationError) -> Value {
        let element: AXUIElement? = if let ref { try await resolve(ref) } else { nil }
        return try body(element)
    }

    func faults(since began: Date) async -> Result<[LogEntry], DiagnosticError> {
        await Result { () async throws(DiagnosticError) in
            try await LogEntry.history(of: .process(instance.process), since: began, limit: .max, levels: [.fault])
        }
    }

    func documents() -> [CGWindowID: URL] {
        Dictionary(open.values.compactMap { container in container.window.flatMap { window in container.document.map { url in (window, url) } } }) { first, _ in first }
    }

    func addOpenCommandDocuments(_ documents: [URL]) {
        openCommandDocuments.append(contentsOf: documents)
    }

    var documentFiles: [URL] {
        openCommandDocuments.union(open.values.compactMap(\.document)).elements.filter(\.isFileURL)
    }

    package nonisolated func execute(
        arguments: [String: AppleEventValue],
        dictionaries: ScriptingDictionaries,
    ) async throws(AutomationError) -> (value: Result<AppleEventValue, AutomationError>, written: Result<[URL], AutomationError>) {
        guard let url = instance.bundleURL else { throw AutomationError(subject: instance.displayName, reason: .absent) }
        let installation = try Result { () throws(ApplicationError) in try Installation(at: url) }
            .mapError(AutomationError.init)
            .get()
        let dictionary = try await dictionaries.dictionary(of: installation)
        let pid = instance.process.pid
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(AutomationError) in
            try await ForegroundGrant.shared.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async throws(AggregateError<AppleEventError>) in try await dictionary.send(nil, arguments: arguments, target: NSAppleEventDescriptor(processIdentifier: pid)) },
            )
        }
        let subject = instance.displayName
        let reply: Result<AppleEventValue, AutomationError> = hold.value.mapError { failures in
            let wrapped: [AutomationError] = failures.errors.map { error in AutomationError(subject: subject, reason: .event(error)) }
            return wrapped.count > 1 ? AutomationError(subject: subject, reason: .attempts(wrapped)) : wrapped[0]
        }
        return (hold.released.map(Result.failure) ?? reply, written.mapError { error in AutomationError(subject: instance.displayName, cause: error) })
    }
}
