internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Processes
internal import System
internal import WindowServer

// --- [VALUES] --------------------------------------------------------------------------

private let pointerPlacement = ElementSnapshotRequest(attributes: [.activationPoint, .position, .size, Element.Names().frame.name, .window], details: [.window])
private let scrollShape = ElementSnapshotRequest(attributes: [.role, .position, .size, Element.Names().frame.name, .contentSize])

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
        private static let rowRequest = ElementSnapshotRequest(
            attributes: [.position, .size, Element.Names().frame.name, .index, .title, .description, .attributedDescription, .filename], excludingProtectedContent: true)
        private static let cellRequest = ElementSnapshotRequest(attributes: [.title, .description, .attributedDescription, .filename, .value], excludingProtectedContent: true)

        struct Position: Sendable {
            let axis: Int
            let bar: Element
            let value: Double
            let goal: Double?
        }

        let element: Element
        let frame: CGRect?
        let window: CGWindowID?
        let host: CGWindowID?
        let positions: [Position]

        var readBack: ReadBack? { positions.first.map { _ in .position(self) } }
    }
}

extension ActionStep.ScrollArea {
    fileprivate static func positions(of area: Element, along axes: [Int]? = nil, shiftingBy shift: (offset: SIMD2<Double>, span: SIMD2<Double>)? = nil) async throws(AutomationError) -> [Position] {
        let (horizontal, vertical) = try await AutomationError.catching { try await area.observations(\.horizontalScrollBar, \.verticalScrollBar) }
        let bars = [horizontal, vertical]
        return try await (axes ?? Array(bars.indices)).concurrentMap { axis async throws(AutomationError) -> Position? in
            switch try bars[axis].available(as: AutomationError.init) {
            case nil: return nil
            case let bar?:
                return try await AutomationError.catching {
                    switch shift {
                    case let shift?:
                        let (current, minimum, maximum) = try await bar.observations(\.value, \.minValue, \.maxValue)
                        let lower = try minimum.available()?.number.required() ?? 0
                        let upper = try maximum.available()?.number.required() ?? 1
                        return try current.available()?.number.map { value in
                            let delta = shift.offset[axis] / shift.span[axis] * (upper - lower)
                            let goal = lower < upper && lower <= value && value <= upper && delta.isFinite ? min(max(value + delta, lower), upper) : nil
                            return Position(axis: axis, bar: bar, value: value, goal: goal)
                        }
                    case nil: return try await bar.observations(\.value).available()?.number.map { Position(axis: axis, bar: bar, value: $0, goal: nil) }
                    }
                }
            }
        }.compactMap(\.self)
    }

    // --- [INSPECTION]

