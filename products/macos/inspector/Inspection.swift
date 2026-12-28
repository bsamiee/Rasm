internal import Accessibility
internal import AccessibilityControl
internal import AppKit
internal import ApplicationServices.HIServices
internal import Applications
internal import Concurrency
internal import CoreGraphics
internal import Foundation
internal import Interface
internal import Observation
internal import Privacy
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class Inspection {
    struct ExitTarget: Equatable {
        let processes: Set<ProcessInstance>
        let source: UUID
    }

    enum Notice {
        case failure(String)
        case copied(String)

        var text: String {
            switch self {
            case .failure(let text), .copied(let text): text
            }
        }
    }

    private static let timeout: Duration = .seconds(2)
    private static let observationTimeout: Duration = .milliseconds(500)

    private(set) var applications: [RunningApplication] = []
    private(set) var access = UUID()
    private(set) var permission = Permission.accessibility
    private(set) var host: ProcessInstance?
    private(set) var source = UUID()
    private(set) var notice: Notice?
    private(set) var details = ElementInspection()
    private(set) var focusIssue: String?
    private(set) var destroyed: Set<Element> = []
    private(set) var selection = UUID()
    private(set) var directedSelection: UUID?
    private(set) var selected: Row.ID?
    private(set) var outline = Outline<Row>([])
    @ObservationIgnored private var hovered: Row.ID?
    let highlight = ElementHighlight()
    private(set) var expanded: Set<Row.ID> = []
    private(set) var tracking: UUID?
    var highlights = false {
        didSet {
            hovered = nil
            displayChanged()
        }
    }
    var followsFocus: Bool {
        get { tracking != nil }
        set {
            (pendingFocus, focusIssue) = (nil, nil)
            (tracking, notice) = newValue ? (UUID(), nil) : (nil, notice)
            endHover()
        }
    }

    private var work: (id: UUID, task: Task<Void, Never>, pick: ClosedRange<Date>?)?
    private var grants: Set<Permission> = []
    @ObservationIgnored private var pendingFocus: Element?
    private var registrations: [Element: String] = [:]
    private(set) var change: (name: NSAccessibility.Notification, received: ContinuousClock.Instant)?
    @ObservationIgnored private var client: AccessibilityClient?
    @ObservationIgnored private var applicationChanges: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var minimizedWindow = false
    private var containingWindow: WindowOwner = .unresolved

    var busy: Bool { work != nil }
    var pickInterval: ClosedRange<Date>? { work?.pick }
    var unrestricted: Bool { grants.contains(.accessibility) }
    var allowed: Bool { unrestricted || grants.contains(permission) }
    var pointerScope: ProcessInstance? { unrestricted ? nil : host }
    var observation: String? {
        let messages = [containingWindow.issue].compactMap(\.self) + registrations.values.sorted()
        return switch row {
        case let item? where destroyed.contains(item.element): "Element removed. Live reads are unavailable."
        case .some where removed: "Containing window closed. Live reads are unavailable."
        default: messages.isEmpty ? nil : messages.joined(separator: "\n")
        }
    }
    var application: RunningApplication? { applications.first { $0.process == host } }
    var root: Row? { outline.rows.first?.item }
    var row: Row? { selected.flatMap { outline[$0]?.item } }
    var sample: Hierarchy<Element>? { row?.capture?.graph }
    var exitTarget: ExitTarget { ExitTarget(processes: Set([host, root?.element.process, row?.element.process, containingWindow.element?.process].compactMap(\.self)), source: source) }
    var limitReached: Bool { outline.rows.count >= HierarchyCapture.rowLimit }
    var removed: Bool { row.map { destroyed.contains($0.element) } == true || containingWindow.element.map(destroyed.contains) == true }
    var canRead: Bool { allowed && !removed && sample != nil }
    private var reloadable: Row? { allowed && !busy && !removed ? row : nil }
    var canReload: Bool { reloadable != nil }

    private func present(_ notice: Notice) {
        self.notice = notice
        AccessibilityNotification.Announcement(notice.text).post()
    }

    // --- [APPLICATIONS]

    func reloadApplications() { applicationChanges?.yield() }

    @concurrent private nonisolated static func runningApplications() async throws(ApplicationError) -> [RunningApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let running = try await RunningApplication.all { candidate in candidate.processIdentifier != ownPID && (candidate.activationPolicy == .regular || candidate.activationPolicy == .accessory) }
        return running.sorted { left, right in left.displayName.localizedStandardCompare(right.displayName) == .orderedAscending }
    }

    private func followApplications(ownedBy owner: AccessibilityClient) async {
        let (changes, update) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        applicationChanges = update
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) { _, _ in update.yield() }
        defer { observation.invalidate() }
        await changes.forEach { _ in
            let running = await Result(catching: Self.runningApplications)
            switch running {
            case _ where client !== owner || Task.isCancelled: return
            case .success(let current): applications = current
            case .failure(let error): notice = .failure(String(describing: error))
            }
        }
    }

    func foreground() {
        access = UUID()
        reloadApplications()
    }

    @concurrent nonisolated func followAccess(_ token: UUID) async {
        let permissions: Set<Permission> = [.accessibility, await permission]
        do throws(PrivacyError) { try await Permission.changes(of: permissions).forEach { statuses in await self.applyAccess(statuses, for: token) } } catch {
            await applyAccess(Dictionary(uniqueKeysWithValues: permissions.map { ($0, $0.status()) }), for: token)
        }
    }

    private func applyAccess(_ statuses: [Permission: Permission.Status], for token: UUID) {
        let next = Set(statuses.filter { $0.value == .granted }.keys)
        let update: (() -> Void)?
        switch host {
        case _ where token != access || client == nil || Task.isCancelled: return
        case let process where !next.contains(.accessibility) && !next.contains(permission): update = allowed || root != nil || busy ? { self.reset(to: nil, host: process) } : nil
        case let process? where root == nil && !busy || unrestricted && !next.contains(.accessibility): update = { self.open(process) }
        default: update = nil
        }
        grants = next
        update?()
    }

    func open(_ process: ProcessInstance?) {
        switch (process, client) {
        case (let process?, let client?) where unrestricted || process == host && allowed:
            do throws(AccessibilityError) { reset(to: try client.application(process), host: process) } catch {
                reset(to: nil, host: process)
                present(.failure(String(describing: error.cause)))
            }
        default: reset(to: nil, host: process)
        }
    }

    func stop() {
        highlights = false
        reset(to: nil, host: nil)
    }

    // --- [SELECTION]

    func focus() {
        switch (host, client) {
        case (let host?, let client?) where allowed:
            find(host: host) { () async throws(AccessibilityError) in try await client.application(host).focusedUIElement(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func pick() {
        switch client {
        case let client? where allowed:
            let scope = pointerScope
            let delay: Duration = .seconds(3)
            let start = Date.now
            AccessibilityNotification.Announcement("Move the pointer over the element to inspect. Sampling in \(Int(delay / .seconds(1))) seconds.").post()
            find(host: scope, pick: start...start.addingTimeInterval(delay / .seconds(1))) { () async throws(AccessibilityError) -> Element? in
                do { try await Task.sleep(for: delay) } catch { throw .cancelled }
                switch CGEvent(source: nil)?.location {
                case let point?:
                    let origin = try scope.map { process throws(AccessibilityError) in try client.application(process) } ?? client.systemWide
                    let hit = try await origin.withMessagingTimeout(Self.timeout).element(at: point, priority: .high)
                    switch hit?.applicationProcess?.pid {
                    case ProcessInfo.processInfo.processIdentifier?: return nil
                    default: return hit
                    }
                case nil: return nil
                }
            }
        default: return
        }
    }

    func parent(for token: UUID) {
        let entry = selected.flatMap { outline[$0] }
        switch (entry, entry?.parent) {
        case _ where token != selection || busy: return
        case (_, let parent?): direct(parent)
        case (let entry?, nil) where !removed: find(host: host) { () async throws(AccessibilityError) in try await entry.item.element.parent(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func select(_ id: Row.ID?, directed: Bool = false) {
        switch id {
        case let id? where outline[id] == nil: return
        default:
            followsFocus = false
            notice = nil
            choose(id)
            directedSelection = directed ? selection : nil
        }
    }

    func direct(_ id: Row.ID) { select(id, directed: true) }

    func takeDirection(_ token: UUID?) -> Row.ID? { token == selection && token == directedSelection && !Task.isCancelled ? directedSelection.take().flatMap { _ in selected } : nil }

    private func choose(_ id: Row.ID?) {
        activate(id)
        capture(row.flatMap { $0.capture == nil && !$0.withheld && !removed ? $0 : nil }, explicit: false)
    }

    private func activate(_ id: Row.ID?, owner: WindowOwner = .unresolved) {
        (minimizedWindow, containingWindow) = (false, owner)
        (selection, selected, directedSelection, registrations, change, hovered) = (UUID(), id, nil, [:], nil, nil)
        details = ElementInspection()
        highlight.hide()
        work.take()?.task.cancel()
        expanded.formUnion(id.map { Array(outline.ancestors(of: $0)) } ?? [])
    }

    private func reset(to element: Element?, host: ProcessInstance?) {
        followsFocus = false
        notice = nil
        switch host {
        case self.host: break
        default:
            grants = grants.intersection([.accessibility])
            let identifier = applications.first { $0.process == host }?.bundleIdentifier
            permission = AccessibilityClient.permission(for: identifier.map { [$0] } ?? [])
            access = UUID()
        }
        (source, self.host, expanded, destroyed) = (UUID(), host, [], [])
        outline = Outline(element.map { [Row(.init(element: $0, relationship: nil, slot: 0))] } ?? []) { _ in [] }
        choose(root?.id)
    }

    private func find(host: ProcessInstance?, pick: ClosedRange<Date>? = nil, _ resolve: @escaping @MainActor () async throws(AccessibilityError) -> Element?) {
        followsFocus = false
        highlight.hide()
        request(pick: pick, resolve) { target in
            switch target {
            case let target?: self.reveal(target, host: host)
            case nil where pick != nil: self.present(.failure("No control found. Move the pointer outside Inspector and keep it over a control until the countdown ends."))
            case nil: self.present(.failure("No accessibility element found."))
            }
        }
    }

    private func reveal(_ target: Element, host: ProcessInstance?) {
        let existing = outline.rows.first { !$0.item.isLink && $0.item.element == target }
        switch existing {
        case _ where destroyed.contains(target): present(.failure("Element removed."))
        case let current?:
            direct(current.id)
            capture(reloadable, reloading: true, explicit: false)
        case nil:
            reset(to: target, host: host ?? target.applicationProcess)
            directedSelection = selection
        }
    }

    func cancelRequest() {
        finishRequest(work?.id) { task in
            task.cancel()
            AccessibilityNotification.Announcement("Request canceled.").post()
        }
    }

    private func finishRequest(_ id: UUID?, _ apply: (Task<Void, Never>) -> Void) {
        switch work {
        case let pending? where pending.id == id:
            work = nil
            apply(pending.task)
            visibilityChanged()
            applyPendingFocus()
        default: return
        }
    }

    private func request<Value: Sendable>(
        pick: ClosedRange<Date>? = nil, explicit: Bool = true, _ read: @escaping @MainActor () async throws(AccessibilityError) -> Value, apply: @escaping @MainActor (Value) -> Void
    ) {
        work?.task.cancel()
        endHover()
        switch (explicit, notice) {
        case (false, .copied?): break
        default: notice = nil
        }
        let id = UUID()
        let task = Task {
            let outcome = await Result { () async throws(AccessibilityError) in
                try AccessibilityError.checkCancellation()
                return try await read()
            }
            self.finishRequest(Task.isCancelled ? nil : id) { _ in
                switch outcome {
                case .success(let value): apply(value)
                case .failure(let failure) where explicit: self.present(.failure(String(describing: failure.cause)))
                case .failure(let failure): self.notice = .failure(String(describing: failure.cause))
                }
            }
        }
        work = (id, task, pick)
    }

    // --- [HIERARCHY]

    func toggle(_ id: Row.ID) {
        let branch = outline[id].flatMap { !busy && $0.isBranch ? $0.item : nil }
        switch (branch, branch.flatMap { expanded.remove($0.id) }) {
        case (_, .some) where selected?.starts(with: id) == true && selected != id: select(id)
        case (nil, _), (_, .some): return
        case (let item?, nil) where destroyed.contains(item.element): return
        case (let item?, nil) where item.capture?.page != nil: expanded.insert(id)
        case (.some, nil) where limitReached: present(.failure("Hierarchy full. Open a branch as the root to continue."))
        case (let item?, nil): capture(item)
        }
    }

    func more(_ id: Row.ID, from offset: Int) {
        let item = !busy && expanded.contains(id) ? outline[id]?.item : nil
        let capacity = min(HierarchyCapture.pageSize, HierarchyCapture.rowLimit - outline.rows.count)
        switch (item, item?.capture?.page?.nextRange(limit: capacity)) {
        case (let item?, let range?) where !destroyed.contains(item.element) && offset == range.lowerBound: capture(item, children: range)
        default: return
        }
    }

    func reload() { capture(reloadable, reloading: true) }

    func openBranch(for token: UUID) {
        switch reloadable {
        case let row? where selection == token:
            reset(to: row.element, host: host)
            directedSelection = selection
        default: return
        }
    }

    private func firstPage(for row: Row) -> Range<Int>? {
        let page = row.capture?.page
        let capacity = HierarchyCapture.rowLimit - outline.rows.count + (page?.rows.count ?? 0)
        return !row.isLink && capacity > 0 ? 0..<min(capacity, max(HierarchyCapture.pageSize, page?.next ?? 0)) : nil
    }

    private func capture(_ target: Row?, children: Range<Int>? = nil, reloading: Bool = false, explicit: Bool = true) {
        switch (target, client) {
        case (let row?, let client?):
            let page = children ?? (explicit || row.id == root?.id || row.capture?.page != nil ? firstPage(for: row) : nil)
            request(explicit: explicit) { [destroyed] () async throws(AccessibilityError) in
                try await HierarchyCapture.read(row.element, client: client, reusing: reloading ? nil : row.capture, children: page, excluding: destroyed, timeout: Self.timeout)
            } apply: { reading in
                self.reconcile(reading.previews, replacing: (row.id, reading.capture), reloading: reloading)
                let announcement = explicit ? AccessibilityNotification.Announcement(self.notice?.text ?? "Hierarchy updated.") : nil
                announcement?.post()
            }
        default: return
        }
    }

    private func reconcile(_ previews: [Element: Result<ElementSnapshot<Element>, AccessibilityError>], replacing replacement: (id: Row.ID, capture: HierarchyCapture)? = nil, reloading: Bool = false)
    {
        let next = outline.updating(previews, replacing: replacement)
        let retained = selected.flatMap { id in next[id]?.id ?? outline.ancestors(of: id).first { next[$0] != nil } }
        let invalidated = row.map { previews[$0.element] != nil && next[$0.id]?.item.withheld == true } == true
        let opened = replacement.flatMap { reading in reading.capture.page.map { _ in reading.id } }
        expanded = expanded.union(opened.map { [$0] } ?? []).filter { next[$0]?.isBranch == true }
        outline = next
        let feedback: Notice?
        switch retained.flatMap({ next[$0]?.item.preview }) {
        case _ where retained == selected && !reloading && !invalidated: return
        case .failure(let error)?: feedback = .failure(String(describing: error.cause))
        case .success(let snapshot)? where !snapshot.canDisclose: feedback = .failure("Content is protected or protection could not be determined.")
        default: feedback = notice
        }
        activate(retained)
        notice = feedback
    }

    // --- [DETAILS]

    func read(_ operation: ElementInspection.Request, for token: UUID) {
        switch (operation, row) {
        case _ where token != selection || busy: return
        case (.refresh, let row?) where row.capture == nil: reload()
        case (_, let row?) where canRead:
            followsFocus = false
            let started = ContinuousClock.now
            request { [details] () async throws(AccessibilityError) in
                try await details.reading(operation, from: row.element, timeout: Self.timeout)
            } apply: { details, evidence in
                switch evidence {
                case .success(let snapshot) where snapshot.canDisclose:
                    self.details = details
                    switch operation {
                    case .refresh where self.change.map({ $0.received < started }) == true: self.change = nil
                    default: break
                    }
                    AccessibilityNotification.Announcement("Element detail updated.").post()
                default:
                    self.reconcile([row.element: evidence])
                    AccessibilityNotification.Announcement(self.notice?.text ?? "Content withheld.").post()
                }
            }
        default: return
        }
    }

    func reveal(_ element: Element, for token: UUID) {
        let show = token == selection && canRead && !busy ? reveal(_:host:) : nil
        show?(element, host)
    }

    // --- [EXPORT]

    func copy(_ kind: HierarchyCapture.Export, for token: UUID) {
        switch sample {
        case let graph? where selection == token && !busy && allowed && (!removed || kind == .metadata):
            let revision = NSPasteboard.general.changeCount
            request { [destroyed] () async throws(AccessibilityError) in
                try await graph.export(kind, excluding: destroyed, timeout: Self.timeout)
            } apply: { withheld, payload, summary in
                switch withheld.isEmpty {
                case false where self.outline.rows.contains(where: { withheld[$0.item.element] != nil }): self.reconcile(withheld)
                default: break
                }
                switch payload {
                case _ where self.selection != token: AccessibilityNotification.Announcement(self.notice?.text ?? "Content withheld.").post()
                case .failure(let error)?: self.present(.failure(String(describing: error.cause)))
                case nil: self.present(.failure(summary))
                case .success? where NSPasteboard.general.changeCount != revision: self.present(.failure("The clipboard changed during export. Copy again to replace it."))
                case .success(let text)?:
                    let pasteboard = NSPasteboard.general
                    pasteboard.prepareForNewContents(with: .currentHostOnly)
                    self.present(pasteboard.setString(text, forType: .string) ? .copied(summary) : .failure("Could not write to the clipboard."))
                }
            }
        default: return
        }
    }

    // --- [OBSERVATION]

    func followFocus(_ token: UUID?) async {
        switch (token, host, client) {
        case (let id?, let process?, let client?) where id == tracking && allowed && !Task.isCancelled:
            do throws(AccessibilityError) {
                let application = try client.application(process).withMessagingTimeout(Self.observationTimeout)
                func locate() async throws(AccessibilityError) {
                    let focused = await Result { () async throws(AccessibilityError) in try await application.focusedUIElement(priority: .high, timeout: Self.observationTimeout) }
                    try AccessibilityError.checkCancellation()
                    switch focused {
                    case _ where id != tracking: throw .cancelled
                    case .success(let target) where target == row?.element && !removed: (pendingFocus, focusIssue) = (nil, nil)
                    case .success(let target):
                        (pendingFocus, focusIssue) = (target, nil)
                        applyPendingFocus()
                    case .failure(let failure) where failure.isAbsent: (pendingFocus, focusIssue) = (nil, "Waiting for a focused element")
                    case .failure(let failure): (pendingFocus, focusIssue) = (nil, "Unable to read focus · \(failure.cause)")
                    }
                }
                try await application.withNotifications([.focusedUIElementChanged], bufferingPolicy: .bufferingNewest(1)) { updates async throws(AccessibilityError) in
                    switch updates.registrations[.focusedUIElementChanged] ?? .failure {
                    case let status where status.isRegistrationAccepted:
                        try await locate()
                        try await updates.forEach { _ async throws(AccessibilityError) in try await locate() }
                    case let status: throw .init(status, process: process.pid)
                    }
                }
            } catch where !Task.isCancelled && id == tracking {
                followsFocus = false
                notice = .failure("Focus tracking unavailable · \(error.cause)")
            } catch { return }
        default: return
        }
    }

    private func applyPendingFocus() {
        let target = followsFocus && !busy ? pendingFocus.take() : nil
        let existing = target.flatMap { element in outline.rows.first { !$0.item.isLink && $0.item.element == element } }
        switch (target, existing) {
        case (nil, _): return
        case (let target?, _) where destroyed.contains(target): focusIssue = "Waiting for a live focused element"
        case (_, let entry?): choose(entry.id)
        case (let target?, nil) where !limitReached || outline.children(of: nil).count > 1:
            outline = outline.updating([:], focus: target)
            expanded = expanded.filter { outline[$0] != nil }
            choose(outline.children(of: nil).last)
        case (.some, nil): focusIssue = "Hierarchy full. Use Pick Focus to open the focused element."
        }
    }

    func followExit(_ target: ExitTarget) async {
        let exited = await withTaskGroup(of: ProcessInstance?.self) { group in
            target.processes.forEach { process in
                group.addTask {
                    do {
                        _ = try await process.waitForExit()
                        return process
                    } catch { return nil }
                }
            }
            defer { group.cancelAll() }
            var exits = group.compactMap { $0 }.makeAsyncIterator()
            return await exits.next(isolation: #isolation)
        }
        switch exited {
        case let process? where !Task.isCancelled && source == target.source && exitTarget.processes.contains(process):
            stop()
            notice = .failure("The inspected process exited.")
        default: return
        }
    }

    func followSelection(_ token: UUID) async {
        do throws(AccessibilityError) {
            let selected = try requireSelection(token)
            let owner = await WindowOwner.read(for: selected, timeout: Self.observationTimeout)
            try requireSelection(token)
            containingWindow = owner
            visibilityChanged()
            let subjects = Set([selected, owner.element].compactMap(\.self))
            await withDiscardingTaskGroup { group in subjects.forEach { subject in group.addTask { await self.observe(subject, selected: selected, window: subject == owner.element, token: token) } } }
        } catch { return }
    }

    private func observe(_ subject: Element, selected: Element, window: Bool, token: UUID) async {
        let geometry: [NSAccessibility.Notification] = window ? [.windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized] : [.moved, .resized]
        let names = geometry + [.uiElementDestroyed] + [NSAccessibility.Notification.titleChanged, .valueChanged, .selectedTextChanged].filter { _ in subject == selected }
        do throws(AccessibilityError) {
            try requireSelection(token)
            try await subject.withMessagingTimeout(Self.observationTimeout).withNotifications(names) { updates async throws(AccessibilityError) in
                try requireSelection(token)
                let refused = updates.registrations.filter { !$0.value.isRegistrationAccepted }.map { name, code in "\(name.rawValue) · \(AccessibilityStatus(code).name)" }.sorted()
                registrations[subject] =
                    switch (subject == selected, refused) {
                    case (true, []): "Watching for changes"
                    case (false, []): nil
                    default: "Unavailable notifications · " + refused.joined(separator: ", ")
                    }
                switch window {
                case true:
                    let minimized = try? await subject.minimized(timeout: Self.observationTimeout)
                    try requireSelection(token)
                    minimizedWindow = minimized == true
                    visibilityChanged()
                case false: break
                }
                let changes = refused.count < updates.registrations.count ? updates.filter { (try? $0.element) == $0.target }.coalesced(by: \.name, limit: 0) : nil
                try await changes?.forEach { event async throws(AccessibilityError) in
                    try requireSelection(token)
                    switch event.name {
                    case .uiElementDestroyed:
                        destroyed.insert(event.target)
                        activate(row?.id, owner: containingWindow)
                        applyPendingFocus()
                        throw .cancelled
                    case .windowMiniaturized:
                        minimizedWindow = true
                        displayChanged()
                    case .windowDeminiaturized:
                        minimizedWindow = false
                        visibilityChanged()
                    default:
                        change = (event.name, .now)
                        visibilityChanged()
                    }
                }
            }
        } catch where token == selection && !removed && !Task.isCancelled && error.cause != .cancelled {
            let label = window ? "window" : "element"
            registrations[subject] = "Unable to observe \(label) · \(error.cause)"
        } catch { return }
    }

    @discardableResult private func requireSelection(_ token: UUID) throws(AccessibilityError) -> Element {
        try AccessibilityError.checkCancellation()
        return switch row {
        case let item? where token == selection && !item.withheld && !removed: item.element
        default: throw .cancelled
        }
    }

    // --- [HIGHLIGHT]

    private var highlighted: Row? {
        switch hovered.flatMap({ outline[$0]?.item }) {
        case let preview? where preview.snapshot?.canDisclose == true && !destroyed.contains(preview.element): preview
        case _ where canRead && !minimizedWindow: row
        default: nil
        }
    }

    func hover(_ id: Row.ID, inside: Bool) {
        switch (inside, hovered) {
        case (false, id?): endHover()
        case (true, _) where highlights && !followsFocus && !busy && selected != id && hovered != id && outline[id]?.item.snapshot?.canDisclose == true:
            hovered = id
            displayChanged()
        default: return
        }
    }

    func endHover() { (hovered.take() == nil ? nil : displayChanged)?() }

    func displayChanged() {
        highlight.hide()
        visibilityChanged()
    }

    func windowChanged(_ event: WindowEvent, _: WindowState) {
        switch event {
        case .miniaturized, .willClose: highlights = false
        case .screenParametersChanged, .activeSpaceChanged: displayChanged()
        default: break
        }
    }

    func applicationVisibilityChanged(_ notification: Notification) {
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        switch application?.processIdentifier {
        case ProcessInfo.processInfo.processIdentifier? where application?.isHidden == true: highlights = false
        case let pid? where pid == host?.pid || pid == highlighted?.element.process?.pid || pid == containingWindow.element?.process?.pid: displayChanged()
        default: return
        }
    }

    private func visibilityChanged() {
        switch highlighted {
        case .some where highlights && allowed && pickInterval == nil: highlight.refresh()
        default: highlight.hide()
        }
    }

    func updateHighlight(_ token: UUID?) async {
        switch (token, highlighted) {
        case (let id?, let item?) where id == highlight.id:
            defer { highlight.finish(id) }
            let owner = item.id == hovered ? nil : containingWindow
            let evidence = await highlight.draw(id, for: item.element, owner: owner, host: host, applications: applications, timeout: Self.observationTimeout)
            switch evidence {
            case _ where id != highlight.id || Task.isCancelled: return
            case let snapshot? where !snapshot.canDisclose:
                highlight.hide()
                reconcile([snapshot.id: .success(snapshot)])
                endHover()
            case .some where item.id == hovered:
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                (id == highlight.id ? endHover : nil)?()
            case nil where item.id == hovered: endHover()
            default: break
            }
        default: return
        }
    }

    // --- [WINDOW]

    func run() async {
        await AccessibilityClient.withClient { client in
            switch self.client {
            case nil where !Task.isCancelled:
                self.client = client
                access = UUID()
                await followApplications(ownedBy: client)
                let finish = self.client === client ? close : nil
                finish?()
            default: return
            }
        }
    }

    func close() {
        client.take()?.close()
        applicationChanges.take()?.finish()
        grants = []
        notice = nil
        stop()
    }
}
