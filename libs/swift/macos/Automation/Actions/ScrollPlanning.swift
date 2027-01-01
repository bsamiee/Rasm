internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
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
        try await sampled().positions.elementsEqual(positions) { current, prior in current.value == prior.value } ? nil : .value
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

    fileprivate static func reveal(_ target: Element, in area: Element, offset: SIMD2<Double>, span: SIMD2<Double>, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) {
        try AutomationError.checkCancellation()
        let delivered: Bool
        do throws(AccessibilityError) {
            try await area.scrollToShow(target)
            delivered = true
        } catch where error.unsupportedWrite || error.cause == .accessibility(AccessibilityStatus(.illegalArgument)) {
            progress.tried.append(.accessibility(AutomationError(error)))
            delivered = false
        } catch { throw AutomationError(error) }
        let axes = (0..<SIMD2<Double>.scalarCount).filter { delivered || span[$0] > 0 && offset[$0] != 0 }
        let empty = ActionStep.StepOutcome.Scrolled(horizontal: nil, vertical: nil, rows: nil, showing: [])
        progress.scrolled = progress.scrolled ?? (delivered ? empty : nil)
        let bars = try await positions(of: area, along: axes)
        var moved = [Double?](repeating: nil, count: SIMD2<Double>.scalarCount)
        do throws(AccessibilityError) {
            try await bars.async.forEach { position async throws(AccessibilityError) in
                try AccessibilityError.checkCancellation()
                let axis = position.axis
                let goal = delivered ? position.value : min(max(position.value + offset[axis] / span[axis], 0), 1)
                switch goal {
                case position.value: moved[axis] = goal
                default:
                    let observed = try await position.bar.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                        try raw.set(.value, to: .real(value: goal))
                        return Result { () throws(AccessibilityError) in try raw.value(.value)?.number.required() }
                    }
                    progress.scrolled = progress.scrolled ?? empty
                    moved[axis] = try observed.get().required(or: .unanswered)
                }
                progress.scrolled = .init(horizontal: moved[0], vertical: moved[1], rows: nil, showing: [])
            }
        } catch { throw AutomationError(error) }
        try AutomationError.checkCancellation()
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
                    try AccessibilityError.checkCancellation()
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
        switch step.action {
        case .input(let requested, let scope) where step.target == nil && requested.modifiers.isEmpty && requested.pacing.edge == nil: (input, windows) = (requested, scope)
        default: return nil
        }
        let distance: SIMD2<Double>
        let unit: CGScrollEventUnit
        let target: Element
        let reached: ActionStep.WindowLanding?
        switch (input.contact, input.path.first) {
        case (.wheel(let by, let mode), .element(let reference)): (distance, unit, target, reached) = try await (by, mode, session.actionElement(reference), nil)
        case (.wheel(let by, let mode), .point(let point)):
            reached = try await landing(holding: point, among: windows)
            switch reached?.element {
            case let element?: (distance, unit, target) = (by, mode, element)
            case nil: return nil
            }
        default: return nil
        }
        let window: CGWindowID? =
            switch reached {
            case let hit?: hit.number
            case nil: try await AutomationError.catching { try await target.access { raw throws(AccessibilityError) in try raw.drawingWindow(using: records) } }
            }
        let eligible = windows.isEmpty || windows.contains { $0 == reached?.host || $0 == window }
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

    func reach(_ element: Element, by contact: InputContact, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?) {
        let placement = ElementSnapshotRequest(attributes: [.activationPoint, .position, .size, .window], details: [.window])
        let initial = try await AutomationError.catching { try await element.snapshot(placement) }
        let revealed: Bool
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
                try await ActionStep.ScrollArea.reveal(element, in: container.area, offset: offset, span: container.span, recording: &progress)
                revealed = true
            case nil: revealed = false
            }
        default: revealed = false
        }
        let surfaced = try await isAccessible && initial.frame == nil ? element.performIfSupported(.scrollToVisibleAction, recording: &progress.tried) : nil
        progress.scrolled = progress.scrolled ?? (surfaced == true ? .init(horizontal: nil, vertical: nil, rows: nil, showing: []) : nil)
        let read = try await !revealed && surfaced == nil ? initial : AutomationError.catching { try await element.snapshot(placement) }
        let sample = try AutomationError.require(ActionStep.Sample.aimed(within: read.frame, at: read.activation), or: .absent)
        _ = try await isAccessible && contact == .hover ? element.performIfSupported(.showAlternateUI, recording: &progress.tried) : nil
        do throws(AccessibilityError) {
            switch try read.metadata.window.required(or: .missing).get() {
            case let number?: return (sample, number)
            case nil:
                let parent = try Result { () throws(AccessibilityError) in try read.value(\.window) }.observedValue
                return (sample, try await parent?.reportedWindow)
            }
        } catch { throw AutomationError(error) }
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
    fileprivate func performIfSupported(_ action: NSAccessibility.Action, recording attempts: inout [ActionStep.StepOutcome.Attempt]) async throws(AutomationError) -> Bool? {
        do throws(AccessibilityError) {
            return try await access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                let answer = try raw.performIfOffered(action)
                try answer?.check(call: .action)
                return answer.map { _ in true }
            }
        } catch where error.cause == .unansweredMayHaveRun || error.cause == .cancelled { throw AutomationError(error) } catch {
            attempts.append(.accessibility(AutomationError(error)))
            return false
        }
    }
}

extension AXUIElement {
    func performIfOffered(_ action: NSAccessibility.Action) throws(AccessibilityError) -> AXError? {
        let offered = try actions().contains(action)
        try AccessibilityError.checkCancellation()
        return try offered ? performAction(action) : nil
    }

    func scroll(to goal: Double) throws(AccessibilityError) -> Double? {
        try set(.value, to: .real(value: goal))
        return try value(.value)?.number
    }
}
