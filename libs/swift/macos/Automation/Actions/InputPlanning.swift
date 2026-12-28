internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct PressSurface: Equatable, Sendable {
        private static let chrome: [NSAccessibility.Attribute] = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton, .titleUIElement]
        private static let passive: Set<NSAccessibility.Action> = [.raise, .showMenu, .scrollToVisibleAction]
        private static let stops: Set<NSAccessibility.Role> = [.window, .toolbar, .application, .webAreaRole]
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
        let listed = try await AutomationError.catching { try await session.applicationRoot.windowFocus(seeking: numbers).target }
        let window: Element? =
            switch (listed, hit) {
            case (let found?, _): found
            case (nil, let hit?):
                try await AutomationError.catching {
                    let (role, window) = try await hit.observations(\.role, \.window)
                    return switch try role.available() {
                    case .window: hit
                    default: try window.available()
                    }
                }
            case (nil, nil): nil
            }
        switch window {
        case nil: return nil
        case let window?:
            let request = ElementSnapshotRequest(attributes: [.subrole, .position, .size, .children] + Self.chrome)
            let read = try await AutomationError.catching { try await window.snapshot(request) }
            switch read.frame {
            case nil: return nil
            case let frame?:
                let resizable = try await AutomationError.catching { try await window.size.writable() }
                let framed = read.subrole.map { $0 != .unknown } ?? false
                let titled = framed ? await Self.titleBar : 0
                let chrome = Self.chrome.compactMap { read.values[$0]?.element }
                let inspected = OrderedSet(chrome + read.children)
                let geometry = ElementSnapshotRequest(attributes: [.role, .position, .size])
                let reads = await accessibility.snapshots(inspected.map { ($0, geometry) })
                let shapes = try AutomationError.catching { try Dictionary(uniqueKeysWithValues: reads.compactMap { try $0.observedValue }.map { ($0.id, $0) }) }
                let parts = chrome.compactMap { shapes[$0]?.frame }
                let bars = read.children.compactMap { child in shapes[child]?.role == .toolbar ? shapes[child]?.frame : nil }
                let surface = Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: false)
                let responsive: Bool =
                    switch (surface.isOnBar, hit) {
                    case (false, _), (_, nil): false
                    case (true, let hit?):
                        try await hit.nearest(within: session.policy.lineageLimit, includingRoot: true) { ancestor async throws(AccessibilityError) -> Bool? in
                            let role = try await ancestor.role()
                            return switch role {
                            case _ where ancestor == window || Self.stops.contains(role): false
                            case _ where try await ancestor.capabilities([.actions]).actionNames?.get().contains(where: { !Self.passive.contains($0) }) == true: true
                            case _ where try await ancestor.focused.writable(): true
                            case _ where try await ancestor.value.writable(): true
                            default: nil
                            }
                        } ?? false
                    }
                return Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: responsive)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    func pointing(
        _ input: Input<PointerTarget>, in windows: [CGWindowID], after scrolled: ScrollArea?, on session: ApplicationSession, windowRecords: IdentifiedArrayOf<WindowRecord>,
        environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> PreparedStep {
        let (contact, path, modifiers) = (input.contact, input.path, input.modifiers)
        let policy = environment.policy
        let allowed = InputRoute.Kind.allowed(from: from, through: policy.through)
        let revealing = allowed.contains(.accessibility)
        let process = session.instance.process.pid
        let rows = try InstanceState.Window.listed(in: session.connection, among: windowRecords, where: \.onScreen)
        let namedWindows = Set(windows)
        let scoped = rows.filter { row in namedWindows.contains(row.number) }
        let owned = try InstanceState.Window.servers(among: scoped, for: process)
        let visible = Set(rows.map(\.number))
        let shownWindow = { @Sendable (number: CGWindowID) -> CGWindowID? in visible.contains(number) ? number : nil }
        let document = { @Sendable in windowRecords.first { row in row.isDocumentWindow(of: process) && visible.contains(row.id) }?.id }
        let eligible = Set(scoped.filter { row in owned.contains(row.owner) || (!path.isEmpty && row.statusBar) }.map(\.number))
        let requested = windows.filter(eligible.contains)
        switch (windows.isEmpty, requested.isEmpty) {
        case (false, true): throw .notOpen(nearest: nil)
        case (true, _), (_, false): ()
        }
        let front = try ProcessSerial.frontPID
        let focus: (window: CGWindowID, drawing: CGWindowID)?
        switch contact {
        case .button, .hover, .wheel: focus = nil
        case .key, .text, .modifiers:
            do throws(AccessibilityError) {
                let (focused, focusedWindow, mainWindow) = try await session.applicationRoot.observations(\.focusedUIElement, \.focusedWindow, \.mainWindow, retryingOmissions: true)
                let held = try focused.observedValue
                let (receiver, host) = try await held?.inputWindows(using: windowRecords) ?? (nil, nil)
                func shown(_ window: Result<Element, AccessibilityError>) async throws(AccessibilityError) -> CGWindowID? {
                    let number = try await window.observedValue?.reportedWindow
                    return number.flatMap(shownWindow)
                }
                let destination: CGWindowID? =
                    switch requested.first {
                    case let number?: number
                    case nil:
                        switch try await shown(focusedWindow) ?? host.flatMap(shownWindow) {
                        case let number?: number
                        case nil: try await shown(mainWindow) ?? document()
                        }
                    }
                focus = switch (destination, held, receiver) {
                case (let target?, _?, let drawing?) where host == target || windowRecords[id: drawing]?.isHosted(in: target, among: windowRecords, by: process) == true: (target, drawing)
                case (let target?, nil, _): (target, target)
                case (let target?, _?, _) where !requested.isEmpty && modifiers.contains(.command) && front != process: (target, target)
                case (nil, _, _) where windows.isEmpty: nil
                default: throw AccessibilityError.absent
                }
            } catch { throw AutomationError(error) }
        }
        let menuShortcut = focus == nil || !allowed.contains(.focused)
        switch (contact, revealing, modifiers.contains(.command), path.isEmpty && input.pacing.isSinglePress && front != process && menuShortcut && windows.isEmpty) {
        case (.key(let key), true, true, true):
            let prompted = await session.hasPromptingContainer
            switch prompted ? nil : try await session.menuItem(matching: KeyChord(key, modifiers)) {
            case let menuRef?:
                let item = ElementReference.control(menuRef)
                var ready = try await ActionStep(.press(.press), on: item, from: from).targeting(item, among: windowRecords, on: session, environment: environment)
                ready.planned.window = ready.planned.window ?? document()
                return ready
            case nil: ()
            }
        default: ()
        }
        let reached = try await AutomationError.catching {
            try await Array(
                path.async.map { point async throws(any Error) -> (sample: Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) in
                    switch point {
                    case .point(let sample): (sample, nil, [], nil)
                    case .element(let reference): try await Self.reach(session.actionElement(reference), by: contact, revealing: revealing, within: session.policy.lineageLimit)
                    }
                })
        }
        let samples = reached.map(\.sample)
        let numbers = windows.isEmpty ? reached.compactMap(\.window).filter(visible.contains) : requested
        let landing: WindowLanding? =
            switch samples.first {
            case nil: nil
            case let start?: try await Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, on: session, policy: policy)
            }
        switch (samples.first, landing) {
        case (.some, nil): throw .outsideWindow
        case (_, .some), (nil, nil): ()
        }
        let pointed: ElementReference? = samples.count == 1 ? path.first?.element : nil
        let aimed: ElementReference? =
            switch self.aimed {
            case let reference?: reference
            case nil:
                try await AutomationError.catching {
                    let match = try await landing?.element?.traverse(through: .parent, includingRoot: true, budget: session.policy.lineageLimit).firstReading {
                        event async throws(AccessibilityError) -> Int? in
                        switch event {
                        case .element(let target, _): await session.reference(of: target.element)
                        case .failure(_, let reason): throw reason
                        case .limit: nil
                        }
                    }
                    return match.map(ElementReference.control)
                }
            }
        let window = focus?.window ?? scrolled?.window ?? landing?.number ?? numbers.first
        let route = (focus?.drawing ?? window).map(InputRoute.window(number:))
        switch contact {
        case .button, .wheel: try await session.requireReachable(control: aimed, window: window, point: path.first?.point.map { sample in CGPoint(x: sample.at.x, y: sample.at.y) })
        case .hover, .key, .text, .modifiers: ()
        }
        let hosted = landing.map { landing in landing.owner != process && front != process } == true
        let semantic =
            (pointed != nil || hosted) && revealing && contact == .button(.left) && samples.count == 1 && samples.first?.pressure == nil && samples.first?.tilt == nil && input.pacing.isSinglePress
            && modifiers.isEmpty
        let startElement: Element? =
            switch (semantic, landing?.element, pointed) {
            case (true, let hit?, _): hit
            case (true, nil, let reference?): try await session.actionElement(reference)
            case (false, _, _), (true, nil, nil): nil
            }
        let meant: (element: Element, effect: StepOutcome.Resolved.Effect)? =
            switch startElement {
            case let start?:
                try await start.nearest(within: session.policy.lineageLimit, includingRoot: true) {
                    ancestor async throws(AccessibilityError) -> (element: Element, effect: StepOutcome.Resolved.Effect)?? in
                    switch try await ancestor.role() {
                    case _ where try await ancestor.supports(.press): .some((ancestor, .pressed))
                    case .row: .some((ancestor, .selected))
                    case .window, .application: .some(nil)
                    default: nil
                    }
                }.flatMap(\.self)
            case nil: nil
            }
        let named: (element: Element, resolution: StepOutcome.Resolved)? =
            switch meant {
            case let meant?: await session.reference(of: meant.element.element).map { ref in (element: meant.element, resolution: StepOutcome.Resolved(ref: ref, effect: meant.effect)) }
            case nil: nil
            }
        let pressed: PlannedStep? =
            switch named {
            case let named?:
                try await ActionStep(.press(.press), on: .control(named.resolution.ref), from: from).plan(on: named.element, in: session, among: windowRecords, presented: false, policy: policy)
            case nil: nil
            }
        let resolution: StepOutcome.Resolved? =
            switch pressed?.plan {
            case .proven, .answered, .uncertain, .pressing: named?.resolution
            case .posting, .opening, nil: nil
            }
        let tried = reached.flatMap(\.tried)
        let planned: PlannedStep =
            switch (pressed, route) {
            case (let pressed?, _) where pressed.plan.opening == nil:
                pressed.with { planned in
                    planned.window = pressed.window ?? window
                    planned.tried = tried + pressed.tried
                }
            case (_, let route?):
                PlannedStep(
                    window: window, plan: .posting(route: route, inputs: [input.along(samples)], readBack: scrolled?.readBack ?? ReadBack(of: input, observing: policy.observations)), tried: tried)
            case (_, nil): throw AutomationError.absent
            }
        return PreparedStep(planned: planned, landing: landing, resolution: resolution, revealed: reached.compactMap(\.scrolled).last, aimed: aimed)
    }
}

