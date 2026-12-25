internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    private static let bars: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]
    private static let rowRequest = AXUIElement.Request(attributes: [.position, .size, .index, .title, .description, .attributedDescription, .filename, .children], details: [])
    private static let cellRequest = AXUIElement.Request(attributes: [.title, .description, .attributedDescription, .filename, .value, .children], details: [])

    // --- [LOOKUPS]

    static func nearest<Link, Found>(along chain: some Sequence<Result<Link, WindowServerError>>, _ select: @escaping (Link) throws(AutomationError) -> Found?) throws(AutomationError) -> Found? {
        try chain.lazy.map { link in Result { () throws(AutomationError) in try select(link.mapError(AutomationError.init).get()) } }.first { found in
            switch found {
            case .success(.none): false
            case .success(.some), .failure: true
            }
        }.flatMap { found throws(AutomationError) in try found.get() }
    }

    static func window(
        holding sample: ActionStep.Sample, of process: pid_t, among numbers: [CGWindowID], windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, policy: ActionPolicy
    ) async throws(AutomationError) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)? {
        let (accessibility, connection) = (session.accessibility, session.connection)
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let first = try await hit(at: point, in: AXUIElementCreateApplication(process), through: accessibility)
        let receiver = first.flatMap { first in first.actualProcess ?? first.process }
        let start = try await receiver == process ? first : hit(at: point, in: receiver.map(AXUIElementCreateApplication), through: accessibility) ?? first
        let under: AXUIElement? =
            switch start {
            case nil: nil
            case let start?: try await descend(from: start, at: point, depth: policy.hostDepth, seen: [start], through: accessibility)
            }
        let (drawing, reported): (CGWindowID?, CGWindowID?) =
            switch under {
            case nil: (nil, nil)
            case let under?: try await accessibility.ask(under) { under in (under.drawingWindow(using: windowRecords), under.drawingWindowID) }
            }
        let presenting: CGWindowID? =
            switch first {
            case nil: nil
            case let first?: try await accessibility.ask(first) { first in first.drawingWindowID }
            }
        let named = numbers.isEmpty || !Set(numbers).isDisjoint(with: [drawing, reported, presenting].compactMap(\.self))
        let reached = (named ? drawing : nil).flatMap { InstanceState.Window.described($0, in: connection) }.flatMap { row in row.onScreen && row.frame.contains(point) ? row : nil }
        let owned = try reached.map { row throws(AutomationError) in try InstanceState.Window.servers(among: [row], for: process).contains(row.owner) } ?? false
        let holding =
            try owned ? [] : InstanceState.Window.listed(in: connection, of: process) { row in row.onScreen && (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point) }
        let shown: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)? =
            (owned ? reached : nil).map { row in (number: row.number, owner: row.owner, element: under, host: presenting, frame: row.frame) }
            ?? holding.first.map { row in (number: row.number, owner: process, element: row.number == drawing || row.number == reported ? under : nil, host: Optional(row.number), frame: row.frame) }
        let bar =
            try shown == nil
            ? InstanceState.Window.listed(in: connection) { bar in bar.statusBar && bar.owner != process && (numbers.isEmpty || numbers.contains(bar.number)) && bar.frame.contains(point) }.first : nil
        let served = try await bar == nil ? nil : hit(at: point, in: AXUIElementCreateSystemWide(), through: accessibility, onBehalfOf: process)
        let isServed = served.flatMap { served in served.actualProcess ?? served.process } == process
        return shown ?? (isServed ? bar : nil).map { bar in (number: bar.number, owner: bar.owner, element: nil, host: nil, frame: bar.frame) }
    }

    private static func hit(at point: CGPoint, in root: AXUIElement?, through accessibility: AccessibilityService, onBehalfOf process: pid_t? = nil) async throws(AutomationError) -> AXUIElement? {
        switch root {
        case nil: return nil
        case let root?:
            do throws(AutomationError) {
                return try await accessibility.ask(root, onBehalfOf: process) { root throws(AutomationError) in try AutomationError.catching { try root.element(at: point) }.map(AXElementHandle.init)
                }?.element
            } catch {
                switch error {
                case .unanswered, .unresponsive, .circuitOpen, .system(.noSuchProcess): return nil
                default: throw error
                }
            }
        }
    }

    private static func descend(from host: AXUIElement, at point: CGPoint, depth: Int, seen: Set<AXUIElement>, through accessibility: AccessibilityService) async throws(AutomationError) -> AXUIElement
    {
        let served =
            try await depth > 0
            ? accessibility.ask(host) { host throws(AutomationError) in
                let receiver = host.actualProcess
                return try host.elements(.children).first { child in child.actualProcess != receiver && child.frame?.contains(point) == true }.map(AXElementHandle.init)
            } : nil
        let deeper = try await hit(at: point, in: served.flatMap(\.element.actualProcess).map(AXUIElementCreateApplication), through: accessibility)
        return switch deeper {
        case let deeper? where deeper.actualProcess != host.actualProcess && !seen.contains(deeper):
            try await descend(from: deeper, at: point, depth: depth - 1, seen: seen.union([deeper]), through: accessibility)
        case let deeper?: deeper
        case nil: host
        }
    }

    // --- [SCROLLING]

    func scrolled(
        _ mode: Scrolling, on session: ApplicationSession, windowRecords: IdentifiedArrayOf<WindowRecord>, policy: ActionPolicy
    ) async throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, scrolled: StepOutcome.Scrolled?)? {
        let process = session.instance.process.pid
        let turning: (input: Input<PointerTarget>, distance: SIMD2<Double>, unit: CGScrollEventUnit, windows: [CGWindowID])? =
            switch (action, target) {
            case (.input(let input, let windows), nil): input.contact.wheel.map { wheel in (input, wheel.by, wheel.unit, windows) }
            case (.input, .some), (.arrange, _), (.press, _), (.set, _), (.copy, _), (.select, _), (.replace, _): nil
            }
        switch turning {
        case (let input, let distance, let unit, let windows)?:
            let path = input.path
            let atomic = unit == .pixel && (distance.x == 0 || distance.y == 0) && input.modifiers.isEmpty && input.pacing.isSinglePress
            let scrolling = mode == .writing && !atomic ? .reading : mode
            let reached: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)? =
                switch path.first?.point {
                case nil: nil
                case let sample?: try await Self.window(holding: sample, of: process, among: windows, windowRecords: windowRecords, on: session, policy: policy)
                }
            let step: (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, reporting: (area: AXElementHandle, frame: CGRect?)?) = try await session.perform(
                on: path.first?.element
            ) { aimed throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, reporting: (area: AXElementHandle, frame: CGRect?)?) in
                let under = (reached?.owner == process ? nil : reached?.element) ?? aimed ?? reached?.element
                let window = under?.drawingWindow(using: windowRecords)
                return switch windows.isEmpty || windows.contains(where: { number in number == reached?.number || number == reached?.host || number == window }) {
                case false: (window: nil, host: nil, position: [], proof: nil, reporting: nil)
                case true:
                    try { () throws(AutomationError) -> (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, reporting: (area: AXElementHandle, frame: CGRect?)?) in
                        let asked = Self.bars.indices.filter { axis in distance[axis] != 0 }
                        let area = try under.flatMap { under throws(AutomationError) in
                            try Self.nearest(along: under.ancestry(reading: Self.shape)) { ancestor throws(AutomationError) in
                                Self.geometry(ancestor.read).flatMap { shape in
                                    (shape.span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true) ? (element: ancestor.element, frame: shape.frame, span: shape.span) : nil
                                }
                            }
                        }
                        return try area.map { area throws(AutomationError) in
                            let moving = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
                            let barAttributes = moving.map { axis in Self.bars[axis] }
                            let bars = try area.element.readAttributes(barAttributes)
                            let scrollers = try moving.map { axis throws(AutomationError) in
                                try bars.elements(Self.bars[axis]).first.flatMap { bar throws(AutomationError) in try bar.value(.value)?.number.map { before in (axis: axis, bar: bar, before: before) }
                                }
                            }.compactMap(\.self)
                            let pending = (scrollers.count == moving.count ? area.span : nil).map { span in
                                scrollers.map { scroller in (bar: scroller.bar, before: scroller.before, goal: min(max(scroller.before - distance[scroller.axis] / span[scroller.axis], 0), 1)) }.filter
                                { scroller in scroller.goal != scroller.before }
                            }
                            let moved: Int? =
                                switch (scrolling, pending) {
                                case (.writing, let pending?):
                                    try pending.map { scroller throws(AutomationError) in try scroller.bar.settable(.value) }.allSatisfy(\.self)
                                        ? pending.count { scroller throws(AutomationError) in try scroller.bar.scroll(to: scroller.goal).map { after in after != scroller.before } ?? false } : nil
                                case (.reading, _), (.reporting, _), (.writing, nil): nil
                                }
                            let proof: StepOutcome.Proof? =
                                switch (scrolling, pending?.count, moved) {
                                case (.writing, 0, _): .scrollLimit
                                case (.writing, _, 0): throw .readBack(nil)
                                case (.writing, _, _?): .value
                                default: nil
                                }
                            let reporting: (area: AXElementHandle, frame: CGRect?)? =
                                switch (scrolling, proof) {
                                case (.reading, _), (.writing, nil): nil
                                case (.reporting, _), (.writing, _?): (AXElementHandle(area.element), area.frame)
                                }
                            let host =
                                reached?.host
                                ?? area.frame.flatMap { frame in
                                    (try? InstanceState.Window.listed(in: session.connection, of: process) { row in row.onScreen && row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) })?.first?
                                        .number
                                }
                            let position = input.modifiers.isEmpty && input.pacing.edge == nil ? scrollers.map(\.before) : []
                            return (window: window, host: host, position: position, proof: proof, reporting: reporting)
                        } ?? (window: window, host: reached?.host, position: [], proof: nil, reporting: nil)
                    }()
                }
            }
            let scrolled: StepOutcome.Scrolled? =
                switch step.reporting {
                case let reporting?: try await Self.report(of: reporting.area.element, clipping: reporting.frame, within: policy.rowSearchBudget, using: session.accessibility)
                case nil: nil
                }
            return (step.window, step.host, step.position, step.proof, scrolled)
        case nil: return nil
        }
    }

    static func reach(
        _ element: AXUIElement?, by contact: InputContact, revealing: Bool
    ) throws(AutomationError) -> (sample: ActionStep.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        let element =
            switch element {
            case let element?: element
            case nil: throw AutomationError.notOpen(nearest: nil)
            }
        let refusal = { (answer: AXError, refusing: AXUIElement) -> StepOutcome.Attempt in
            StepOutcome.Attempt(route: .accessibility, failure: AutomationError(answer, process: refusing.process, call: .action))
        }
        let initial = try element.readAttributes([.activationPoint, .position, .size, .window])
        let revealed = try (revealing ? initial.values.frame : nil).flatMap { aimed throws(AutomationError) in
            try nearest(along: element.ancestry(reading: shape).dropFirst()) { ancestor throws(AutomationError) in
                geometry(ancestor.read).flatMap { shape in
                    shape.frame.flatMap { frame in shape.span.flatMap { span in frame.contains(CGPoint(x: aimed.midX, y: aimed.midY)) ? nil : (element: ancestor.element, frame: frame, span: span) } }
                }
            }.map { area throws(AutomationError) -> (tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) in
                let shown = area.element.answer(to: .scrollToShowDescendant, passing: element).answer
                let offset = SIMD2<Double>(aimed.midX - area.frame.midX, aimed.midY - area.frame.midY)
                let tried: [StepOutcome.Attempt] =
                    switch shown {
                    case .success: []
                    case .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported, .notImplemented: [refusal(shown, area.element)]
                    case let answer: throw refusal(answer, area.element).failure
                    }
                let read = try area.element.readAttributes(bars)
                let moved = try bars.indices.map { axis throws(AutomationError) in
                    try read.elements(bars[axis]).first.flatMap { bar throws(AutomationError) in
                        try bar.value(.value)?.number.flatMap { value throws(AutomationError) -> Double? in
                            switch shown {
                            case .success: value
                            case _: try area.span[axis] > 0 ? bar.scroll(to: min(max(value + offset[axis] / area.span[axis], 0), 1)) : nil
                            }
                        }
                    }
                }
                return (tried: tried, scrolled: moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil)
            }
        }
        let currentFrame: CGRect? = revealed == nil ? initial.values.frame : element.frame
        let surfaced: AXError? =
            switch currentFrame {
            case .some: nil
            case nil where revealing: try element.offers(.scrollToVisibleAction) ? element.performAction(.scrollToVisibleAction) : nil
            case nil: nil
            }
        let values = try revealed == nil && surfaced == nil ? initial.values : element.readAttributes([.activationPoint, .position, .size]).values
        let sample =
            switch ActionStep.Sample.aimed(within: values.frame, at: values[.activationPoint]?.point) {
            case let sample?: sample
            case nil: throw AutomationError.absent
            }
        let alternate: AXError? =
            switch contact {
            case .hover where revealing: try element.offers(.showAlternateUI) ? element.performAction(.showAlternateUI) : nil
            case .hover: nil
            case .button, .wheel, .key, .text, .modifiers: nil
            }
        let refused = [surfaced, alternate].compactMap { answer in answer.flatMap { answer in answer == .success ? nil : refusal(answer, element) } }
        let window: CGWindowID? =
            switch element.drawingWindowID {
            case let number?: number
            case nil: initial.elements(.window).first?.drawingWindowID
            }
        return (sample, window, (revealed?.tried ?? []) + refused, revealed?.scrolled)
    }

    private static let shape: [NSAccessibility.Attribute] = [.role, .position, .size, .contentSize]

    private static func geometry(_ read: AXUIElement.Attributes) -> (frame: CGRect?, span: SIMD2<Double>?)? {
        let values = read.values
        let span = values[.contentSize]?.size.flatMap { content in values.frame.map { frame in SIMD2<Double>(content.width - frame.width, content.height - frame.height) } }
        return values.role == .scrollArea ? (values.frame, span) : nil
    }

    private static func report(of area: AXUIElement, clipping clip: CGRect?, within budget: Int, using service: AccessibilityService) async throws(AutomationError) -> StepOutcome.Scrolled {
        let areaRead = try area.readAttributes([.horizontalScrollBar, .verticalScrollBar, .contents])
        let scrollBars: [AXUIElement?] = bars.map { attribute in areaRead.elements(attribute).first }
        let liveBars = scrollBars.compactMap(\.self)
        let barReads = await service.attributes([.value], of: liveBars)
        let barValues: [AXUIElement: Double] = Dictionary(
            try zip(liveBars, barReads).map { bar, outcome throws(AutomationError) -> (AXUIElement, Double)? in
                try outcome.available(as: AutomationError.init)?.values[.value]?.number.map { value in (bar, value) }
            }.compactMap(\.self)
        ) { first, _ in first }
        let values = scrollBars.map { bar in bar.flatMap { bar in barValues[bar] } }
        let contents = areaRead.elements(.contents)
        let list: (document: AXUIElement, rows: [AXUIElement])? = try contents.lazy.map { document in
            Result { () throws(AutomationError) in (document: document, rows: try document.elements(.visibleRows)) }
        }.first { outcome in
            switch outcome {
            case .success(let listed): !listed.rows.isEmpty
            case .failure: true
            }
        }.flatMap { outcome throws(AutomationError) in try outcome.get() }
        let total = list.flatMap { list in try? list.document.count(of: .rows) }
        let visibleRows = list?.rows ?? []
        let rowReads = await service.read(visibleRows, requesting: { _ in Self.rowRequest })
        let rows: [StepOutcome.Scrolled.Row] = try zip(visibleRows, rowReads).map { row, outcome throws(AutomationError) -> StepOutcome.Scrolled.Row? in
            try outcome.available(as: AutomationError.init).flatMap { read throws(AutomationError) in
                let visible = read.element.frame.map { frame in clip?.intersects(frame) ?? true } ?? true
                return try (visible ? read.element.values[.index]?.index : nil).map { index throws(AutomationError) in
                    StepOutcome.Scrolled.Row(index: index, label: try label(of: row, read: read, within: budget)?.text)
                }
            }
        }.compactMap(\.self)
        return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: total, showing: rows)
    }

    private static func label(of row: AXUIElement, read placed: AXUIElement.Read, within budget: Int) throws(AutomationError) -> Control.Label? {
        switch placed.element.label(recognized: nil) {
        case let label?: label
        case nil:
            try sequence(state: (pending: Array(placed.attributes.elements(.children).reversed()), seen: Set([row]))) { state -> Result<Control.Label?, AutomationError>? in
                state.pending.popLast().map { next in
                    Result { () throws(AutomationError) in
                        state.seen.insert(next)
                        let cell = try next.element(requesting: Self.cellRequest)
                        let label = cell.element.cellLabel()
                        let children = (label == nil ? cell.attributes.elements(.children) : []).filter { child in !state.seen.contains(child) }
                        state.pending.append(contentsOf: children.reversed())
                        return label
                    }
                }
            }.prefix(max(budget - 1, 0)).first { found in found != .success(nil) }.flatMap { found throws(AutomationError) in try found.get() }
        }
    }
}
