internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import Keyboard
internal import Pointer
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct PressSurface: Equatable, Sendable {
        fileprivate static let passive: Set<NSAccessibility.Action> = [.raise, .showMenu, .scrollToVisibleAction]
        fileprivate static let stops: Set<NSAccessibility.Role> = [.window, .toolbar, .application, .webAreaRole]
        private static let chrome: [NSAccessibility.Attribute] = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton, .titleUIElement]
        @MainActor private static let titleBar = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height

        private let point: CGPoint
        private let window: CGRect
        private let resizable: Bool
        private let isOnBar: Bool
        private var responsive: Bool

        init(point: CGPoint, window: CGRect, titled: CGFloat, parts: [CGRect], bars: [CGRect], resizable: Bool, responsive: Bool) {
            (self.point, self.window, self.resizable, self.responsive) = (point, window, resizable, responsive)
            let band = parts.lazy.map { part in 2 * (part.midY - window.minY) }.reduce(titled, max)
            isOnBar = point.y - window.minY < band || bars.contains { bar in bar.contains(point) }
        }

        func startsWindowSession(within margin: CGFloat) -> Bool { resizable && !window.insetBy(dx: margin, dy: margin).contains(point) || !responsive && isOnBar }
    }
}

extension ActionStep.PressSurface {
    static func inspect(windows numbers: Set<CGWindowID>, under hit: Element?, at point: CGPoint, in session: ApplicationSession) async throws(AutomationError) -> Self? {
        let listed = try await AutomationError.catching { try await session.applicationRoot.window(seeking: numbers) }
        let window = try await listed == nil ? hit?.enclosingWindow : listed
        let attributes: [NSAccessibility.Attribute] = [.subrole, .position, .size, .frame, .children] + Self.chrome
        let request = ElementSnapshotRequest(attributes: attributes, checkingSettable: [.size])
        let read = try await AutomationError.catching { try await window?.snapshot(request) }
        switch (read, read?.frame) {
        case (nil, _), (_, nil): return nil
        case (let read?, let frame?):
            let resizable = try AutomationError.catching { try read.metadata.isWritable(.size) }
            let titled = read.subrole.map { $0 != .unknown } == true ? await Self.titleBar : 0
            let chrome = Self.chrome.compactMap { read.values[$0]?.element }
            let geometry = ElementSnapshotRequest(attributes: [.role, .position, .size, .frame])
            let reads = await session.accessibility.snapshots((chrome + read.children).map { ($0, geometry) })
            let shapes = try AutomationError.catching { try reads.map { try $0.observedValue } }
            let parts = shapes.prefix(chrome.count).compactMap { $0?.frame }
            let bars = shapes.dropFirst(chrome.count).compactMap { $0?.role == .toolbar ? $0?.frame : nil }
            var surface = Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: false)
            surface.responsive = try await surface.isOnBar ? hit?.isResponsive(within: read.id, budget: session.policy.limits.ancestors) == true : false
            return surface
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [ActionStep.PointerTarget] {
    func resolving(
        _ locate: (ElementReference) async throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?)
    ) async throws(AutomationError) -> [(sample: ActionStep.Sample, window: CGWindowID?)] {
        var resolved: [(sample: ActionStep.Sample, window: CGWindowID?)] = []
        resolved.reserveCapacity(count)
        try await self.async.forEach { point async throws(AutomationError) in
            try AutomationError.checkCancellation()
            switch point {
            case .point(let sample): resolved.append((sample, nil))
            case .element(let reference): resolved.append(try await locate(reference))
            }
        }
        try AutomationError.checkCancellation()
        return resolved
    }
}

extension ActionStep.Execution {
    func pointing(
        _ input: Input<ActionStep.PointerTarget>, in windows: [CGWindowID], after scrolled: ActionStep.ScrollArea?,
        delivering deliver: (ActionStep.PlannedStep, IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let rows = try InstanceState.Window.listed(in: session.connection, among: records, where: \.onScreen)
        let namedWindows = Set(windows)
        let scoped = rows.filter { row in namedWindows.contains(row.number) }
        let owned = try InstanceState.Window.servers(among: scoped, for: process)
        let visible = Set(rows.map(\.number))
        let document = { @Sendable in records.first { row in row.isDocumentWindow(of: process) && visible.contains(row.id) }?.id }
        let eligible = Set(scoped.filter { row in owned.contains(row.owner) || (!input.path.isEmpty && row.statusBar) }.map(\.number))
        let requested = windows.filter(eligible.contains)
        try AutomationError.require(windows.isEmpty || !requested.isEmpty, .notOpen(nearest: nil))
        let focus = try await input.contact.isKeyboard ? keyboardFocus(requested.first, visible: visible, otherwise: document) : nil
        switch try await menuShortcut(for: input, isScoped: !windows.isEmpty || focus != nil && routes.contains(.focused)) {
        case let item?:
            return try await pressing(item).targeting(item) { prepared, records async throws(AutomationError) in try await deliver(prepared.with { $0.window = $0.window ?? document() }, records) }
        case nil: return try await placing(input, in: windows, holding: requested, visible: visible, focus: focus, after: scrolled, delivering: deliver)
        }
    }

    private func keyboardFocus(_ requested: CGWindowID?, visible: Set<CGWindowID>, otherwise document: () -> CGWindowID?) async throws(AutomationError) -> (window: CGWindowID, drawing: CGWindowID?)? {
        try await AutomationError.catching {
            switch try await session.applicationRoot.keyboardWindow(requested, among: records, by: process) {
            case let current? where visible.contains(current.window): return current
            case .some, nil:
                let main = try await session.applicationRoot.observations(\.mainWindow, retryingOmissions: true).observedValue?.reportedWindow
                return (main.flatMap { visible.contains($0) ? $0 : nil } ?? document()).map { ($0, nil) }
            }
        }
    }

    private func menuShortcut(for input: Input<ActionStep.PointerTarget>, isScoped: Bool) async throws(AutomationError) -> ElementReference? {
        switch input.contact {
        case .key(let key) where isAccessible && !isScoped && input.modifiers.contains(.command) && input.path.isEmpty && input.timing.isSinglePress:
            let receiver = try await session.hasPromptingContainer ? process : ProcessSerial.frontPID
            return try await receiver == process ? nil : session.menuItem(matching: KeyChord(key, input.modifiers)).map(ElementReference.control)
        case .key, .text, .modifiers, .button, .hover, .wheel: return nil
        }
    }

    private func placing(
        _ input: Input<ActionStep.PointerTarget>, in windows: [CGWindowID], holding requested: [CGWindowID], visible: Set<CGWindowID>, focus: (window: CGWindowID, drawing: CGWindowID?)?,
        after scrolled: ActionStep.ScrollArea?, delivering deliver: (ActionStep.PlannedStep, IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let (contact, path) = (input.contact, input.path)
        var progress = ActionStep.StepOutcome(proof: .unanswered, route: .accessibility)
        do throws(AutomationError) {
            let reached = try await path.resolving { reference async throws(AutomationError) in try await reach(session.actionElement(reference), by: contact, recording: &progress) }
            let samples = reached.map(\.sample)
            let numbers: [CGWindowID] = windows.isEmpty ? reached.lazy.compactMap(\.window).filter(visible.contains) : requested
            let windowHit: ActionStep.WindowHit? =
                switch samples.first {
                case nil: nil
                case let start?: try await self.hitTest(at: start, among: numbers)
                }
            try AutomationError.require(samples.isEmpty || windowHit != nil, .outsideWindow)
            let target: ElementReference? =
                switch step.element {
                case let reference?: reference
                case nil: try await control(enclosing: windowHit?.element)
                }
            let window = focus?.window ?? scrolled?.window ?? windowHit?.number ?? numbers.first
            try await session.requireReachable(contact.landsOnControl, control: target, window: window, point: path.first?.point?.point)
            let pressed = try await pressing(input, at: samples, over: windowHit)
            let planned: ActionStep.PlannedStep =
                switch (pressed, focus?.drawing ?? window) {
                case (let pressed?, _): pressed
                case (nil, let drawing?):
                    ActionStep.PlannedStep(
                        plan: .posting(window: drawing, inputs: [input.along(samples)], readBack: scrolled?.readBack ?? ActionStep.ReadBack(of: input, observing: policy.observations)),
                        needsPromotion: focus != nil && focus?.drawing == nil)
                case (nil, nil): throw AutomationError.absent
                }
            return try await deliver(
                planned.with { ready in
                    ready.window = ready.window ?? window
                    ready.tried.insert(contentsOf: progress.tried, at: 0)
                    ready.windowHit = windowHit
                    ready.revealed = ready.revealed ?? progress.scrolled
                    ready.target = target
                }, records)
        } catch where progress.scrolled != nil || error == .unansweredMayHaveRun { return progress.with { $0.interrupted(by: error) } }
    }

    private func control(enclosing element: Element?) async throws(AutomationError) -> ElementReference? {
        try await AutomationError.catching {
            let ascent = await Result { () async throws(AccessibilityError) in
                try await element?.firstAncestor(reading: .init(attributes: [.role]), includingRoot: true, budget: session.policy.limits.ancestors) { ancestor async in
                    await session.reference(of: ancestor.id.element)
                }
            }
            return try ascent.flatMapError { error in error.is(\.incomplete) ? .success(nil) : .failure(error) }.get().map(ElementReference.control)
        }
    }

    private func pressing(_ input: Input<ActionStep.PointerTarget>, at samples: [ActionStep.Sample], over windowHit: ActionStep.WindowHit?) async throws(AutomationError) -> ActionStep.PlannedStep? {
        let pointed: ElementReference? = samples.count == 1 ? input.path.first?.element : nil
        let isClick = isAccessible && input.contact == .button(.left) && samples.count == 1 && samples.first?.usesPen == false && input.timing.isSinglePress && input.modifiers.isEmpty
        let isHosted = try isClick && pointed == nil && windowHit?.owner != process ? ProcessSerial.frontPID != process : false
        let start: Element? =
            switch (windowHit?.element, pointed) {
            case _ where !isClick || pointed == nil && !isHosted: nil
            case (let element?, _): element
            case (nil, let reference?): try await session.actionElement(reference)
            case (nil, nil): nil
            }
        let meant = try await start?.pressTarget(includingRoot: true, stoppingAt: [.window, .application], selectingRows: true, budget: session.policy.limits.ancestors)
        let ref = await session.reference(of: meant?.element.element)
        switch (meant, ref) {
        case (let meant?, let ref?):
            let candidate = try await pressing(.control(ref)).planner(on: meant.element, menuBudget: session.policy.limits.nodes).press(.press)
            return switch candidate.plan {
            case .proven, .answered, .uncertain, .pressing: candidate.with { $0.resolution = ActionStep.StepOutcome.Resolved(ref: ref, effect: meant.effect) }
            case .posting: candidate
            case .opening: nil
            }
        case (nil, _), (_, nil): return nil
        }
    }
}

extension Element {
    var reportedWindow: CGWindowID? { get async throws(AccessibilityError) { try await access { raw throws(AccessibilityError) in try raw.associatedWindow() } } }

    fileprivate var enclosingWindow: Element? {
        get async throws(AutomationError) {
            try await AutomationError.catching {
                let (role, window) = try await observations(\.role, \.window)
                return try role.available() == .window ? self : window.available()
            }
        }
    }

    func keyboardWindow(_ requested: CGWindowID?, among records: IdentifiedArrayOf<WindowRecord>, by process: pid_t) async throws(AccessibilityError) -> (window: CGWindowID, drawing: CGWindowID?)? {
        let (focused, key) = try await observations(\.focusedUIElement, \.focusedWindow, retryingOmissions: true)
        let held = try await focused.observedValue?.inputWindows(using: records)
        let window = try await key.observedValue?.inputWindows(using: records)
        let numbers = [held?.receiver, window?.receiver].compactMap(\.self)
        return (requested ?? window?.host ?? held?.host).map { host in
            let related = numbers.allSatisfy { records[id: $0]?.isHosted(in: host, among: records, by: process) == true }
            return (host, numbers.first { drawing in related && (window == nil || window?.host == host || window?.receiver == drawing) })
        }
    }

    func inputWindows(using records: IdentifiedArrayOf<WindowRecord>) async throws(AccessibilityError) -> (receiver: CGWindowID?, host: CGWindowID?) {
        let (window, number): (Element?, CGWindowID?) =
            switch try await reportedWindow {
            case let number?: (self, number)
            case nil: try await associatedWindow()
            }
        func associatedWindow() async throws(AccessibilityError) -> (Element?, CGWindowID?) {
            let window = try await observations(\.window, retryingOmissions: true).observedValue
            return try await (window, window?.reportedWindow)
        }
        switch (window, number, window?.process?.pid) {
        case (let window?, let id?, let receiver?):
            let owner = window.owner?.pid ?? receiver
            try AccessibilityError.require(records[id: id].map { record in [receiver, owner].contains(record.ownerPID) } == true, .notOpen)
            return (id, records.projected(id, receiver: receiver, owner: owner)?.id ?? id)
        case (_, _, _): return (nil, nil)
        }
    }

    fileprivate func isResponsive(within window: Element, budget: Int) async throws(AutomationError) -> Bool {
        try await AutomationError.catching {
            let request = ElementSnapshotRequest(attributes: [.role], details: [.actions], checkingSettable: [.focused, .value])
            return try await firstAncestor(reading: request, includingRoot: true, budget: budget) { ancestor async throws(AccessibilityError) -> Bool? in
                switch try ancestor.value(\.role) {
                case let role where ancestor.id == window || ActionStep.PressSurface.stops.contains(role): return false
                case _ where try ancestor.metadata.actions.required(or: .missing).get().contains(where: { !ActionStep.PressSurface.passive.contains($0) }): return true
                case _ where try ancestor.metadata.isWritable(.focused): return true
                default: return try ancestor.metadata.isWritable(.value) ? true : nil
                }
            } ?? false
        }
    }
}

extension WindowRecord {
    func serves(_ process: pid_t) -> Bool { ownerPID == process || Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: ownerPID) }) == .success(process) }

    func isHosted(in host: CGWindowID, among records: IdentifiedArrayOf<WindowRecord>, by process: pid_t) -> Bool {
        serves(process) && (id == host || parentID == host || records.projected(id, receiver: ownerPID, owner: process)?.id == host)
    }
}