extension WindowRecord {
    fileprivate func isHosted(in target: CGWindowID, among records: IdentifiedArrayOf<WindowRecord>, by process: pid_t) -> Bool {
        switch (id, parentID) {
        case (target, _): return true
        case (_, let parent?) where parent != target: return false
        case (_, nil) where isDocumentWindow(of: process) || records[id: target]?.bounds.contains(CGPoint(x: bounds.midX, y: bounds.midY)) != true: return false
        default: return ownerPID == process || Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: ownerPID) }) == .success(process)
        }
    }
}

extension Element {
    var reportedWindow: CGWindowID? {
        get async throws(AccessibilityError) {
            try await access { raw throws(AccessibilityError) in
                let (answer, number) = raw.drawingWindow
                return switch answer {
                case .success: number
                default: try answer.answered(number, process: process?.pid)
                }
            }
        }
    }

    func inputWindow(using records: IdentifiedArrayOf<WindowRecord>, fallback: CGWindowID?) async throws(AccessibilityError) -> CGWindowID? {
        try await inputWindows(using: records).receiver ?? fallback
    }

    fileprivate func inputWindows(using records: IdentifiedArrayOf<WindowRecord>) async throws(AccessibilityError) -> (receiver: CGWindowID?, host: CGWindowID?) {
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
