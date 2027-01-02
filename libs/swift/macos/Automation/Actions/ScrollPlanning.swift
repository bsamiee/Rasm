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

private let pointerPlacement = ElementSnapshotRequest(attributes: [.activationPoint, .position, .size, .frame, .window], details: [.window])
private let scrollShape = ElementSnapshotRequest(attributes: [.role, .position, .size, .frame, .contentSize])

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct WindowHit: Sendable {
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
        private static let rowRequest = ElementSnapshotRequest(attributes: [.position, .size, .frame, .index, .title, .description, .attributedDescription, .filename], excludingProtectedContent: true)
        private static let cellRequest = ElementSnapshotRequest(attributes: [.title, .description, .attributedDescription, .filename, .value], excludingProtectedContent: true)

        struct Position: Sendable {
            static let axes = Array(0..<SIMD2<Double>.scalarCount)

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
        return try await (axes ?? Position.axes).concurrentMap { axis async throws(AutomationError) -> Position? in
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
                do throws(AccessibilityError) { return try await rows.isEmpty ? nil : (rows, document.rows.count()) } catch where error != .cancelled { return (rows, nil) }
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
            let isShown = row?.frame.map { bounds in frame?.intersection(bounds).isFiniteNonEmpty ?? true } ?? true
            return switch (row, row?.values[.index]?.index) {
            case (let row?, let index?) where isShown: try await .init(index: index, label: label(of: row, within: budget)?.text)
            case (.some, .some), (nil, _), (_, nil): nil
            }
        }.compactMap(\.self)
        return ActionStep.StepOutcome.Scrolled(axes.map { ($0.axis, $0.value) }, rows: list?.count, showing: rows)
    }

    func reported(in session: ApplicationSession, within budget: Int) async -> Result<ActionStep.StepOutcome.Scrolled, AutomationError> {
        await session.invalidate(window: host ?? window)
        return await Result { () async throws(AutomationError) in try await report(within: budget) }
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
            } catch where error.isUnsupportedWrite || error == .accessibility(AccessibilityStatus(.illegalArgument)) {
                progress.tried.append(.accessibility(AutomationError(error)))
                return try await target.performIfSupported(.scrollToVisibleAction, where: point != nil, recording: &progress.tried)
            } catch { throw AutomationError(error) }
        }
        let isShown = try await submit()
        progress.scrolled = isShown ? progress.scrolled ?? .init() : progress.scrolled
        let adjusted = try await isShown ? [] : adjustments(toward: point, in: area)
        var moved: [(axis: Int, value: Double)] = []
        try await adjusted.async.forEach { position, goal async throws(AutomationError) in
            try AutomationError.checkCancellation()
            let observed = try await AutomationError.catching {
                try await position.bar.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                    try raw.set(.value, to: .real(value: goal))
                    return Result { () throws(AccessibilityError) in try raw.value(.value)?.number.required() }
                }
            }
            progress.scrolled = progress.scrolled ?? .init()
            moved.append((position.axis, try AutomationError.catching { try observed.get().required(or: .unanswered) }))
            progress.scrolled = .init(moved)
        }
        let readings = try await isShown ? positions(of: area.id).map { ($0.axis, $0.value) } : moved
        progress.scrolled = readings.isEmpty ? progress.scrolled : .init(readings)
        try AutomationError.checkCancellation()
    }

    private static func adjustments(toward point: CGPoint?, in area: ElementSnapshot<Element>) async throws(AutomationError) -> [(position: Position, goal: Double)] {
        switch (point, area.frame, area.scrollSpan) {
        case (let point?, let frame?, let span?):
            let location = SIMD2<Double>(point.x, point.y)
            let visible = (location .>= SIMD2<Double>(frame.minX, frame.minY)) .& (location .< SIMD2<Double>(frame.maxX, frame.maxY))
            let axes = Position.axes.filter { !visible[$0] && span[$0] > 0 }
            let offset = location - SIMD2<Double>(frame.midX, frame.midY)
            let bars = try await axes.isEmpty ? [] : positions(of: area.id, along: axes, shiftingBy: (offset, span))
            return bars.compactMap { position in position.goal.flatMap { goal in goal == position.value ? nil : (position, goal) } }
        case (nil, _, _), (_, nil, _), (_, _, nil): return []
        }
    }

    fileprivate func apply() async throws(AutomationError) -> ActionStep.ExecutionPlan? {
        do throws(AccessibilityError) {
            switch (positions.first, positions.first?.goal) {
            case (let position?, let goal?) where goal == position.value: return .proven(.scrollLimit, route: nil)
            case (let position?, let goal?) where try await position.bar.value.isWritable():
                try AccessibilityError.checkCancellation()
                try await position.bar.value(assign: .real(value: goal))
                return .answered(.position(self))
            case (_, _): return nil
            }
        } catch .unansweredMayHaveRun { return .uncertain(.position(self)) } catch where error.isUnsupportedWrite { return nil } catch { throw AutomationError(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep.Execution {

    // --- [HIT_TESTING]

    func hitTest(at sample: ActionStep.Sample, among numbers: [CGWindowID] = [], of owner: pid_t? = nil) async throws(AutomationError) -> ActionStep.WindowHit? {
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
        let direct = try (named ? drawing : nil).flatMap { number in InstanceState.Window.described(number, in: connection) }.flatMap { row throws(AutomationError) -> ActionStep.WindowHit? in
            let isServed = try row.onScreen && row.frame.contains(point) ? InstanceState.Window.servers(among: [row], for: process).contains(row.owner) : false
            return isServed ? ActionStep.WindowHit(row, element: under, host: presenting) : nil
        }
        let holding =
            try direct == nil
            ? InstanceState.Window.listed(in: connection, reading: []) { row in
                (row.owner == process || row.statusBar) && row.onScreen && (requested.isEmpty || requested.contains(row.number)) && row.frame.contains(point)
            } : []
        let holder = holding.first { $0.owner == process } ?? holding.first
        switch (direct, holder) {
        case (let direct?, _): return direct
        case (nil, let bar?) where bar.owner != process:
            let item = try await hit(at: point) { accessibility.systemWide }
            return item?.applicationProcess?.pid == process ? ActionStep.WindowHit(bar, element: item, host: bar.number) : nil
        case (nil, let row?): return ActionStep.WindowHit(row, element: row.number == drawing || row.number == reported ? under : nil, host: row.number)
        case (nil, nil): return nil
        }
    }

    private func hit(at point: CGPoint, root: () throws(AccessibilityError) -> Element) async throws(AutomationError) -> Element? {
        do throws(AccessibilityError) { return try await root().hitTest(at: point)?.element } catch where error.isUnanswered || error == .noSuchProcess { return nil } catch {
            throw AutomationError(error)
        }
    }

    private func descend(from host: Element, at point: CGPoint, depth: Int, seen: Set<Element>) async throws(AutomationError) -> Element {
        switch depth {
        case 1...:
            let children = try await AutomationError.catching { try await host.observations(\.children).available() ?? [] }
            let remote = children.filter { $0.process != host.process }
            let reads = await host.client.snapshots(remote.map { ($0, ElementSnapshotRequest(attributes: [.position, .size, .frame])) })
            let child = reads.compactMap(\.success).first { read in read.frame?.contains(point) == true }?.id.process
            return switch child {
            case let child?:
                switch try await hit(at: point, root: { () throws(AccessibilityError) in try host.client.application(child) }) {
                case let deeper? where deeper.process != host.process && !seen.contains(deeper): try await descend(from: deeper, at: point, depth: depth - 1, seen: seen.union([deeper]))
                case let deeper?: deeper
                case nil: host
                }
            case nil: host
            }
        default: return host
        }
    }

    // --- [TARGETING]

    func scrolling() async throws(AutomationError) -> (area: ActionStep.ScrollArea, plan: ActionStep.PlannedStep?)? {
        switch step.action {
        case .input(let input, let windows) where step.target == nil && input.modifiers.isEmpty && input.timing.edge == nil:
            switch (input.contact, input.path.first) {
            case (.wheel(let by, let unit), let start?): try await scrolling(from: start, by: by, unit: unit, among: windows, isSinglePress: input.timing.isSinglePress)
            case (.button, _), (.hover, _), (.key, _), (.text, _), (.modifiers, _), (.wheel, nil): nil
            }
        case .input, .arrange, .press, .set, .copy, .select, .replace: nil
        }
    }

    private func scrolling(
        from start: ActionStep.PointerTarget, by distance: SIMD3<Double>, unit: CGScrollEventUnit, among windows: [CGWindowID], isSinglePress: Bool
    ) async throws(AutomationError) -> (area: ActionStep.ScrollArea, plan: ActionStep.PlannedStep?)? {
        let (target, reached): (Element?, ActionStep.WindowHit?)
        switch start {
        case .element(let reference): (target, reached) = (try await session.actionElement(reference), nil)
        case .point(let sample):
            reached = try await hitTest(at: sample, among: windows)
            target = reached?.element
        }
        let window: CGWindowID? =
            switch reached {
            case let hit?: hit.number
            case nil: try await AutomationError.catching { try await target?.access { raw throws(AccessibilityError) in try raw.drawingWindow(using: records) } }.flatMap(\.self)
            }
        let isEligible = windows.isEmpty || windows.contains { $0 == reached?.host || $0 == window }
        let turned = SIMD2(distance.x, distance.y)
        let asked = ActionStep.ScrollArea.Position.axes.filter { turned[$0] != 0 }
        let area = try await AutomationError.catching {
            try await target?.firstAncestor(reading: scrollShape, includingRoot: true, budget: session.policy.limits.ancestors) { read in
                read.role == .scrollArea && read.scrollSpan.map { span in asked.contains { axis in span[axis] > 0 } } != false ? read : nil
            }
        }
        switch area {
        case let area? where isEligible:
            let moving = area.scrollSpan.map { span in asked.filter { axis in span[axis] > 0 } } ?? asked
            let isAdjusting = isAccessible && unit == .pixel && isSinglePress && asked.count == 1 && distance.z == 0
            let shift = isAdjusting ? area.scrollSpan.map { span in (offset: -turned, span: span) } : nil
            let positions = try await ActionStep.ScrollArea.positions(of: area.id, along: moving, shiftingBy: shift)
            let middle = area.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
            let drawn =
                try reached?.host == nil ? InstanceState.Window.listed(in: session.connection, among: records, of: process) { row in row.onScreen && middle.map(row.frame.contains) == true } : []
            let scroll = ActionStep.ScrollArea(element: area.id, frame: area.frame, window: window, host: reached?.host ?? drawn.first?.number, positions: positions)
            try await session.requireReachable(shift != nil, control: start.element, window: window, point: start.point?.point)
            let plan = try await shift == nil ? nil : scroll.apply()
            return (scroll, plan.map { ActionStep.PlannedStep(window: window, plan: $0) })
        case .some, nil: return nil
        }
    }

    func placement(of initial: ElementSnapshot<Element>, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) -> (ActionStep.Sample, ElementSnapshot<Element>) {
        let element = initial.id
        let center = ActionStep.Sample.center(of: initial.frame, preferring: initial.activation)
        let enclosing: ElementSnapshot<Element>? =
            try await isAccessible
            ? AutomationError.catching {
                try await element.firstAncestor(reading: scrollShape, budget: session.policy.limits.ancestors) { read in
                    let isHiding = center.map { center in read.frame.map { frame in frame.isFiniteNonEmpty && !frame.contains(center.point) } == true } ?? true
                    return read.role == .scrollArea && isHiding ? read : nil
                }
            } : nil
        do throws(AutomationError) {
            switch (center, enclosing) {
            case (nil, nil) where !isAccessible: throw .absent
            case (nil, _) where try await element.performIfSupported(.scrollToVisibleAction, recording: &progress.tried): progress.scrolled = progress.scrolled ?? .init()
            case (_, let area?): try await ActionStep.ScrollArea.reveal(element, at: center?.point, in: area, recording: &progress)
            case (_, nil): return (try AutomationError.require(center, or: .absent), initial)
            }
        } catch .unansweredMayHaveRun {
            let after = await Result { () async throws(AccessibilityError) in try await element.snapshot(pointerPlacement).frame }
            let isMoved = after.success.map { frame in frame != nil && frame != initial.frame } == true
            progress.scrolled = isMoved ? progress.scrolled ?? .init() : progress.scrolled
            progress.observationFailure = after.failure.map(AutomationError.init) ?? progress.observationFailure
            throw .unansweredMayHaveRun
        }
        let read = try await AutomationError.catching { try await element.snapshot(pointerPlacement) }
        let bounds = try AutomationError.require(read.frame, or: .absent)
        let frame = try await AutomationError.catching {
            try await element.traverse(through: .parent, budget: session.policy.limits.ancestors).reduce(bounds) { visible, event in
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
        return (try AutomationError.require(ActionStep.Sample.center(of: frame, preferring: read.activation), or: .outsideWindow), read)
    }

    func reach(_ element: Element, by contact: InputContact, recording progress: inout ActionStep.StepOutcome) async throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?) {
        let initial = try await AutomationError.catching { try await element.snapshot(pointerPlacement) }
        let (sample, read) = try await placement(of: initial, recording: &progress)
        try await element.performIfSupported(.showAlternateUI, where: isAccessible && contact == .hover, recording: &progress.tried)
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

extension ActionStep.StepOutcome.Scrolled {
    fileprivate init(_ values: [(axis: Int, value: Double)] = [], rows: Int? = nil, showing: [Row] = []) {
        self.init(horizontal: values.first { $0.axis == 0 }?.value, vertical: values.first { $0.axis == 1 }?.value, rows: rows, showing: showing)
    }
}

extension ElementSnapshot {
    fileprivate var scrollSpan: SIMD2<Double>? {
        values[.contentSize]?.size.flatMap { content in frame.flatMap { frame in frame.isFiniteNonEmpty ? SIMD2<Double>(content.width - frame.width, content.height - frame.height) : nil } }
    }
}

extension Element {
    @discardableResult fileprivate func performIfSupported(
        _ action: NSAccessibility.Action, where isRequested: Bool = true, recording attempts: inout [ActionStep.StepOutcome.Attempt]
    ) async throws(AutomationError) -> Bool {
        do throws(AccessibilityError) { return try await isRequested ? perform(action, ifOffered: true) : false } catch where error == .unansweredMayHaveRun || error == .cancelled {
            throw AutomationError(error)
        } catch where action == .showAlternateUI || error.isUnsupportedWrite || error == .accessibility(AccessibilityStatus(.actionUnsupported)) {
            attempts.append(.accessibility(AutomationError(error)))
            return false
        } catch { throw AutomationError(error) }
    }
}
