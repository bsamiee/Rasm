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
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct WindowLanding: Sendable {
        let number: CGWindowID
        let owner: pid_t
        let element: Element?
        let host: CGWindowID?
        let frame: CGRect

        fileprivate init(_ window: InstanceState.Window, element: Element?, host: CGWindowID?) {
            (number, owner, frame) = (window.number, window.owner, window.frame)
            (self.element, self.host) = (element, host)
        }
    }

    struct ScrollArea: Sendable {
        private static let rowRequest = ElementSnapshotRequest(attributes: [.position, .size, .index, .title, .description, .attributedDescription, .filename], excludingProtectedContent: true)
        private static let cellRequest = ElementSnapshotRequest(attributes: [.title, .description, .attributedDescription, .filename, .value], excludingProtectedContent: true)

        let element: Element
        let frame: CGRect?
        let window: CGWindowID?
        let host: CGWindowID?
        let positions: [(axis: Int, bar: Element, value: Double)]

        var readBack: ReadBack? { positions.first.map { _ in .position(self) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    private static let shape = ElementSnapshotRequest(attributes: [.role, .position, .size, .contentSize])
    private static let bounds = ElementSnapshotRequest(attributes: [.position, .size])
    private static let placement = ElementSnapshotRequest(attributes: [.activationPoint, .position, .size, .window], details: [.window])

    // --- [LOOKUPS]

    static func window(
        holding sample: ActionStep.Sample, of process: pid_t, among numbers: [CGWindowID], windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, policy: ActionPolicy
    ) async throws(AutomationError) -> WindowLanding? {
        let (accessibility, connection) = (session.accessibility, session.connection)
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let first = try await hit(at: point) { session.applicationRoot }
        let receiver = first?.process
        let start =
            switch receiver {
            case let receiver? where receiver.pid != process: try await hit(at: point) { () throws(AccessibilityError) in try accessibility.application(receiver) } ?? first
            case .some, nil: first
            }
        let under: Element? =
            switch start {
            case nil: nil
            case let start?: try await descend(from: start, at: point, depth: policy.hostDepth, seen: [start])
            }
        let (drawing, reported): (CGWindowID?, CGWindowID?) =
            switch under {
            case nil: (nil, nil)
            case let under?: try await AutomationError.catching { try await under.access { ($0.drawingWindow(using: windowRecords), $0.drawingWindowID) } }
            }
        let presenting: CGWindowID? =
            switch first {
            case under: reported
            case let first?: try await AutomationError.catching { try await first.access { $0.drawingWindowID } }
            case nil: nil
            }
        let requested = Set(numbers)
        let named = requested.isEmpty || !requested.isDisjoint(with: [drawing, reported, presenting].compactMap(\.self))
        let direct: InstanceState.Window? =
            switch drawing {
            case let number? where named: InstanceState.Window.described(number, in: connection)
            default: nil
            }
        switch direct {
        case let row? where !row.onScreen || !row.frame.contains(point): break
        case let row? where try InstanceState.Window.servers(among: [row], for: process).contains(row.owner): return WindowLanding(row, element: under, host: presenting)
        default: break
        }
        let holding = try InstanceState.Window.listed(in: connection, reading: []) { row in
            (row.owner == process || row.statusBar) && row.onScreen && (requested.isEmpty || requested.contains(row.number)) && row.frame.contains(point)
        }
        return switch holding.first(where: { $0.owner == process }) ?? holding.first {
        case let bar? where bar.owner != process:
            switch try await hit(at: point, root: { accessibility.systemWide }) {
            case let item? where (item.owner ?? item.process)?.pid == process: WindowLanding(bar, element: item, host: bar.number)
            default: nil
            }
        case let row? where row.number == drawing || row.number == reported: WindowLanding(row, element: under, host: row.number)
        case let row?: WindowLanding(row, element: nil, host: row.number)
        case nil: nil
        }
    }

    private static func hit(at point: CGPoint, root: () throws(AccessibilityError) -> Element) async throws(AutomationError) -> Element? {
        do throws(AccessibilityError) { return try await root().element(at: point) } catch {
            switch error.cause {
            case .unanswered, .unresponsive, .circuitOpen, .noSuchProcess: return nil
            default: throw AutomationError(error)
            }
        }
    }

    private static func descend(from host: Element, at point: CGPoint, depth: Int, seen: Set<Element>) async throws(AutomationError) -> Element {
        switch depth {
        case 1...:
            let children = try await AutomationError.catching { try await host.observations(\.children).available() ?? [] }
            let remote = children.filter { $0.process != host.process }
            let reads = await host.client.snapshots(remote.map { ($0, bounds) })
            let child = reads.lazy.compactMap { $0[case: \.success] }.first { $0.frame?.contains(point) == true }?.id.process
            return switch child {
            case let child?:
                switch try await hit(at: point, root: { () throws(AccessibilityError) in try host.client.application(child) }) {
                case let deeper? where deeper.process != host.process && !seen.contains(deeper): try await descend(from: deeper, at: point, depth: depth - 1, seen: seen.union([deeper]))
                case let deeper?: deeper
                case nil: host
                }
            default: host
            }
        default: return host
        }
    }

    // --- [SCROLLING]

    func scrolling(on session: ApplicationSession, windowRecords: IdentifiedArrayOf<WindowRecord>, policy: ActionPolicy) async throws(AutomationError) -> (area: ScrollArea, plan: PlannedStep?)? {
        let input: Input<PointerTarget>
        let windows: [CGWindowID]
        switch (action, self.target) {
        case (.input(let requested, let scope), nil) where requested.modifiers.isEmpty && requested.pacing.edge == nil: (input, windows) = (requested, scope)
        default: return nil
        }
        let distance: SIMD2<Double>
        let unit: CGScrollEventUnit
        switch input.contact {
        case .wheel(let by, let requested): (distance, unit) = (by, requested)
        default: return nil
        }
        let process = session.instance.process.pid
        let reached: WindowLanding?
        let target: Element
        switch input.path.first {
        case .element(let reference):
            reached = nil
            target = try await session.actionElement(reference)
        case .point(let point):
            reached = try await Self.window(holding: point, of: process, among: windows, windowRecords: windowRecords, on: session, policy: policy)
            switch reached?.element {
            case let hit?: target = hit
            case nil: return nil
            }
        case nil: return nil
        }
        let window = try await AutomationError.catching { try await target.access { $0.drawingWindow(using: windowRecords) } }
        let eligible = windows.isEmpty || windows.contains { $0 == reached?.number || $0 == reached?.host || $0 == window }
        let asked = (0..<SIMD2<Double>.scalarCount).filter { distance[$0] != 0 }
        let selected = try await target.nearest(within: session.policy.lineageLimit, includingRoot: true) { candidate async throws(AccessibilityError) -> ElementSnapshot<Element>? in
            let read = try await candidate.snapshot(Self.shape)
            return switch read.role {
            case .scrollArea where read.scrollSpan.map({ span in asked.contains { axis in span[axis] > 0 } }) ?? true: read
            default: nil
            }
        }
        switch selected {
        case let area? where eligible:
            let moving = asked.filter { axis in area.scrollSpan.map { $0[axis] > 0 } ?? true }
            let positions = try await ScrollArea.positions(of: area.id, along: moving)
            let host =
                reached?.host
                ?? area.frame.flatMap { frame in
                    (try? InstanceState.Window.listed(in: session.connection, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) })?.first?.number
                }
            let scroll = ScrollArea(element: area.id, frame: area.frame, window: window, host: host, positions: positions)
            let plan: ExecutionPlan?
            switch (InputRoute.Kind.allowed(from: from, through: policy.through).contains(.accessibility), unit, area.scrollSpan) {
            case (true, .pixel, let span?) where asked.count == 1 && input.pacing.isSinglePress:
                try await session.requireReachable(control: input.path.first?.element, window: window, point: input.path.first?.point.map { CGPoint(x: $0.at.x, y: $0.at.y) })
                plan = try await scroll.apply(distance, over: span)
            default: plan = nil
            }
            return (scroll, plan.map { PlannedStep(window: window, plan: $0) })
        default: return nil
        }
    }

    static func reach(
        _ element: Element, by contact: InputContact, revealing: Bool, within budget: Int
    ) async throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        let initial = try await AutomationError.catching { try await element.snapshot(placement) }
        let revealed: (tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?)?
        switch (revealing, initial.frame) {
        case (true, let frame?):
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let enclosing = try await element.nearest(within: budget) { ancestor async throws(AccessibilityError) -> (area: Element, frame: CGRect, span: SIMD2<Double>)? in
                let read = try await ancestor.snapshot(shape)
                return switch (read.role, read.frame, read.scrollSpan) {
                case (.scrollArea, let frame?, let span?) where !frame.contains(point): (ancestor, frame, span)
                default: nil
                }
            }
            switch enclosing {
            case let container?:
                let bounds = container.frame
                let location = SIMD2<Double>(point.x, point.y)
                let visible = (location .>= SIMD2<Double>(bounds.minX, bounds.minY)) .& (location .< SIMD2<Double>(bounds.maxX, bounds.maxY))
                let offset = (location - SIMD2<Double>(bounds.midX, bounds.midY)).replacing(with: SIMD2<Double>.zero, where: visible)
                revealed = try await ScrollArea.reveal(element, in: container.area, offset: offset, span: container.span)
            case nil: revealed = nil
            }
        default: revealed = nil
        }
        let surfaced: Result<Void, AutomationError>? =
            switch (revealing, initial.frame) {
            case (true, nil): try await element.performIfSupported(.scrollToVisibleAction)
            default: nil
            }
        let read: ElementSnapshot<Element> =
            switch (revealed, surfaced) {
            case (nil, nil): initial
            default: try await AutomationError.catching { try await element.snapshot(placement) }
            }
        let sample =
            switch Sample.aimed(within: read.frame, at: read.activation) {
            case let sample?: sample
            case nil: throw AutomationError.absent
            }
        let alternate: Result<Void, AutomationError>? =
            switch contact {
            case .hover where revealing: try await element.performIfSupported(.showAlternateUI)
            default: nil
            }
        let refused = [surfaced, alternate].compactMap { outcome -> StepOutcome.Attempt? in
            switch outcome {
            case .failure(let failure)?: .accessibility(failure)
            default: nil
            }
        }
        let window = read.values[.window]?.element
        let drawing: CGWindowID? =
            switch (read.window, window) {
            case (let current?, _): current
            case (nil, let window?): try await AutomationError.catching { try await window.access { $0.drawingWindowID } }
            case (nil, nil): nil
            }
        return (sample, drawing, (revealed?.tried ?? []) + refused, revealed?.scrolled)
    }
}

