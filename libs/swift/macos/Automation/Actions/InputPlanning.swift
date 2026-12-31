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
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct PressSurface: Equatable, Sendable {
        private static let chrome: [NSAccessibility.Attribute] = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton, .titleUIElement]
        fileprivate static let passive: Set<NSAccessibility.Action> = [.raise, .showMenu, .scrollToVisibleAction]
        fileprivate static let stops: Set<NSAccessibility.Role> = [.window, .toolbar, .application, .webAreaRole]
        @MainActor private static let titleBar = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height

        let point: CGPoint
        let window: CGRect
        let titled: CGFloat
        let parts: [CGRect]
        let bars: [CGRect]
        let resizable: Bool
        let responsive: Bool

        var isOnBar: Bool {
            let band = parts.map { part in 2 * (part.midY - window.minY) }.reduce(titled, max)
            return point.y - window.minY < band || bars.contains { bar in bar.contains(point) }
        }

        func startsWindowSession(within margin: CGFloat) -> Bool { resizable && !window.insetBy(dx: margin, dy: margin).contains(point) || !responsive && isOnBar }
    }
}

extension ActionStep.PressSurface {
    static func inspect(windows numbers: Set<CGWindowID>, under hit: Element?, at point: CGPoint, in session: ApplicationSession) async throws(AutomationError) -> Self? {
        let accessibility = session.accessibility
        let listed = try await AutomationError.catching { try await session.applicationRoot.window(seeking: numbers) }
        let window = try await listed == nil ? hit?.enclosingWindow : listed
        switch window {
        case nil: return nil
        case let window?:
            let request = ElementSnapshotRequest(attributes: [.subrole, .position, .size, .children] + Self.chrome)
            let read = try await AutomationError.catching { try await window.snapshot(request) }
            switch read.frame {
            case nil: return nil
            case let frame?:
                let resizable = try await AutomationError.catching { try await window.size.writable() }
                let titled = read.subrole.map { $0 != .unknown } == true ? await Self.titleBar : 0
                let chrome = Self.chrome.compactMap { read.values[$0]?.element }
                let reads = await accessibility.snapshots(OrderedSet(chrome + read.children).map { ($0, ElementSnapshotRequest(attributes: [.role, .position, .size])) })
                let shapes = try AutomationError.catching { try Dictionary(uniqueKeysWithValues: reads.compactMap { try $0.observedValue }.map { ($0.id, $0) }) }
                let parts = chrome.compactMap { shapes[$0]?.frame }
                let bars = read.children.compactMap { child in shapes[child]?.role == .toolbar ? shapes[child]?.frame : nil }
                let surface = Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: false)
                let responsive = try await surface.isOnBar ? hit?.isResponsive(within: window, budget: session.policy.limits.lineage) == true : false
                return Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: responsive)
            }
        }
    }
}

extension Element {
    fileprivate var enclosingWindow: Element? {
        get async throws(AutomationError) {
            try await AutomationError.catching {
                let (role, window) = try await observations(\.role, \.window)
                return try role.available() == .window ? self : window.available()
            }
        }
    }

