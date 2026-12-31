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

// --- [VALUES] --------------------------------------------------------------------------

private let scrollShape = ElementSnapshotRequest(attributes: [.role, .position, .size, .contentSize])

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

    // --- [INSPECTION]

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
                return rows.isEmpty ? nil : (rows, try? await document.rows.count())
            }
        }.first { result in
            switch result {
            case .success(let found): found != nil
            case .failure: true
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
                        return cell.canDisclose ? cell.cellLabel()?.label : nil
                    case .failure(_, let reason): throw reason
                    case .limit: return nil
                    }
                }
            }
        }
    }

    // --- [ADJUSTMENT]

    fileprivate static func reveal(
        _ target: Element, in area: Element, offset: SIMD2<Double>, span: SIMD2<Double>
    ) async throws(AutomationError) -> (tried: [ActionStep.StepOutcome.Attempt], scrolled: ActionStep.StepOutcome.Scrolled?) {
        let refusal: AccessibilityError?
        do throws(AccessibilityError) {
            try await area.scrollToShow(target)
            refusal = nil
        } catch where error.unsupportedWrite || error.cause == .accessibility(AccessibilityStatus(.illegalArgument)) { refusal = error } catch { throw AutomationError(error) }
        let axes = (0..<SIMD2<Double>.scalarCount).filter { refusal == nil || span[$0] > 0 && offset[$0] != 0 }
        let bars = try await positions(of: area, along: axes)
        let moved = try await AutomationError.catching {
            try await Array(
                bars.async.map { position async throws(any Error) -> (axis: Int, value: Double?) in
                    let shift = refusal == nil ? 0 : offset[position.axis] / span[position.axis]
                    let goal = min(max(position.value + shift, 0), 1)
                    try AccessibilityError.checkCancellation()
                    switch goal {
                    case position.value: return (position.axis, goal)
                    default: return (position.axis, try await position.bar.access(priority: .high, call: .action) { raw throws(AccessibilityError) in try raw.scroll(to: goal) } ?? goal)
                    }
                })
        }
        try AutomationError.checkCancellation()
        let tried = refusal.map { [ActionStep.StepOutcome.Attempt.accessibility(AutomationError($0))] } ?? []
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Execution {

    // --- [HIT_TESTING]

    func landing(holding sample: ActionStep.Sample, among numbers: [CGWindowID] = [], of owner: pid_t? = nil) async throws(AutomationError) -> ActionStep.WindowLanding? {
        let (accessibility, connection, process) = (session.accessibility, session.connection, owner ?? self.process)
        let point = sample.point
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
        let reported = try await AutomationError.catching { try await under?.reportedWindow }
        let drawing = reported.flatMap { number in under?.process.flatMap { receiver in records.projected(number, receiver: receiver.pid, owner: under?.applicationProcess?.pid ?? receiver.pid)?.id } }
        let presenting = try await first == under ? reported : AutomationError.catching { try await first?.reportedWindow }
        let requested = Set(numbers)
        let named = requested.isEmpty || !requested.isDisjoint(with: [drawing, reported, presenting].compactMap(\.self))
        let direct = (named ? drawing : nil).flatMap { number in InstanceState.Window.described(number, in: connection) }
        switch direct {
        case let row? where !row.onScreen || !row.frame.contains(point): break
        case let row? where try InstanceState.Window.servers(among: [row], for: process).contains(row.owner): return ActionStep.WindowLanding(row, element: under, host: presenting)
        default: break
        }
        let holding = try InstanceState.Window.listed(in: connection, reading: []) { row in
            (row.owner == process || row.statusBar) && row.onScreen && (requested.isEmpty || requested.contains(row.number)) && row.frame.contains(point)
        }
        return switch holding.first(where: { $0.owner == process }) ?? holding.first {
        case let bar? where bar.owner != process:
            switch try await hit(at: point, root: { accessibility.systemWide }) {
            case let item? where item.applicationProcess?.pid == process: ActionStep.WindowLanding(bar, element: item, host: bar.number)
            default: nil
            }
        case let row?: ActionStep.WindowLanding(row, element: row.number == drawing || row.number == reported ? under : nil, host: row.number)
        case nil: nil
        }
    }

    private func hit(at point: CGPoint, root: () throws(AccessibilityError) -> Element) async throws(AutomationError) -> Element? {
        do throws(AccessibilityError) { return try await root().element(at: point) } catch {
            switch error.cause {
            case .unanswered, .unresponsive, .circuitOpen, .noSuchProcess: return nil
            default: throw AutomationError(error)
            }
        }
    }

    private func descend(from host: Element, at point: CGPoint, depth: Int, seen: Set<Element>) async throws(AutomationError) -> Element {
        switch depth {
        case 1...:
            let children = try await AutomationError.catching { try await host.observations(\.children).available() ?? [] }
            let remote = children.filter { $0.process != host.process }
            let reads = await host.client.snapshots(remote.map { ($0, ElementSnapshotRequest(attributes: [.position, .size])) })
            let child = reads.lazy.compactMap { $0.success }.first { $0.frame?.contains(point) == true }?.id.process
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

    // --- [TARGETING]

    func scrolling() async throws(AutomationError) -> (area: ActionStep.ScrollArea, plan: ActionStep.PlannedStep?)? {
        let input: Input<ActionStep.PointerTarget>
        let windows: [CGWindowID]
        switch (step.action, step.target) {
        case (.input(let requested, let scope), nil) where requested.modifiers.isEmpty && requested.pacing.edge == nil: (input, windows) = (requested, scope)
        default: return nil
        }
        let distance: SIMD2<Double>
        let unit: CGScrollEventUnit
        switch input.contact {
        case .wheel(let by, let requested): (distance, unit) = (by, requested)
        default: return nil
        }
        let reached: ActionStep.WindowLanding?
        let target: Element
        switch input.path.first {
        case .element(let reference):
            reached = nil
            target = try await session.actionElement(reference)
        case .point(let point):
            reached = try await landing(holding: point, among: windows)
            switch reached?.element {
            case let hit?: target = hit
            case nil: return nil
            }
        case nil: return nil
        }
        let window = try await AutomationError.catching { try await target.access { raw throws(AccessibilityError) in try raw.drawingWindow(using: records) } }
        let eligible = windows.isEmpty || windows.contains { $0 == reached?.number || $0 == reached?.host || $0 == window }
        let asked = (0..<SIMD2<Double>.scalarCount).filter { distance[$0] != 0 }
        let selected = try await AutomationError.catching {
            try await target.firstAncestor(reading: scrollShape, includingRoot: true, budget: session.policy.limits.lineage) { read in
                read.role == .scrollArea && read.scrollSpan.map { span in asked.contains { axis in span[axis] > 0 } } != false ? read : nil
            }
        }
        switch selected {
        case let area? where eligible:
            let moving = asked.filter { axis in area.scrollSpan.map { $0[axis] > 0 } ?? true }
            let positions = try await ActionStep.ScrollArea.positions(of: area.id, along: moving)
            let host =
                reached?.host
                ?? area.frame.flatMap { frame in
                    (try? InstanceState.Window.listed(in: session.connection, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) })?.first?.number
                }
            let scroll = ActionStep.ScrollArea(element: area.id, frame: area.frame, window: window, host: host, positions: positions)
            let plan: ActionStep.ExecutionPlan?
            switch (isAccessible, unit, area.scrollSpan) {
            case (true, .pixel, let span?) where asked.count == 1 && input.pacing.isSinglePress:
                try await session.requireReachable(control: input.path.first?.element, window: window, point: input.path.first?.point?.point)
                plan = try await scroll.apply(distance, over: span)
            default: plan = nil
            }
            return (scroll, plan.map { ActionStep.PlannedStep(window: window, plan: $0) })
        default: return nil
        }
    }

    func reach(
        _ element: Element, by contact: InputContact
    ) async throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?, tried: [ActionStep.StepOutcome.Attempt], scrolled: ActionStep.StepOutcome.Scrolled?) {
        let placement = ElementSnapshotRequest(attributes: [.activationPoint, .position, .size, .window], details: [.window])
        let initial = try await AutomationError.catching { try await element.snapshot(placement) }
        let revealed: (tried: [ActionStep.StepOutcome.Attempt], scrolled: ActionStep.StepOutcome.Scrolled?)?
        switch (isAccessible, initial.frame) {
        case (true, let frame?):
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let enclosing = try await AutomationError.catching {
                try await element.firstAncestor(reading: scrollShape, budget: session.policy.limits.lineage) { read -> (area: Element, frame: CGRect, span: SIMD2<Double>)? in
                    switch (read.role, read.frame, read.scrollSpan) {
                    case (.scrollArea, let frame?, let span?) where !frame.contains(point): (read.id, frame, span)
                    default: nil
                    }
                }
            }
            switch enclosing {
            case let container?:
                let bounds = container.frame
                let location = SIMD2<Double>(point.x, point.y)
                let visible = (location .>= SIMD2<Double>(bounds.minX, bounds.minY)) .& (location .< SIMD2<Double>(bounds.maxX, bounds.maxY))
                let offset = (location - SIMD2<Double>(bounds.midX, bounds.midY)).replacing(with: SIMD2<Double>.zero, where: visible)
                revealed = try await ActionStep.ScrollArea.reveal(element, in: container.area, offset: offset, span: container.span)
            case nil: revealed = nil
            }
        default: revealed = nil
        }
        let surfaced = try await isAccessible && initial.frame == nil ? element.performIfSupported(.scrollToVisibleAction) : nil
        let read = try await revealed == nil && surfaced == nil ? initial : AutomationError.catching { try await element.snapshot(placement) }
        let sample = try AutomationError.require(ActionStep.Sample.aimed(within: read.frame, at: read.activation), or: .absent)
        let alternate = try await isAccessible && contact == .hover ? element.performIfSupported(.showAlternateUI) : nil
        let refused = [surfaced, alternate].compactMap { outcome in outcome?.failure.map(ActionStep.StepOutcome.Attempt.accessibility) }
        let drawing = try await AutomationError.catching { try await read.window == nil ? read.values[.window]?.element?.reportedWindow : read.window }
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
            let isOffered = try await supports(action)
            try AccessibilityError.checkCancellation()
            return try await isOffered ? .success(self.action(action)()) : nil
        } catch where error.cause == .unansweredMayHaveRun || error.cause == .cancelled { throw AutomationError(error) } catch { return .failure(AutomationError(error)) }
    }
}

extension AXUIElement {
    func scroll(to goal: Double) throws(AccessibilityError) -> Double? {
        try set(.value, to: .real(value: goal))
        return try value(.value)?.number
    }
}