extension ElementSnapshot {
    fileprivate var scrollSpan: SIMD2<Double>? {
        switch (values[.contentSize]?.size, frame) {
        case (let content?, let frame?): SIMD2<Double>(content.width - frame.width, content.height - frame.height)
        default: nil
        }
    }
}

extension Element {
    fileprivate func performIfSupported(_ action: NSAccessibility.Action) async throws(AutomationError) -> Result<Void, AutomationError>? {
        do throws(AccessibilityError) {
            return switch try await supports(action) {
            case false: nil
            case true: .success(try await self.action(action)())
            }
        } catch where error.cause == .unansweredMayHaveRun || error.cause == .cancelled { throw AutomationError(error) } catch { return .failure(AutomationError(error)) }
    }
}

extension ActionStep.ScrollArea {
    fileprivate static func positions(of area: Element, along axes: [Int] = Array(0..<SIMD2<Double>.scalarCount)) async throws(AutomationError) -> [(axis: Int, bar: Element, value: Double)] {
        let (horizontal, vertical) = try await AutomationError.catching { try await area.observations(\.horizontalScrollBar, \.verticalScrollBar) }
        let bars = [horizontal, vertical]
        return try await axes.concurrentMap { axis async throws(AutomationError) -> (axis: Int, bar: Element, value: Double)? in
            switch try bars[axis].available(as: AutomationError.init) {
            case nil: return nil
            case let bar?:
                let read = try await AutomationError.catching { try await bar.observations(\.value).available() }
                return read?.number.map { (axis, bar, $0) }
            }
        }.compactMap(\.self)
    }