    fileprivate func isResponsive(within window: Element, budget: Int) async throws(AutomationError) -> Bool {
        try await AutomationError.catching {
            try await firstAncestor(reading: .init(attributes: [.role]), includingRoot: true, budget: budget) { ancestor async throws(AccessibilityError) -> Bool? in
                switch try ancestor.value(\.role) {
                case let role where ancestor.id == window || ActionStep.PressSurface.stops.contains(role): return false
                default:
                    let capable = try await ancestor.id.snapshot(.init(attributes: [], details: .actions, checkingSettable: [.focused, .value])).metadata
                    let isActing = try capable.actions.required(or: .missing).get().contains { action in !ActionStep.PressSurface.passive.contains(action) }
                    let isFocusable = try isActing ? true : capable.isWritable(.focused)
                    let isWritable = try isFocusable ? true : capable.isWritable(.value)
                    return isWritable ? true : nil
                }
            } ?? false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Execution {
    func pointing(
        _ input: Input<ActionStep.PointerTarget>, in windows: [CGWindowID], after scrolled: ActionStep.ScrollArea?,
        delivering deliver: (ActionStep.PreparedStep, IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> ActionStep.StepOutcome
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let (contact, path, modifiers, process) = (input.contact, input.path, input.modifiers, self.process)
        let rows = try InstanceState.Window.listed(in: session.connection, among: records, where: \.onScreen)
        let namedWindows = Set(windows)
        let scoped = rows.filter { row in namedWindows.contains(row.number) }
        let owned = try InstanceState.Window.servers(among: scoped, for: process)
        let visible = Set(rows.map(\.number))
        let document = { @Sendable in records.first { row in row.isDocumentWindow(of: process) && visible.contains(row.id) }?.id }
        let eligible = Set(scoped.filter { row in owned.contains(row.owner) || (!path.isEmpty && row.statusBar) }.map(\.number))
        let requested = windows.filter(eligible.contains)
        try AutomationError.require(windows.isEmpty || !requested.isEmpty, .notOpen(nearest: nil))
        let front = try ProcessSerial.frontPID
        let focus: (window: CGWindowID, drawing: CGWindowID?)?
        switch contact {
        case .button, .hover, .wheel: focus = nil
        case .key, .text, .modifiers:
            do throws(AccessibilityError) {
                let current = try await session.applicationRoot.keyboardWindow(requested.first, among: records, by: process)
                switch current {
                case let current? where visible.contains(current.window): focus = current
                default:
                    let main = try await session.applicationRoot.observations(\.mainWindow, retryingOmissions: true).observedValue?.reportedWindow
                    focus = (visible.first { $0 == main } ?? document()).map { ($0, nil) }
                }
            } catch { throw AutomationError(error) }
        }
        let menuShortcut = focus == nil || !routes.contains(.focused)
        switch (contact, isAccessible, modifiers.contains(.command), path.isEmpty && input.pacing.isSinglePress && front != process && menuShortcut && windows.isEmpty) {
        case (.key(let key), true, true, true) where await !session.hasPromptingContainer:
            switch try await session.menuItem(matching: KeyChord(key, modifiers)) {
            case let menuRef?:
                let item = ElementReference.control(menuRef)
                return try await pressing(item).targeting(item) { prepared, records async throws(AutomationError) in
                    var ready = prepared
                    ready.planned.window = ready.planned.window ?? document()
                    return try await deliver(ready, records)
                }
            case nil: ()
            }
        default: ()
        }
        let reached = try await AutomationError.catching {
            try await Array(
                path.async.map {
                    point async throws(any Error) -> (sample: ActionStep.Sample, window: CGWindowID?, tried: [ActionStep.StepOutcome.Attempt], scrolled: ActionStep.StepOutcome.Scrolled?) in
                    switch point {
                    case .point(let sample): (sample, nil, [], nil)
                    case .element(let reference): try await reach(session.actionElement(reference), by: contact)
                    }
                })
        }
        let scrolls = reached.compactMap(\.scrolled)
        switch Result(catching: AutomationError.checkCancellation) {
        case .failure(let cancelled) where !scrolls.isEmpty:
            let plan = ActionStep.PlannedStep(window: scrolled?.window, plan: .proven(.unanswered), tried: reached.flatMap(\.tried), observationFailure: cancelled)
            return try await deliver(ActionStep.PreparedStep(planned: plan, revealed: scrolls.last, aimed: step.aimed), records)
        case .failure(let cancelled): throw cancelled
        case .success: ()
        }
        let samples = reached.map(\.sample)
        let numbers = windows.isEmpty ? reached.compactMap(\.window).filter(visible.contains) : requested
        let landing: ActionStep.WindowLanding? =
            switch samples.first {
            case nil: nil
            case let start?: try await self.landing(holding: start, among: numbers)
            }
        try AutomationError.require(samples.isEmpty || landing != nil, .outsideWindow)
        let pointed: ElementReference? = samples.count == 1 ? path.first?.element : nil
        let aimed: ElementReference? =
            switch step.aimed {
            case let reference?: reference
            case nil:
                try await AutomationError.catching {
                    let ascent = await Result { () async throws(AccessibilityError) in
                        try await landing?.element?.firstAncestor(reading: .init(attributes: [.role]), includingRoot: true, budget: session.policy.limits.lineage) { ancestor async in
                            await session.reference(of: ancestor.id.element)
                        }
                    }
                    return try ascent.flatMapError { error in error.cause.is(\.incomplete) ? .success(nil) : .failure(error) }.get().map(ElementReference.control)
                }
            }
        let window = focus?.window ?? scrolled?.window ?? landing?.number ?? numbers.first
        let drawing = focus?.drawing ?? window
        switch contact {
        case .button, .wheel: try await session.requireReachable(control: aimed, window: window, point: path.first?.point?.point)
        case .hover, .key, .text, .modifiers: ()
        }
        let hosted = landing.map { landing in landing.owner != process && front != process } == true
        let semantic =
            (pointed != nil || hosted) && isAccessible && contact == .button(.left) && samples.count == 1 && samples.first?.pressure == nil && samples.first?.tilt == nil && input.pacing.isSinglePress
            && modifiers.isEmpty
        let startElement: Element? =
            switch pointed {
            case let reference? where semantic && landing?.element == nil: try await session.actionElement(reference)
            case .some, nil: semantic ? landing?.element : nil
            }
        let meant: (element: Element, effect: ActionStep.StepOutcome.Resolved.Effect)? =
            switch startElement {
            case let start?:
                try await AutomationError.catching {
                    try await start.firstAncestor(reading: .init(attributes: [.role], details: .actions), includingRoot: true, budget: session.policy.limits.lineage) {
                        ancestor async throws(AccessibilityError) -> (element: Element, effect: ActionStep.StepOutcome.Resolved.Effect)?? in
                        switch try ancestor.value(\.role) {
                        case .window, .application: .some(nil)
                        case _ where try ancestor.metadata.actions.required(or: .missing).get().contains(.press): .some((ancestor.id, .pressed))
                        case .row: .some((ancestor.id, .selected))
                        default: nil
                        }
                    }.flatMap(\.self)
                }
            case nil: nil
            }
        let named: (element: Element, resolution: ActionStep.StepOutcome.Resolved)? =
            switch meant {
            case let meant?: await session.reference(of: meant.element.element).map { ref in (element: meant.element, resolution: ActionStep.StepOutcome.Resolved(ref: ref, effect: meant.effect)) }
            case nil: nil
            }
        let (pressed, resolution): (ActionStep.PlannedStep?, ActionStep.StepOutcome.Resolved?)
        switch named {
        case let named?:
            let candidate = try await pressing(.control(named.resolution.ref)).plan(on: named.element, menuBudget: session.policy.limits.walk)
            (pressed, resolution) =
                switch candidate.plan {
                case .proven, .answered, .uncertain, .pressing: (candidate, named.resolution)
                case .posting: (candidate, nil)
                case .opening: (nil, nil)
                }
        case nil: (pressed, resolution) = (nil, nil)
        }
        let tried = reached.flatMap(\.tried)
        let planned: ActionStep.PlannedStep =
            switch (pressed, drawing) {
            case (let pressed?, _):
                pressed.with { planned in
                    planned.window = pressed.window ?? window
                    planned.tried = tried + pressed.tried
                }
            case (_, let drawing?):
                ActionStep.PlannedStep(
                    window: window, plan: .posting(window: drawing, inputs: [input.along(samples)], readBack: scrolled?.readBack ?? ActionStep.ReadBack(of: input, observing: policy.observations)),
                    tried: tried, needsPromotion: focus != nil && focus?.drawing == nil)
            case (_, nil): throw AutomationError.absent
            }
        return try await deliver(ActionStep.PreparedStep(planned: planned, landing: landing, resolution: resolution, revealed: scrolls.last, aimed: aimed), records)
    }
}

extension AXUIElement { var reportedWindow: CGWindowID? { get throws(AccessibilityError) { do throws(AccessibilityError) { return try drawingWindow() } catch where error.isAbsent { return nil } } } }

extension WindowRecord {
    func serves(_ process: pid_t) -> Bool { ownerPID == process || Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: ownerPID) }) == .success(process) }

    func isHosted(in host: CGWindowID, among records: IdentifiedArrayOf<WindowRecord>, by process: pid_t) -> Bool {
        serves(process) && (id == host || parentID == host || records.projected(id, receiver: ownerPID, owner: process)?.id == host)
    }
}

extension Element {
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

    var reportedWindow: CGWindowID? { get async throws(AccessibilityError) { try await access { raw throws(AccessibilityError) in try raw.reportedWindow } } }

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
            switch records[id: id]?.ownerPID {
            case receiver?, owner?: return (id, records.projected(id, receiver: receiver, owner: owner)?.id ?? id)
            default: throw .notOpen
            }
        default: return (nil, nil)
        }
    }
}
