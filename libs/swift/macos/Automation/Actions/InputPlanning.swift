internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import System
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct PressSurface: Equatable, Sendable {
        private static let chrome: [NSAccessibility.Attribute] = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton, .titleUIElement]
        private static let passive: Set<NSAccessibility.Action> = [.raise, .showMenu, .scrollToVisibleAction]
        private static let taking: [NSAccessibility.Attribute] = [.focused, .value]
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

        func startsWindowSession(within margin: CGFloat) -> Bool {
            switch (resizable && !window.insetBy(dx: margin, dy: margin).contains(point), responsive) {
            case (true, _): true
            case (false, true): false
            case (false, false): isOnBar
            }
        }
    }
}

extension ActionStep.PressSurface {
    static func inspect(windows numbers: Set<CGWindowID>, under hit: AXUIElement?, at point: CGPoint, in session: ApplicationSession) async throws(AutomationError) -> Self? {
        let accessibility = session.accessibility
        let listed = try await accessibility.ask(AXUIElementCreateApplication(session.instance.process.pid)) { application throws(AutomationError) in
            try application.elements(.windows).first { window in window.drawingWindowID.map(numbers.contains) == true }.map(AXElementHandle.init)
        }
        let window: AXUIElement? =
            switch (listed, hit) {
            case (let found?, _): found.element
            case (nil, let hit?): try await accessibility.ask(hit) { hit throws(AutomationError) in try (hit.role == .window ? hit : hit.elements(.window).first).map(AXElementHandle.init) }?.element
            case (nil, nil): nil
            }
        switch window {
        case nil: return nil
        case let window?:
            let (read, resizable) = try await accessibility.ask(window) { window throws(AutomationError) in
                (try window.readAttributes([.subrole, .position, .size, .children] + Self.chrome), try window.settable(.size))
            }
            switch read.values.frame {
            case nil: return nil
            case let frame?:
                let framed = read.values.subrole.map { subrole in subrole != .unknown } ?? false
                let titled = framed ? await Self.titleBar : 0
                let chrome = Self.chrome.compactMap { attribute in read.elements(attribute).first }
                let children = read.elements(.children)
                let inspected = Array(OrderedSet(chrome + children))
                let reads = await accessibility.attributes([.role, .position, .size], of: inspected)
                let shapes: [AXUIElement: (role: NSAccessibility.Role?, frame: CGRect?)] = Dictionary(
                    zip(inspected, reads).compactMap { element, outcome in outcome[case: \.success].map { read in (element, (read.values.role, read.values.frame)) } }
                ) { first, _ in first }
                let parts = chrome.compactMap { element in shapes[element]?.frame }
                let bars = children.compactMap { child in shapes[child]?.role == .toolbar ? shapes[child]?.frame : nil }
                let surface = Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: false)
                let responsive: Bool =
                    switch (surface.isOnBar, hit) {
                    case (false, _), (_, nil): false
                    case (true, let hit?):
                        try await accessibility.ask(hit) { hit throws(AutomationError) in
                            try ActionStep.nearest(along: hit.parentChain) { ancestor throws(AutomationError) -> Bool? in
                                switch (ancestor == window, (shapes[ancestor]?.role ?? ancestor.role).map(Self.stops.contains) == true) {
                                case (true, _), (_, true): return false
                                case (false, false):
                                    let active = (try? ancestor.actions())?.contains { action in !Self.passive.contains(action) } == true
                                    let found: Result<Bool, AutomationError>? =
                                        active
                                        ? nil
                                        : Self.taking.lazy.map { attribute in Result { () throws(AutomationError) in try ancestor.settable(attribute) } }.first { outcome in outcome != .success(false)
                                        }
                                    let taking: Bool =
                                        switch (active, found) {
                                        case (true, _): true
                                        case (false, let outcome?): try outcome.get()
                                        case (false, nil): false
                                        }
                                    return taking ? true : nil
                                }
                            } ?? false
                        }
                    }
                return Self(point: point, window: frame, titled: titled, parts: parts, bars: bars, resizable: resizable, responsive: responsive)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    func pointing(
        _ contact: Input.Contact, along path: [PointerTarget], hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<ActionStep.Edge>, windows: [CGWindowID],
        after scrolled: (window: CGWindowID?, position: [Double]), on session: ApplicationSession, windowRecords: IdentifiedArrayOf<WindowRecord>, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> ReadyStep {
        let policy = environment.policy
        let process = session.instance.process.pid
        let rows = InstanceState.Window.listed(in: session.connection, reading: [], where: \.onScreen)
        let namedWindows = Set(windows)
        let scoped = rows.filter { row in namedWindows.contains(row.number) }
        let owned = try InstanceState.Window.servers(among: scoped, for: process)
        let visible = Set(rows.map(\.number))
        let shown = { @Sendable (number: CGWindowID) -> Bool in visible.contains(number) }
        let eligible = Set(scoped.filter { row in owned.contains(row.owner) || (!path.isEmpty && row.statusBar) }.map(\.number))
        let requested = windows.filter(eligible.contains)
        switch (windows.isEmpty, requested.isEmpty) {
        case (false, true): throw .notOpen(nearest: nil)
        case (true, _), (_, false): ()
        }
        let front = try ProcessSerial.frontPID
        let focus: (window: CGWindowID, drawing: CGWindowID)? =
            switch contact {
            case .button, .hover, .wheel: nil
            case .key, .text, .modifiers:
                try await session.accessibility.ask(AXUIElementCreateApplication(process)) { application throws(AutomationError) -> (window: CGWindowID, drawing: CGWindowID)? in
                    let read = try application.readAttributes([.focusedUIElement, .focusedWindow, .mainWindow])
                    let held = read.elements(.focusedUIElement).first
                    let focusedWindow: CGWindowID? = read.elements(.focusedWindow).compactMap(\.drawingWindowID).first(where: shown)
                    let mainWindow: CGWindowID? = read.elements(.mainWindow).compactMap(\.drawingWindowID).first(where: shown)
                    let resting: CGWindowID? = mainWindow ?? windowRecords.first { row in row.isDocumentWindow(of: process) && shown(row.id) }?.id
                    let heldRaw: CGWindowID? =
                        switch held {
                        case nil: nil
                        case let element?:
                            switch element.drawingWindowID {
                            case let number?: number
                            case nil: try element.elements(.window).first?.drawingWindowID
                            }
                        }
                    let heldHost: CGWindowID? = held?.drawingWindow(using: windowRecords) ?? heldRaw
                    let heldRecord: WindowRecord? = heldRaw.flatMap { number in windowRecords[id: number] }
                    let heldInput: CGWindowID? = try held.flatMap { element throws(AutomationError) in try element.inputWindow(using: windowRecords, fallback: heldHost) }
                    let heldHostedIn = { (candidate: CGWindowID) -> Bool in
                        let recordMatch: Bool =
                            heldRecord.map { record in
                                let responsible = record.ownerPID == process || Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: record.ownerPID) }) == .success(process)
                                let hostRecord = windowRecords[id: candidate]
                                return responsible
                                    && (record.parentID == candidate
                                        || hostRecord.map { host in host.bounds == record.bounds || host.bounds.contains(CGPoint(x: record.bounds.midX, y: record.bounds.midY)) } == true)
                            } == true
                        return heldRaw == candidate || heldHost == candidate || recordMatch
                    }
                    let shownHeldHost: CGWindowID? = heldHost.flatMap { number in shown(number) ? number : nil }
                    let fallbackTarget: CGWindowID? = requested.first ?? focusedWindow ?? shownHeldHost ?? resting
                    return switch (fallbackTarget, held, heldInput) {
                    case (let target?, _?, let drawing?) where heldHostedIn(target): (target, drawing)
                    case (let target?, _?, nil) where heldHostedIn(target): (target, target)
                    case (let target?, nil, _): (target, target)
                    case (let target?, _?, _) where !requested.isEmpty && modifiers.contains(.command) && front != process: (target, target)
                    case (nil, _, _) where windows.isEmpty: nil
                    case (_, _, _): throw AutomationError.absent
                    }
                }
            }
        let menuShortcut = focus == nil || !InputRoute.Kind.allowed(from: from, through: policy.through).contains(.focused)
        switch (
            contact, (from ?? .accessibility) == .accessibility, modifiers.contains(.command),
            path.isEmpty && edges == Self.everyEdge && schedule.count == 1 && hold == .zero && front != process && menuShortcut && windows.isEmpty
        ) {
        case (.key(let key), true, true, true):
            let prompted = await session.hasPromptingContainer
            switch prompted ? nil : try await session.menuItem(matching: KeyChord(key, modifiers)) {
            case let menuRef?:
                var ready = try await ActionStep(action: .press(ref: menuRef, action: .press), from: from).targeting(menuRef, on: session, environment: environment)
                ready.planned.window = requested.first ?? ready.planned.window ?? windowRecords.first { row in row.isDocumentWindow(of: process) && shown(row.id) }?.id
                return ready
            case nil: ()
            }
        default: ()
        }
        let revealing = InputRoute.Kind.allowed(from: from, through: policy.through).contains(.accessibility)
        var reached: [(sample: Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?)] = []
        try await path.async.forEach { target async throws(AutomationError) in
            switch target {
            case .point(let sample): reached.append((sample, nil, [], nil))
            case .element, .scoped:
                switch target.binding {
                case let ref?: reached.append(try await session.perform(on: ref) { element throws(AutomationError) in try Self.reach(element, by: contact, revealing: revealing) })
                case nil: throw .absent
                }
            }
        }
        let samples = reached.map(\.sample)
        let numbers = windows.isEmpty ? reached.compactMap(\.window).filter(shown) : requested
        let landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)? =
            switch samples.first {
            case nil: nil
            case let start?: try await Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, on: session, policy: policy)
            }
        switch (samples.first, landing) {
        case (.some, nil): throw .outsideWindow
        case (_, .some), (nil, nil): ()
        }
        let pointedRef: Int? = samples.count == 1 ? path.first?.binding : nil
        let aimed: Int? =
            switch action.ref ?? pointedRef {
            case let ref?: ref
            case nil:
                try await landing?.element?.parentChain.async.map { link in
                    await Result { () async throws(AutomationError) in try await session.reference(of: link.mapError(AutomationError.init).get()) }
                }.first { found in found != .success(nil) }?.get()
            }
        let window = focus?.window ?? scrolled.window ?? landing?.number ?? numbers.first
        let route = (focus?.drawing ?? window).map(InputRoute.window(number:))
        switch contact {
        case .button, .wheel: try await session.requireReachable(control: aimed, window: window, point: path.first?[case: \.point].map { sample in CGPoint(x: sample.at.x, y: sample.at.y) })
        case .hover, .key, .text, .modifiers: ()
        }
        let hosted = landing.map { landing in landing.owner != process && front != process } == true
        let semantic =
            (pointedRef != nil || hosted) && InputRoute.Kind.allowed(from: from, through: policy.through).contains(.accessibility) && contact == .button(.left) && samples.count == 1
            && samples.first?.pressure == nil && samples.first?.tilt == nil && edges == Self.everyEdge && schedule.count == 1 && modifiers.isEmpty && hold == .zero
        let startElement: AXUIElement? =
            switch (semantic, landing?.element, pointedRef) {
            case (true, let hit?, _): hit
            case (true, nil, let ref?): await Result { () async throws(AutomationError) in try await session.resolve(ref, opening: false) }[case: \.success]
            case (false, _, _), (true, nil, nil): nil
            }
        let meant = try startElement.flatMap { start throws(AutomationError) in
            try Self.nearest(along: start.parentChain) { ancestor throws(AutomationError) -> (element: AXUIElement, effect: StepOutcome.Resolved.Effect)?? in
                switch ancestor.role {
                case _ where try ancestor.offers(.press): .some((ancestor, .pressed))
                case .some(.row): .some((ancestor, .selected))
                case .some(.window), .some(.application): .some(nil)
                case .some, nil: nil
                }
            }
        }.flatMap(\.self)
        let named: (element: AXUIElement, resolution: StepOutcome.Resolved)? =
            switch meant {
            case let meant?: await session.reference(of: meant.element).map { ref in (element: meant.element, resolution: StepOutcome.Resolved(ref: ref, effect: meant.effect)) }
            case nil: nil
            }
        let pressed: Planned? =
            switch named {
            case let named?: try await ActionStep(action: .press(ref: named.resolution.ref, action: .press), from: from).plan(on: named.element, in: session, presented: false, policy: policy)
            case nil: nil
            }
        let resolution: StepOutcome.Resolved? =
            switch pressed?.plan {
            case .proven, .answered, .pressing: named?.resolution
            case .posting, .opening, nil: nil
            }
        let tried = reached.flatMap(\.tried)
        let planned: Planned =
            switch (pressed, route) {
            case (let pressed?, _) where !pressed.plan.is(\.opening):
                pressed.with { planned in
                    planned.window = pressed.window ?? window
                    planned.tried = tried + pressed.tried
                    planned.frame = nil
                    planned.restored = nil
                }
            case (_, let route?):
                Planned(
                    window: window,
                    plan: .posting(
                        route: route, inputs: [Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)],
                        readBack: scrolled.position.isEmpty ? ReadBack(contact: contact, edges: edges, observing: policy.observations) : .position(before: scrolled.position)), tried: tried)
            case (_, nil): throw AutomationError.absent
            }
        return ReadyStep(planned: planned, landing: landing, resolution: resolution, revealed: reached.compactMap(\.scrolled).last, aimed: aimed)
    }
}