    fileprivate static func reveal(
        _ target: Element, in area: Element, offset: SIMD2<Double>, span: SIMD2<Double>
    ) async throws(AutomationError) -> (tried: [ActionStep.StepOutcome.Attempt], scrolled: ActionStep.StepOutcome.Scrolled?) {
        let answer = try await AutomationError.catching {
            try await area.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                _ = try target.receiver()
                return try raw.answer(to: .scrollToShowDescendant, passing: target.element, call: .action).answer
            }
        }
        let tried: [ActionStep.StepOutcome.Attempt] =
            switch answer {
            case .success: []
            case .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported, .notImplemented: [.accessibility(AutomationError(answer, process: area.process?.pid, call: .action))]
            default: throw AutomationError(answer, process: area.process?.pid, call: .action)
            }
        let axes = (0..<SIMD2<Double>.scalarCount).filter { answer == .success || span[$0] > 0 && offset[$0] != 0 }
        let bars = try await positions(of: area, along: axes)
        let moved = try await AutomationError.catching {
            try await Array(
                bars.async.map { position async throws(any Error) -> (axis: Int, value: Double?) in
                    let axis = position.axis
                    switch answer {
                    case .success: return (axis, position.value)
                    default:
                        let goal = min(max(position.value + offset[axis] / span[axis], 0), 1)
                        return switch goal {
                        case position.value: (axis, goal)
                        default: (axis, try await position.bar.access(priority: .high, call: .action) { raw throws(AccessibilityError) in try raw.scroll(to: goal) })
                        }
                    }
                })
        }
        let horizontal = moved.first { $0.axis == 0 }?.value
        let vertical = moved.first { $0.axis == 1 }?.value
        return switch (horizontal, vertical) {
        case (nil, nil): (tried, nil)
        default: (tried, ActionStep.StepOutcome.Scrolled(horizontal: horizontal, vertical: vertical, rows: nil, showing: []))
        }
    }

    fileprivate func apply(_ distance: SIMD2<Double>, over span: SIMD2<Double>) async throws(AutomationError) -> ActionStep.ExecutionPlan? {
        switch positions.first {
        case nil: return nil
        case let position?:
            let goal = min(max(position.value - distance[position.axis] / span[position.axis], 0), 1)
            do throws(AccessibilityError) {
                switch goal {
                case position.value: return .proven(.scrollLimit, route: nil)
                case _ where try await position.bar.value.writable():
                    try await position.bar.value(assign: .real(value: goal))
                    return .answered(.position(self))
                default: return nil
                }
            } catch where error.unsupportedWrite { return nil } catch where error.cause == .unansweredMayHaveRun { return .uncertain(.position(self)) } catch { throw AutomationError(error) }
        }
    }

    func sampled() async throws(AutomationError) -> Self {
        let readings = try await positions.concurrentMap { position async throws(AutomationError) in
            let value = try await AutomationError.catching { try await position.bar.value().number.required() }
            return (axis: position.axis, bar: position.bar, value: value)
        }
        return Self(element: element, frame: frame, window: window, host: host, positions: readings)
    }

    func movement() async throws(AutomationError) -> ActionStep.StepOutcome.Proof? {
        let current = try await sampled()
        let changed = zip(positions, current.positions).first { before, after in before.value != after.value }
        return changed.map { _ in .value }
    }

    func report(within budget: Int) async throws(AutomationError) -> ActionStep.StepOutcome.Scrolled {
        let axes = try await Self.positions(of: element)
        let contents = try await AutomationError.catching { try await element.observations(\.contents).available() ?? [] }
        let list = try await contents.async.map { document in
            await Result { () async throws(AccessibilityError) -> (rows: [Element], count: Int?)? in
                let rows = try await document.observations(\.visibleRows).available() ?? []
                return switch rows.isEmpty {
                case true: nil
                case false: (rows, try? await document.rows.count())
                }
            }
        }.first { result in
            switch result {
            case .success(nil): false
            case .success(.some), .failure: true
            }
        }?.mapError(AutomationError.init).get()
        let reads = await element.client.snapshots((list?.rows ?? []).map { ($0, Self.rowRequest) })
        let rows = try await reads.concurrentMap { outcome async throws(AutomationError) -> ActionStep.StepOutcome.Scrolled.Row? in
            let row = try outcome.available(as: AutomationError.init)
            return switch (row, row?.values[.index]?.index) {
            case (let row?, let index?) where row.frame.map({ frame?.intersects($0) ?? true }) ?? true: try await .init(index: index, label: label(of: row, within: budget)?.text)
            default: nil
            }
        }.compactMap(\.self)
        return ActionStep.StepOutcome.Scrolled(horizontal: axes.first { $0.axis == 0 }?.value, vertical: axes.first { $0.axis == 1 }?.value, rows: list?.count, showing: rows)
    }

    private func label(of row: ElementSnapshot<Element>, within budget: Int) async throws(AutomationError) -> Control.Label? {
        switch row.label(recognized: nil) {
        case _ where !row.canDisclose: nil
        case let label?: label
        case nil:
            try await AutomationError.catching {
                try await row.id.traverse(order: .depthFirst, budget: budget).firstReading { event async throws(AccessibilityError) -> Control.Label? in
                    switch event {
                    case .element(let target, _):
                        let cell = try await target.snapshot(Self.cellRequest)
                        return switch cell.canDisclose {
                        case true: cell.cellLabel()
                        case false: nil
                        }
                    case .failure(_, let reason): throw reason
                    case .limit: return nil
                    }
                }
            }
        }
    }
}

extension AXUIElement {
    func scroll(to goal: Double) throws(AccessibilityError) -> Double? {
        try set(.value, to: .real(value: goal))
        return try value(.value)?.number
    }
}