    func sampled() async throws(AutomationError) -> Self {
        let readings = try await positions.concurrentMap { position async throws(AutomationError) in
            let value = try await AutomationError.catching { try await position.bar.value().number.required() }
            return Position(axis: position.axis, bar: position.bar, value: value, goal: nil)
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
                do throws(AccessibilityError) { return try await rows.isEmpty ? nil : (rows, document.rows.count()) } catch where error.cause != .cancelled { return (rows, nil) }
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
            case (let row?, let index?) where row.frame.map({ frame?.intersection($0).isFiniteNonEmpty ?? true }) ?? true: try await .init(index: index, label: label(of: row, within: budget)?.text)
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

    fileprivate static func reveal(_ target: Element, at point: CGPoint?, in area: ElementSnapshot<Element>, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) {
        try AutomationError.checkCancellation()
        func submit() async throws(AutomationError) -> Bool {
            do throws(AccessibilityError) {
                try await area.id.scrollToShow(target)
                return true
            } catch where error.isUnsupportedWrite || error.cause == .accessibility(AccessibilityStatus(.illegalArgument)) {
                progress.tried.append(.accessibility(AutomationError(error)))
                return try await point == nil ? false : target.performIfSupported(.scrollToVisibleAction, recording: &progress.tried)
            } catch { throw AutomationError(error) }
        }
        let empty = ActionStep.StepOutcome.Scrolled(horizontal: nil, vertical: nil, rows: nil, showing: [])
        switch (point, area.frame, area.scrollSpan) {
        case _ where try await submit():
            progress.scrolled = progress.scrolled ?? empty
            let readings = try await positions(of: area.id)
            progress.scrolled = .init(horizontal: readings.first { $0.axis == 0 }?.value, vertical: readings.first { $0.axis == 1 }?.value, rows: nil, showing: [])
        case (let point?, let frame?, let span?):
            let location = SIMD2<Double>(point.x, point.y)
            let visible = (location .>= SIMD2<Double>(frame.minX, frame.minY)) .& (location .< SIMD2<Double>(frame.maxX, frame.maxY))
            let axes = (0..<SIMD2<Double>.scalarCount).filter { !visible[$0] && span[$0] > 0 }
            let offset = location - SIMD2<Double>(frame.midX, frame.midY)
            let bars: [Position] = try await axes.isEmpty ? [] : positions(of: area.id, along: axes, shiftingBy: (offset, span))
            var moved = [Double?](repeating: nil, count: SIMD2<Double>.scalarCount)
            try await bars.async.forEach { position async throws(AutomationError) in
                try AutomationError.checkCancellation()
                let axis = position.axis
                switch position.goal {
                case let goal? where goal != position.value:
                    let observed = try await AutomationError.catching {
                        try await position.bar.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                            try raw.set(.value, to: .real(value: goal))
                            return Result { () throws(AccessibilityError) in try raw.value(.value)?.number.required() }
                        }
                    }
                    progress.scrolled = progress.scrolled ?? empty
                    moved[axis] = try AutomationError.catching { try observed.get().required(or: .unanswered) }
                    progress.scrolled = .init(horizontal: moved[0], vertical: moved[1], rows: nil, showing: [])
                case .some, nil: ()
                }
            }
        default: break
        }
        try AutomationError.checkCancellation()
    }

    fileprivate func apply() async throws(AutomationError) -> ActionStep.ExecutionPlan? {
        switch positions.first {
        case nil: return nil
        case let position?:
            do throws(AccessibilityError) {
                switch position.goal {
                case position.value?: return .proven(.scrollLimit, route: nil)
                case let goal? where try await position.bar.value.isWritable():
                    try AccessibilityError.checkCancellation()
                    try await position.bar.value(assign: .real(value: goal))
                    return .answered(.position(self))
                default: return nil
                }
            } catch where error.isUnsupportedWrite { return nil } catch where error.cause == .unansweredMayHaveRun { return .uncertain(.position(self)) } catch { throw AutomationError(error) }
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
            let reads = await host.client.snapshots(remote.map { ($0, ElementSnapshotRequest(attributes: [.position, .size, Element.Names().frame.name])) })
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
            let shift = isAccessible && unit == .pixel && input.pacing.isSinglePress && asked.count == 1 ? area.scrollSpan.map { (offset: -distance, span: $0) } : nil
            let positions = try await ActionStep.ScrollArea.positions(of: area.id, along: moving, shiftingBy: shift)
            let host: CGWindowID? =
                switch (reached?.host, area.frame) {
                case (let host?, _): host
                case (nil, let frame?):
                    try InstanceState.Window.listed(in: session.connection, among: records, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }.first?
                        .number
                case (nil, nil): nil
                }
            let scroll = ActionStep.ScrollArea(element: area.id, frame: area.frame, window: window, host: host, positions: positions)
            let plan: ActionStep.ExecutionPlan?
            switch shift {
            case .some:
                try await session.requireReachable(control: input.path.first?.element, window: window, point: input.path.first?.point?.point)
                plan = try await scroll.apply()
            default: plan = nil
            }
            return (scroll, plan.map { ActionStep.PlannedStep(window: window, plan: $0) })
        default: return nil
        }
    }

    func placement(of initial: ElementSnapshot<Element>, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) -> (ActionStep.Sample, ElementSnapshot<Element>) {
        let element = initial.id
        let aimed = ActionStep.Sample.aimed(within: initial.frame, at: initial.activation)
        let enclosing: ElementSnapshot<Element>? =
            try await isAccessible
            ? AutomationError.catching {
                try await element.firstAncestor(reading: scrollShape, budget: session.policy.limits.lineage) { read in
                    switch (read.role, read.frame, aimed?.point) {
                    case (.scrollArea, _, nil): read
                    case (.scrollArea, let frame?, let point?) where frame.isFiniteNonEmpty && !frame.contains(point): read
                    default: nil
                    }
                }
            } : nil
        do throws(AutomationError) {
            switch (aimed, enclosing) {
            case (nil, nil) where !isAccessible: throw .absent
            case (nil, _) where try await element.performIfSupported(.scrollToVisibleAction, recording: &progress.tried):
                progress.scrolled = progress.scrolled ?? .init(horizontal: nil, vertical: nil, rows: nil, showing: [])
            case (_, let area?): try await ActionStep.ScrollArea.reveal(element, at: aimed?.point, in: area, recording: &progress)
            case (_, nil): return (try AutomationError.require(aimed, or: .absent), initial)
            }
        } catch where error == .unansweredMayHaveRun {
            let after = await Result { () async throws(AccessibilityError) in try await element.snapshot(pointerPlacement) }
            switch after {
            case .success(let observed) where observed.frame != nil && observed.frame != initial.frame:
                progress.scrolled = progress.scrolled ?? .init(horizontal: nil, vertical: nil, rows: nil, showing: [])
            case .success: break
            case .failure(let failure): progress.observationFailure = AutomationError(failure)
            }
            throw error
        }
        let read = try await AutomationError.catching { try await element.snapshot(pointerPlacement) }
        let bounds = try AutomationError.require(read.frame, or: .absent)
        let frame = try await AutomationError.catching {
            try await element.traverse(through: .parent, budget: session.policy.limits.lineage).reduce(bounds) { visible, event in
                switch event {
                case .element(let ancestor, _):
                    let area = try await ancestor.snapshot(scrollShape)
                    let viewport = area.role == .scrollArea ? area.frame ?? (ancestor == enclosing?.id ? enclosing?.frame : nil) : nil
                    return viewport.map(visible.intersection) ?? visible
                case .failure(_, let error): throw error
                case .limit(let limit): throw AccessibilityError.incomplete(limit)
                }
            }
        }
        return (try AutomationError.require(ActionStep.Sample.aimed(within: frame, at: read.activation), or: .outsideWindow), read)
    }

    func reach(_ element: Element, by contact: InputContact, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?) {
        let initial = try await AutomationError.catching { try await element.snapshot(pointerPlacement) }
        let (sample, read) = try await placement(of: initial, recording: &progress)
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
        case (let content?, let frame?) where frame.isFiniteNonEmpty: SIMD2<Double>(content.width - frame.width, content.height - frame.height)
        default: nil
        }
    }
}

extension Element {
    fileprivate func performIfSupported(_ action: NSAccessibility.Action, recording attempts: inout [ActionStep.StepOutcome.Attempt]) async throws(AutomationError) -> Bool {
        do throws(AccessibilityError) { return try await self.action(action).performIfOffered() } catch where error.cause == .unansweredMayHaveRun || error.cause == .cancelled {
            throw AutomationError(error)
        } catch where action == .showAlternateUI || error.isUnsupportedWrite || error.cause == .accessibility(AccessibilityStatus(.actionUnsupported)) {
            attempts.append(.accessibility(AutomationError(error)))
            return false
        } catch { throw AutomationError(error) }
    }
}

extension AXUIElement {
    func scroll(to goal: Double) throws(AccessibilityError) -> Double? {
        try set(.value, to: .real(value: goal))
        return try value(.value)?.number
    }
}
