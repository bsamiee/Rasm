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
    private(set) var allowed = false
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
    private(set) var highlightID: UUID?
    private(set) var expanded: Set<Row.ID> = []
    var highlights = false
    var followsFocus = false {
        didSet {
            switch followsFocus {
            case false: (pendingFocus, focusIssue) = (nil, nil)
            case true: break
            }
        }
    }

    private var work: (id: UUID, task: Task<Void, Never>, pick: ClosedRange<Date>?)?
    private var pendingFocus: (process: ProcessInstance, element: Element, anchor: Element?)?
    private var registrations: [Element: String] = [:]
    private var change: NSAccessibility.Notification?
    @ObservationIgnored private var client: AccessibilityClient?
    @ObservationIgnored private var applicationChanges: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var highlight = ElementHighlight()
    private var minimizedWindow = false
    private var containingWindow: WindowOwner = .unresolved

    var busy: Bool { work != nil }
    var pickInterval: ClosedRange<Date>? { work?.pick }
    var followedProcess: ProcessInstance? {
        switch host {
        case let process? where followsFocus && allowed: process
        default: nil
        }
    }
    var observation: String? {
        let messages = [change.map { "Latest change · " + $0.rawValue }, containingWindow.issue].compactMap(\.self) + registrations.values.sorted()
        return switch (removed, messages.isEmpty) {
        case (true, _): "Element removed. Live reads are unavailable."
        case (false, true): nil
        case (false, false): messages.joined(separator: "\n")
        }
    }
    var application: RunningApplication? { applications.first { $0.process == host } }
    var root: Row? { outline.rows.first?.item }
    var row: Row? { selected.flatMap { outline[$0]?.item } }
    var sample: Hierarchy<Element>? { row?.capture?.graph }
    var exitTarget: ExitTarget { ExitTarget(processes: Set([host, root?.element.process, row?.element.process].compactMap(\.self)), source: source) }
    var limitReached: Bool { outline.rows.count >= HierarchyCapture.rowLimit }
    var removed: Bool { row.map { destroyed.contains($0.element) } == true || containingWindow.element.map(destroyed.contains) == true }
    var canRead: Bool { !removed && sample != nil }
    var canReload: Bool { row != nil && !busy && !removed }

    private func present(_ notice: Notice) {
        self.notice = notice
        AccessibilityNotification.Announcement(notice.text).post()
    }

    // --- [APPLICATIONS]

    func reloadApplications() { applicationChanges?.yield() }

    private func followApplications(ownedBy owner: AccessibilityClient) async {
        let (changes, update) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        applicationChanges = update
        let observation = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) { _, _ in update.yield() }
        defer { observation.invalidate() }
        await changes.forEach { _ in
            do {
                let running = try await RunningApplication.all { candidate in
                    candidate.processIdentifier != ProcessInfo.processInfo.processIdentifier && (candidate.activationPolicy == .regular || candidate.activationPolicy == .accessory)
                }
                try Task.checkCancellation()
                switch self.client {
                case let client? where client === owner: applications = running.sorted { left, right in left.displayName.localizedStandardCompare(right.displayName) == .orderedAscending }
                default: return
                }
            } catch where !Task.isCancelled && self.client === owner { notice = .failure(String(describing: error)) } catch { return }
        }
    }

    func accessChanged() { applyAccess(AccessibilityClient.permission().status() == .granted) }

    private func followAccess(ownedBy owner: AccessibilityClient) async {
        let permission = AccessibilityClient.permission()
        do {
            try await Permission.changes(of: [permission]).compactMap { changes in changes[permission] }.forEach { status in
                try Task.checkCancellation()
                switch self.client {
                case let client? where client === owner: self.applyAccess(status == .granted)
                default: throw CancellationError()
                }
            }
        } catch where !Task.isCancelled && client === owner { accessChanged() } catch {}
    }

    private func applyAccess(_ granted: Bool) {
        let lost = allowed && !granted
        allowed = granted
        switch (lost, granted, host, root) {
        case (true, _, _, _): reset(to: nil, host: host)
        case (_, true, let process?, nil) where !busy: open(process)
        default: break
        }
    }

    func open(_ process: ProcessInstance?) {
        followsFocus = false
        notice = nil
        switch (process, client) {
        case (let process?, let client?) where allowed:
            do throws(AccessibilityError) { reset(to: try client.application(process), host: process) } catch {
                reset(to: nil, host: process)
                present(.failure(String(describing: error.cause)))
            }
        default: reset(to: nil, host: process)
        }
    }

    // --- [SELECTION]

    func focus() {
        followsFocus = false
        switch (host, client) {
        case (let host?, let client?): find(host: host) { () async throws(AccessibilityError) in try await client.application(host).focusedUIElement(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func pick() {
        switch client {
        case let client?:
            followsFocus = false
            hideHighlight()
            let delay: Duration = .seconds(3)
            let start = Date.now
            AccessibilityNotification.Announcement("Move the pointer over the element to inspect. Sampling in \(Int(delay / .seconds(1))) seconds.").post()
            find(host: nil, pick: start...start.addingTimeInterval(delay / .seconds(1))) { () async throws(AccessibilityError) -> Element? in
                do { try await Task.sleep(for: delay) } catch { throw .cancelled }
                switch CGEvent(source: nil)?.location {
                case let point?:
                    let hit = try await client.systemWide.withMessagingTimeout(Self.timeout).element(at: point, priority: .high)
                    return switch hit?.process?.pid {
                    case ProcessInfo.processInfo.processIdentifier: nil
                    default: hit
                    }
                case nil: return nil
                }
            }
        case nil: return
        }
    }

    func parent() {
        let entry = selected.flatMap { outline[$0] }
        switch (entry, entry?.parent) {
        case (_, let parent?): select(parent, directed: true)
        case (let entry?, nil) where !removed: find(host: host) { () async throws(AccessibilityError) in try await entry.item.element.parent(priority: .high, timeout: Self.timeout) }
        default: return
        }
    }

    func select(_ id: Row.ID?, directed: Bool = false) {
        switch id {
        case let id? where outline[id] == nil: return
        default:
            pendingFocus = nil
            activate(id)
            switch directed {
            case true: directedSelection = selection
            case false: break
            }
        }
        switch row {
        case let row? where row.capture == nil && !row.withheld && !removed:
            let children: Range<Int>? =
                switch row.id == root?.id {
                case true: firstPage(for: row)
                case false: nil
                }
            capture(row, children: children, explicit: false)
        default: return
        }
    }

    private func activate(_ id: Row.ID?) {
        (minimizedWindow, containingWindow) = (false, .unresolved)
        (selection, selected, registrations, change) = (UUID(), id, [:], nil)
        details = ElementInspection()
        hideHighlight()
        work.take()?.task.cancel()
        expanded.formUnion(id.map { Array(outline.ancestors(of: $0)) } ?? [])
    }

    private func reset(to element: Element?, host: ProcessInstance?) {
        followsFocus = followsFocus && element != nil && host == self.host
        (source, self.host, expanded, destroyed) = (UUID(), host, [], [])
        outline = Outline(element.map { [Row(.init(element: $0, relationship: nil, slot: 0))] } ?? []) { _ in [] }
        select(root?.id)
    }

    private func find(host: ProcessInstance?, pick: ClosedRange<Date>? = nil, _ resolve: @escaping @MainActor () async throws(AccessibilityError) -> Element?) {
        request(pick: pick, resolve) { target in
            switch target {
            case let target?: self.reveal(target, host: host, directed: true)
            case nil: self.present(.failure("No accessibility element found."))
            }
        }
    }

    private func reveal(_ target: Element, host: ProcessInstance?, directed: Bool = false) {
        switch destroyed.contains(target) {
        case true:
            present(.failure("Element removed."))
            return
        case false: break
        }
        switch row {
        case let current? where current.element == target: select(current.ancestor ?? current.id)
        default:
            switch outline.rows.first(where: { entry in entry.item.element == target && !entry.item.isLink }) {
            case let existing?: select(existing.id)
            case nil: reset(to: target, host: host)
            }
        }
        switch directed {
        case true: directedSelection = selection
        case false: break
        }
    }

    func cancelRequest() {
        switch work.take() {
        case let request?:
            request.task.cancel()
            AccessibilityNotification.Announcement("Request canceled.").post()
            visibilityChanged()
            applyPendingFocus()
        case nil: break
        }
    }

    private func request<Value: Sendable>(
        pick: ClosedRange<Date>? = nil, explicit: Bool = true, _ read: @escaping @MainActor () async throws(AccessibilityError) -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) {
        work?.task.cancel()
        switch explicit {
        case true: notice = nil
        case false: break
        }
        let id = UUID()
        let task = Task {
            let outcome = await Result { () async throws(AccessibilityError) in
                try AccessibilityError.checkCancellation()
                return try await read()
            }
            switch self.work?.id {
            case id? where !Task.isCancelled:
                self.work = nil
                switch outcome {
                case .success(let value): apply(value)
                case .failure(let failure) where explicit: self.present(.failure(String(describing: failure.cause)))
                case .failure(let failure): self.notice = .failure(String(describing: failure.cause))
                }
                self.visibilityChanged()
                self.applyPendingFocus()
            default: return
            }
        }
        work = (id, task, pick)
    }

    // --- [HIERARCHY]

    func toggle(_ id: Row.ID) {
        switch outline[id] {
        case let entry? where entry.isBranch && !busy:
            switch expanded.remove(id) {
            case .some where selected?.starts(with: id) == true && selected != id: select(id)
            case .some: return
            case nil where destroyed.contains(entry.item.element): return
            case nil where entry.item.capture?.page == nil: capture(entry.item, children: firstPage(for: entry.item))
            case nil: expanded.insert(id)
            }
        default: return
        }
    }

    func more(_ id: Row.ID) {
        let item = outline[id]?.item
        let range = item?.capture?.page?.nextRange(limit: min(HierarchyCapture.pageSize, HierarchyCapture.rowLimit - outline.rows.count))
        switch (item, range) {
        case (let row?, let range?) where !busy && expanded.contains(id) && !destroyed.contains(row.element): capture(row, children: range)
        default: return
        }
    }

    func reload() {
        switch row {
        case let row? where canReload: capture(row, children: firstPage(for: row), reloading: true)
        default: return
        }
    }

    private func firstPage(for row: Row) -> Range<Int>? {
        let page = row.capture?.page
        let capacity = HierarchyCapture.rowLimit - outline.rows.count + (page?.rows.count ?? 0)
        return switch row.isLink {
        case true: nil
        case false: 0..<min(capacity, max(HierarchyCapture.pageSize, page?.next ?? 0))
        }
    }

    private func capture(_ row: Row, children: Range<Int>?, reloading: Bool = false, explicit: Bool = true) {
        switch client {
        case let client?:
            let cached: HierarchyCapture? =
                switch reloading {
                case true: nil
                case false: row.capture
                }
            request(explicit: explicit) { [destroyed] () async throws(AccessibilityError) in
                try await HierarchyCapture.read(row.element, client: client, reusing: cached, children: children, excluding: destroyed, timeout: Self.timeout)
            } apply: { reading in
                self.reconcile(reading.previews, replacing: (row.id, reading.capture), reloading: reloading)
                switch explicit {
                case true: AccessibilityNotification.Announcement(self.notice?.text ?? "Hierarchy updated.").post()
                case false: break
                }
            }
        case nil: return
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
        switch retained {
        case selected where !reloading && !invalidated: return
        default:
            activate(retained)
            switch row?.preview {
            case .failure(let error)?: notice = .failure(String(describing: error.cause))
            case .success(let snapshot)? where !snapshot.canDisclose: notice = .failure("Content is protected or protection could not be determined.")
            default: return
            }
        }
    }

    // --- [DETAILS]

    func read(_ operation: ElementInspection.Request) {
        switch (operation, row) {
        case (.refresh, let row?) where row.capture == nil: reload()
        case (_, let row?) where canRead:
            request { [details] () async throws(AccessibilityError) in
                try await details.reading(operation, from: row.element, timeout: Self.timeout)
            } apply: { details, evidence in
                switch evidence {
                case .success(let snapshot) where snapshot.canDisclose:
                    self.followsFocus = false
                    self.details = details
                    AccessibilityNotification.Announcement("Element detail updated.").post()
                default:
                    self.reconcile([row.element: evidence])
                    _ = self.notice.map { AccessibilityNotification.Announcement($0.text).post() }
                }
            }
        default: return
        }
    }

    func reveal(_ element: Element) {
        reveal(element, host: host, directed: true)
    }

    // --- [EXPORT]

    func copyXML(_ content: Hierarchy<Element>.XMLContent) -> Bool {
        switch sample {
        case let graph? where canRead || content == .metadata:
            do throws(AccessibilityError) {
                switch try copy(graph.xml(content)) {
                case true: present(.copied("Copied captured XML.")); return true
                case false: present(.failure("Could not copy the sample to the clipboard.")); return false
                }
            } catch {
                present(.failure(String(describing: error.cause)))
                return false
            }
        default: return false
        }
    }

    func copyBranchXML() {
        let request = Hierarchy<Element>.Request(
            attributes: [.role, .position, .size, .enabled, .focused, .selected, .expanded], maxDepth: 2, maxArrayCount: HierarchyCapture.pageSize, timeout: Self.timeout,
            excludingProtectedContent: true)
        switch row {
        case let row? where canRead:
            self.request { [destroyed] () async throws(AccessibilityError) in
                let graph = try await row.element.hierarchy(request, allowing: { !destroyed.contains($0) })
                return try await graph.branchXML()
            } apply: { withheld, xml, summary in
                switch withheld.isEmpty {
                case false where self.outline.rows.contains(where: { withheld[$0.item.element] != nil }): self.reconcile(withheld)
                default: break
                }
                switch xml {
                case _ where self.selected != row.id || !self.canRead: return
                case .success(let text) where self.copy(text): self.present(.copied(summary))
                case .success: self.present(.failure("Could not copy the branch to the clipboard."))
                case .failure(let failure): self.present(.failure(String(describing: failure.cause)))
                }
            }
        default: return
        }
    }

    private func copy(_ text: String) -> Bool {
        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
        return NSPasteboard.general.setString(text, forType: .string)
    }

    // --- [OBSERVATION]

    func followFocus(_ process: ProcessInstance?) async {
        switch (process, client) {
        case (let process?, let client?) where process == followedProcess && !Task.isCancelled:
                focusIssue = nil
            do throws(AccessibilityError) {
                let application = try client.application(process).withMessagingTimeout(Self.observationTimeout)
                func locate() async throws(AccessibilityError) {
                    let focused = await Result { () async throws(AccessibilityError) in try await application.focusedUIElement(priority: .high, timeout: Self.timeout) }
                    try AccessibilityError.checkCancellation()
                    switch focused {
                    case _ where process != followedProcess: throw .cancelled
                    case .success(let target):
                        focusIssue = nil
                        switch row?.element {
                        case target? where !removed: pendingFocus = nil
                        default:
                            let loaded = Set(outline.rows.lazy.filter { !$0.item.isLink }.map(\.item.element))
                            let anchor = await loadedAncestor(of: target, among: loaded)
                            try AccessibilityError.checkCancellation()
                            switch process {
                            case followedProcess?:
                                pendingFocus = (process, target, anchor)
                                applyPendingFocus()
                            default: throw .cancelled
                            }
                        }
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
            } catch where !Task.isCancelled && process == followedProcess {
                followsFocus = false
                notice = .failure("Focus tracking unavailable · \(error.cause)")
            } catch { return }
        default: return
        }
    }

    private func loadedAncestor(of target: Element, among loaded: Set<Element>) async -> Element? {
        let timeout = Self.observationTimeout
        return await Task.withDeadline(in: timeout) {
            let ancestors = target.withMessagingTimeout(timeout).traverse(through: .parent, includingRoot: true, budget: 12).compactMap { event -> Element? in
                switch event {
                case .element(let element, _) where loaded.contains(element): element
                default: nil
                }
            }
            var matches = ancestors.makeAsyncIterator()
            return try? await matches.next(isolation: #isolation)
        } ?? nil
    }

    private func applyPendingFocus() {
        switch busy {
        case true: return
        case false: break
        }
        switch pendingFocus.take() {
        case let focus? where focus.process == followedProcess && !destroyed.contains(focus.element):
            let loaded = outline.rows.first { !$0.item.isLink && $0.item.element == focus.element }
            let ancestor = focus.anchor.flatMap { anchor in outline.rows.first { !$0.item.isLink && $0.item.element == anchor && !destroyed.contains(anchor) } }
            switch (loaded, ancestor) {
            case (let entry?, _): select(entry.id)
            case (nil, let ancestor?):
                switch ancestor.id {
                case selected?: break
                default: select(ancestor.id)
                }
                focusIssue = "Focused element is within this branch. Use Pick Focus to inspect it directly."
            case (nil, nil): reveal(focus.element, host: focus.process)
            }
        default: return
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
            reset(to: nil, host: nil)
            notice = .failure("The inspected process exited.")
        default: return
        }
    }

    func followSelection(_ token: UUID) async {
        switch row {
        case let row? where token == selection && !removed && !Task.isCancelled:
            let selected = row.element
            let owner = await WindowOwner.read(for: selected, timeout: Self.observationTimeout)
            switch token {
            case selection where !removed && !Task.isCancelled:
                containingWindow = owner
                visibilityChanged()
            default: return
            }
            let common: [NSAccessibility.Notification] = [.valueChanged, .titleChanged, .uiElementDestroyed]
            let geometry: [NSAccessibility.Notification] = [.moved, .resized]
            let windowChanges: [NSAccessibility.Notification] = [.windowMoved, .windowResized, .windowMiniaturized, .windowDeminiaturized]
            switch owner {
            case .window(selected): await observe(selected, names: common + windowChanges, selected: selected, window: true, token: token)
            default:
                async let elementWatch: Void = observe(selected, names: common + geometry, selected: selected, window: false, token: token)
                switch owner {
                case .window(let window) where !removed:
                    await observe(window, names: windowChanges + [.uiElementDestroyed], selected: selected, window: true, token: token)
                default: break
                }
                await elementWatch
            }
        default: return
        }
    }

    private func observe(_ subject: Element, names: [NSAccessibility.Notification], selected: Element, window: Bool, token: UUID) async {
        do throws(AccessibilityError) {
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
                switch refused.count < updates.registrations.count {
                case false: return
                case true: break
                }
                try await updates.forEach { event async throws(AccessibilityError) in
                    try requireSelection(token)
                    switch event.binding {
                    case .success(event.target): break
                    default: return
                    }
                    switch event.name {
                    case .uiElementDestroyed:
                        destroyed.insert(event.target)
                        switch event.target {
                        case selected: activate(row?.id)
                        default:
                            work.take()?.task.cancel()
                            registrations[subject] = "Containing window closed."
                            hideHighlight()
                        }
                        throw .cancelled
                    case .windowMiniaturized:
                        minimizedWindow = true
                        hideHighlight()
                    case .windowDeminiaturized:
                        minimizedWindow = false
                        visibilityChanged()
                    default:
                        change = event.name
                        visibilityChanged()
                    }
                }
            }
        } catch where token == selection && !removed && !Task.isCancelled && error.cause != .cancelled {
            let label = switch window { case true: "window"; case false: "element" }
            registrations[subject] = "Unable to observe \(label) · \(error.cause)"
        } catch { return }
    }

    private func requireSelection(_ token: UUID) throws(AccessibilityError) {
        switch token {
        case selection where !removed: try AccessibilityError.checkCancellation()
        default: throw .cancelled
        }
    }

    // --- [HIGHLIGHT]

    private func hideHighlight() {
        highlightID = nil
        highlight.hide()
    }

    func displayChanged() {
        hideHighlight()
        visibilityChanged()
    }

    func applicationVisibilityChanged(_ notification: Notification) {
        let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        switch application?.processIdentifier {
        case let pid? where pid == host?.pid || pid == row?.element.process?.pid || pid == containingWindow.element?.process?.pid: displayChanged()
        default: return
        }
    }

    func visibilityChanged() {
        switch row {
        case .some where highlights && pickInterval == nil && canRead && !minimizedWindow: highlightID = UUID()
        default: hideHighlight()
        }
    }

    func updateHighlight(_ token: UUID?) async {
        switch (token, row) {
        case (let token?, let row?) where token == highlightID:
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            switch token {
            case highlightID? where !Task.isCancelled: break
            default: return
            }
            let owner = containingWindow
            let processes = Set([host, row.element.process, owner.element?.process].compactMap { $0 })
            switch processes.contains(where: { process in
                (applications.first { $0.process == process } ?? (try? RunningApplication(process)))?.isHidden == true
            }) {
            case true: hideHighlight(); return
            case false: break
            }
            let deadline = ContinuousClock.now + Self.observationTimeout
            let request = ElementSnapshotRequest(attributes: [.position, .size], details: .window, excludingProtectedContent: true)
            let snapshot = try? await row.element.snapshot(request, priority: .high, timeout: Self.observationTimeout)
            switch (token == highlightID && !Task.isCancelled, snapshot) {
            case (false, _): return
            case (true, let evidence?) where !evidence.canDisclose:
                hideHighlight()
                reconcile([evidence.id: .success(evidence)])
            case (true, let evidence?):
                let window: CGWindowID? =
                    switch (evidence.window, owner.element) {
                    case (nil, let window?) where window != row.element:
                        try? await window.snapshot(.init(attributes: [], details: .window), priority: .high, timeout: HierarchyCapture.remaining(until: deadline)).window
                    default: evidence.window
                    }
                switch token {
                case highlightID? where !Task.isCancelled: highlight.show(evidence.frame, window: window, outsideWindow: owner.isOutsideWindow)
                default: return
                }
            case (true, nil): hideHighlight()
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
                accessChanged()
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await self.followAccess(ownedBy: client) }
                    await followApplications(ownedBy: client)
                    group.cancelAll()
                }
                switch self.client {
                case let active? where active === client: close()
                default: return
                }
            default: return
            }
        }
    }

    func close() {
        client.take()?.close()
        applicationChanges.take()?.finish()
        allowed = false
        notice = nil
        reset(to: nil, host: nil)
    }
}
