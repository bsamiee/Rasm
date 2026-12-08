import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePathsCore
package import CoreGraphics
import Encoding
import Foundation
import Host
import OrderedCollections
import Processes
import SPI.AppKit
import SPI.HIServices
import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let maxStepIterations: Int = 256
private let maxHostDepth: Int = 16
private let maxMenuDepth: Int = 64
let frameTolerance: CGFloat = 1

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [TARGETING]

    static func window(holding sample: Input.Sample, of process: pid_t, among numbers: [CGWindowID] = []) throws(ApplicationFailure) -> HitTarget? {
        let point = CGPoint(x: sample.at.x, y: sample.at.y)
        let hit = { (root: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in
            var found: AXUIElement?
            let answer: AXError = unsafe AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &found)
            return switch answer {
                case .success: found
                case .noValue, .notImplemented: nil
                case let error: throw root.failure(error, reading: "element at \(sample)")
            }
        }
        let within = { (element: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in
            try element.actualProcess.flatMap { (serving: pid_t) throws(ApplicationFailure) -> AXUIElement? in try hit(AXUIElementCreateApplication(serving)) }
        }
        let first: AXUIElement? = try hit(AXUIElementCreateApplication(process))
        let entered: AXUIElement? = try first.flatMap { (first: AXUIElement) throws(ApplicationFailure) -> AXUIElement? in try first.actualProcess == process ? nil : within(first) }
        var under: AXUIElement? = entered ?? first
        var host: AXUIElement? = entered ?? first
        var seenHosts: Set<AXUIElement> = host.map { [$0] } ?? []
        var hostDepth: Int = 0
        while let held = host, hostDepth < maxHostDepth {
            hostDepth += 1
            let served: [AXUIElement] = try held.elements(.children).filter { child in child.actualProcess != held.actualProcess }
            var deeper: AXUIElement?
            for child in served where try child.frame?.contains(point) == true {
                deeper = try within(child)
                break
            }
            under = deeper ?? under
            host = deeper.flatMap { deeper in deeper.actualProcess != held.actualProcess && seenHosts.insert(deeper).inserted ? deeper : nil }
        }
        let drawing: CGWindowID? = try under?.drawingWindow
        let presenting: CGWindowID? = try first?.window
        let described: InstanceState.Window? = try drawing.flatMap { (drawing: CGWindowID) throws(ApplicationFailure) -> InstanceState.Window? in
            try InstanceState.Window.all(.optionIncludingWindow, relativeTo: drawing).first
        }
        let candidates: [CGWindowID?] = try [drawing, under?.window, presenting]
        let named: Bool = numbers.isEmpty || candidates.contains { window in window.map(numbers.contains) == true }
        let frame: CGRect? = try under?.frame
        if let drawing, let described, named { return (drawing, described.owner, under, presenting, frame) }
        let own: CGWindowID? = try InstanceState.Window.all(.optionOnScreenOnly, of: process).first { row in
            (numbers.isEmpty || numbers.contains(row.number)) && row.frame.contains(point)
        }?.number
        if let own { return (own, process, under, own, frame) }
        for bar in try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)) where bar.owner != process && bar.frame.contains(point) {
            if try hit(AXUIElementCreateApplication(bar.owner))?.actualProcess == process { return (bar.number, bar.owner, nil, nil, nil) }
        }
        return nil
    }

    // --- [PLANNING]

    func plan(
        on element: AXUIElement?,
        presented: Bool,
        workAreas: [Display.WorkArea] = [],
        beforeFrameWrite: (CGWindowID) -> CGRect? = { _ in nil },
        recordFrame: (CGWindowID, CGRect, CGRect) -> Void = { _, _, _ in },
    ) throws(ApplicationFailure) -> Plan {
        guard let element else { throw ApplicationFailure(subject: action.ref.map { ref in "ref \(ref)" } ?? description, reason: .notOpen(nearest: [])) }
        let accessible: Bool = from.map { kind in kind == .accessibility } ?? true
        var read = try element.element()
        if read.element.window == nil { read.element.window = try element.window }
        let secure: Bool =
            switch action {
                case .press: false
                case .arrange, .set, .select, .replace, .input: try read.element.subrole == .secureTextField ? !element.settable(.value) : false
            }
        guard !secure else { throw ApplicationFailure(subject: element.name, reason: .secureField) }
        if case .set(_, .rect(let frame)) = action {
            guard read.element.values[.enabled]?.bool != false else { throw ApplicationFailure(subject: element.name, reason: .disabled) }
            let before = try element.frame
            let role = read.element.role
            let window = try role == .window ? element.drawingWindow : nil
            let initial = window.flatMap(beforeFrameWrite) ?? before
            let after = try Self.setFrame(frame, on: element, from: before, role: role, workAreas: workAreas)
            if let window, let initial { recordFrame(window, initial, after) }
            return (read.element.window, .proven(.value), [])
        }
        let point: CGPoint? = read.element.activation ?? read.element.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
        let sample: Input.Sample? = point.map { point in Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil) }
        let answering: pid_t? = element.process
        let drawn: HitTarget? =
            try read.element.window == nil
            ? answering.flatMap { process throws(ApplicationFailure) in
                try sample.flatMap { sample throws(ApplicationFailure) in try Self.window(holding: sample, of: process) }
            } : nil
        let hosted: Bool = drawn.map { drawn in drawn.owner != answering } == true
        read.element.window = read.element.window ?? drawn?.number
        let drawing: CGWindowID? = if let drawn { drawn.number } else { try element.drawingWindow }
        let click: Result<ExecutionPlan, ApplicationFailure> =
            switch (sample, drawing) {
                case (.some(let sample), .some(let number)):
                    .success(
                        .posting(
                            route: .window(number: number),
                            inputs: [Input(contact: .button(.left), path: [sample], hold: .zero, modifiers: [], schedule: Self.once, edges: Self.everyEdge)],
                            readBack: .change,
                        )
                    )
                case (.some(let sample), .none): .failure(ApplicationFailure(subject: "window at \(sample)", reason: .absent))
                case (.none, _): .failure(ApplicationFailure(subject: "position of \(element.name)", reason: .absent))
            }
        let unpressable: Bool =
            switch action {
                case .press(_, NSAccessibility.Action.press): accessible && !read.element.actions.contains(.press) && read.element.role != .row
                case .arrange, .press, .set, .select, .replace, .input: false
            }
        let pressable: [AXUIElement] = try (unpressable ? element.elements(.children) : []).filter { (child: AXUIElement) throws(ApplicationFailure) -> Bool in
            let offered: (answer: AXError, actions: [NSAccessibility.Action]) = child.actions()
            return try child.answered(offered.answer, offered.actions, reading: "actions")?.contains(.press) == true
        }
        switch (action, read.element.values[.enabled]?.bool) {
            case (.press, false), (.set, false), (.select, false), (.replace, false): throw ApplicationFailure(subject: element.name, reason: .disabled)
            case (.press, _) where presented: return (read.element.window, .proven(.change), [])
            case (.press, _) where pressable.count == 1:
                let inner: Plan = try plan(on: pressable[0], presented: presented)
                guard case .opening(let opening) = inner.plan else { return inner }
                let answer = try ApplicationSession.press(pressable[0], action: opening)
                guard answer == .success else { throw ApplicationFailure(answer, subject: opening.rawValue, process: pressable[0].process, call: .action) }
                return (inner.window ?? read.element.window, .answered(.change), [])
            case (.press, _) where pressable.count > 1:
                throw ApplicationFailure(subject: element.name, reason: .unmatched(Unmatched(subject: "item", query: nil, candidates: pressable.map(\.name))))
            case (.press(_, NSAccessibility.Action.press), _) where hosted: return try (read.element.window, click.get(), [])
            case (.press(_, let action), _)
            where action == .showMenu || accessible && action == .press && read.element.actions.contains(action) && read.element.opensPopup:
                return (read.element.window, .opening(action: action), [])
            case (.press(_, NSAccessibility.Action.press), _) where accessible && read.element.role == .row && !read.element.actions.contains(.press):
                return try select(element, read: read, click: click)
            case (.press(_, let action), _) where accessible || action != .press:
                let named: NSAccessibility.Action? =
                    read.element.actions.contains(action) ? action : read.element.descriptions.first { _, text in text == action.rawValue }?.key
                let answer: AXError = named.map { named in AXUIElementPerformAction(element, named.rawValue as CFString) } ?? .actionUnsupported
                let refusal = ApplicationFailure(answer, subject: action.rawValue, process: answering, call: .action)
                switch (answer, action == .press, click) {
                    case (.success, _, _): return (read.element.window, .proven(.accepted), [])
                    case (.actionUnsupported, true, .success(let click)):
                        return (read.element.window, click, [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
                    case (.actionUnsupported, _, _):
                        let taken: [String] = read.element.actions.filter { held in held != named }.map(\.rawValue)
                        throw ApplicationFailure(subject: element.name, reason: .unmatched(Unmatched(subject: "action", query: action.rawValue, candidates: taken)))
                    case (.failure, true, .success(let click)):
                        return (read.element.window, click, [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
                    case (_, _, _): throw refusal
                }
            case (.press, _): return try (read.element.window, click.get(), [])
            case (.arrange, _): throw ApplicationFailure(subject: description, reason: .refused)
            case (.set(let ref, let value), _): return try assign(value, to: element, at: ref, read: read, click: click, presented: presented, accessible: accessible)
            case (.select(_, let range), _): return try select(range, in: element, read: read, replacing: nil)
            case (.replace(_, let range, let text), _): return try select(range, in: element, read: read, replacing: text)
            case (.input(let contact, _, _, let hold, let modifiers, let schedule, let edges, _), _):
                let typed = Input(contact: contact, path: [], hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
                return try aim([typed], at: element, read: read, click: click, accessible: accessible, readBack: ReadBack(contact: contact, edges: edges))
        }
    }

    // --- [FRAME]

    fileprivate static func setFrame(
        _ frame: CGRect,
        on element: AXUIElement,
        from before: CGRect?,
        role: NSAccessibility.Role?,
        workAreas: [Display.WorkArea],
        acceptingSizeFor arrangement: WindowArrangement? = nil,
        observingCancellation: Bool = false,
    ) throws(ApplicationFailure) -> CGRect {
        let matchesOrigin = { (first: CGPoint, second: CGPoint) in abs(first.x - second.x) <= frameTolerance && abs(first.y - second.y) <= frameTolerance }
        let matchesSize = { (first: CGSize, second: CGSize) in abs(first.width - second.width) <= frameTolerance && abs(first.height - second.height) <= frameTolerance }
        let fitted = { (size: CGSize) -> CGRect? in
            guard let arrangement, !matchesSize(size, frame.size) else { return frame }
            return arrangement.frame(accepting: size)
        }
        let missed = { (current: CGRect?) in ApplicationFailure(subject: "frame of \(element.name)", reason: .readBack(current.map(AttributeValue.Scalar.rect))) }
        let sizing = before?.size != frame.size
        let resizable = role == .window && sizing ? try element.settable(.size) : true
        let target: CGRect? = resizable ? frame : before.flatMap { before in arrangement == nil ? nil : fitted(before.size) }
        guard let target else { throw ApplicationFailure(subject: "\(NSAccessibility.Attribute.size.rawValue) of \(element.name)", reason: .refused) }
        if let before, before.origin == target.origin, before.size == target.size { return before }
        let movable = role == .window ? try element.settable(.position) : true
        if before?.origin != target.origin, !movable {
            throw ApplicationFailure(subject: "\(NSAccessibility.Attribute.position.rawValue) of \(element.name)", reason: .refused)
        }
        let write = { (attribute: NSAccessibility.Attribute, value: AXValue?) throws(ApplicationFailure) -> CGRect in
            if observingCancellation, Task.isCancelled { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .cancelled) }
            if attribute == .position, !movable { throw missed(try element.frame) }
            guard let value else { throw ApplicationFailure(subject: attribute.rawValue, reason: .invalidValue(.rect(target))) }
            try element.writeFrameAttribute(attribute, value: value)
            guard let current = try element.frame else { throw missed(nil) }
            return current
        }
        let attribute: NSAccessibility.Attribute = .enhancedUserInterface
        let assisted: Bool = NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
        let application = assisted ? nil : element.process.map(AXUIElementCreateApplication)
        let enhanced = try application?.value(attribute)?.bool == true ? application : nil
        let toggle = { (application: AXUIElement, enabled: Bool) throws(ApplicationFailure) in
            try application.writeFrameAttribute(attribute, value: enabled as NSNumber)
            let actual = try application.value(attribute)?.bool
            guard actual == enabled else {
                throw ApplicationFailure(subject: "\(attribute.rawValue) of \(application.name)", reason: .readBack(actual.map(AttributeValue.Scalar.bool)))
            }
        }
        let moveFirst = role == .window && before.map { from in Self.movesBeforeResizing(from, to: target, in: workAreas) } == true
        if observingCancellation, Task.isCancelled { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .cancelled) }
        let applied: Result<CGRect, ApplicationFailure> = Result { () throws(ApplicationFailure) in
            if let enhanced { try toggle(enhanced, false) }
            let sizedFirst = resizable && sizing && !moveFirst
            let sized = try sizedFirst ? write(.size, AXValue.encode(frame.size)) : before
            let provisional = sized.map { observed in CGSize(width: max(frame.size.width, observed.size.width), height: max(frame.size.height, observed.size.height)) }
            let anchored = provisional.flatMap { size -> CGPoint? in
                guard sizedFirst, let arrangement, size.width <= arrangement.usableBounds.width, size.height <= arrangement.usableBounds.height else { return nil }
                return fitted(size)?.origin
            }
            let origin = anchored ?? target.origin
            let moved = if let sized, sized.origin == origin { sized } else { try write(.position, AXValue.encode(origin)) }
            if moveFirst, sizing, let before, before.origin != origin, moved.origin == before.origin { throw missed(moved) }
            let resize = resizable && (arrangement == nil || sizing) && !matchesSize(moved.size, frame.size) && (!sizedFirst || moved.origin != sized?.origin)
            let current = try resize ? write(.size, AXValue.encode(frame.size)) : moved
            guard let goal = fitted(current.size) else { throw missed(current) }
            if !matchesOrigin(current.origin, goal.origin), !matchesOrigin(origin, goal.origin) || current.origin != moved.origin {
                return try write(.position, AXValue.encode(goal.origin))
            }
            return current
        }
        let restored: Result<Void, ApplicationFailure> = Result { () throws(ApplicationFailure) in
            if let enhanced { try toggle(enhanced, true) }
        }
        let verified: Result<CGRect, ApplicationFailure> = Result { () throws(ApplicationFailure) in
            let observed = try applied.get()
            let after = try enhanced == nil ? observed : element.frame
            guard let after, let goal = fitted(after.size), matchesOrigin(after.origin, goal.origin), matchesSize(after.size, goal.size) else {
                throw missed(after)
            }
            return after
        }
        switch (verified, restored) {
            case (.success(let after), .success): return after
            case (.failure(let failure), .failure(let cleanup)):
                throw ApplicationFailure(subject: "frame of \(element.name)", reason: .attempts([failure, cleanup]))
            case (.failure(let failure), .success), (.success, .failure(let failure)): throw failure
        }
    }

    static func movesBeforeResizing(_ current: CGRect, to requested: CGRect, in workAreas: [Display.WorkArea]) -> Bool {
        guard DesktopGeometry.isUsable(current), DesktopGeometry.isUsable(requested),
            let destination = workAreas.first(where: { area in area.bounds.contains(requested) }),
            let source = DesktopGeometry.greatestOverlap(with: current, in: workAreas, bounds: \.bounds),
            source.id == destination.id, source.usableBounds.insetBy(dx: -frameTolerance, dy: -frameTolerance).contains(current)
        else { return false }
        let overflow = { (rect: CGRect, bounds: CGRect) in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        return overflow(CGRect(origin: requested.origin, size: current.size), destination.usableBounds) + frameTolerance
            < overflow(CGRect(origin: current.origin, size: requested.size), source.usableBounds)
    }

    // --- [CONTROL_ACTIONS]

    private func select(_ row: AXUIElement, read: Read, click: Result<ExecutionPlan, ApplicationFailure>) throws(ApplicationFailure) -> Plan {
        let selecting: [NSAccessibility.Attribute] = [.selectedRows, .selectedChildren, .selectedCells]
        var owner: (element: AXUIElement, listed: [NSAccessibility.Attribute])?
        for link in row.ancestors.dropFirst() {
            let ancestor: AXUIElement = try link.get()
            var listing: CFArray?
            let answer: AXError = unsafe AXUIElementCopyAttributeNames(ancestor, &listing)
            guard answer == .success else { throw ancestor.failure(answer, reading: "attributes") }
            let names: Set<NSAccessibility.Attribute> = Set(((listing as? [String]) ?? []).map(NSAccessibility.Attribute.init(rawValue:)))
            let listed: [NSAccessibility.Attribute] = selecting.filter(names.contains)
            owner = listed.isEmpty ? nil : (ancestor, listed)
            if owner != nil { break }
        }
        let settable: [NSAccessibility.Attribute] =
            try owner.map { owner throws(ApplicationFailure) in try owner.listed.filter { attribute throws(ApplicationFailure) in try owner.element.settable(attribute) } } ?? []
        let chosen: (element: AXUIElement, attribute: NSAccessibility.Attribute)? = owner.flatMap { owner in settable.first.map { attribute in (element: owner.element, attribute: attribute) } }
        let answer: AXError? = chosen.map { chosen in AXUIElementSetAttributeValue(chosen.element, chosen.attribute.rawValue as CFString, [row] as CFArray) }
        let selected: Bool = try chosen.map { chosen throws(ApplicationFailure) in try chosen.element.elements(chosen.attribute).contains { held in CFEqual(held, row) } } ?? false
        guard !(answer == .success && selected) else { return (read.element.window, .proven(.value), []) }
        let subject = "selection of \(row.name)"
        let refusal: ApplicationFailure =
            switch (owner, answer) {
                case (.none, _): ApplicationFailure(subject: subject, reason: .unmatched(Unmatched(subject: "list", query: nil, candidates: selecting.map(\.rawValue))))
                case (.some, .none): ApplicationFailure(subject: subject, reason: .refused)
                case (.some, .success): ApplicationFailure(subject: subject, reason: .readBack(nil))
                case (.some(let owner), .some(let answer)): ApplicationFailure(answer, subject: subject, process: owner.element.process, call: .action)
            }
        return try (read.element.window, click.get(), [StepOutcome.Attempt(route: .accessibility, failure: refusal)])
    }

    private func select(_ range: TextRange, in element: AXUIElement, read: Read, replacing text: String?) throws(ApplicationFailure) -> Plan {
        let parameterized: Set<NSAccessibility.ParameterizedAttribute> = try element.parameterizedAttributes()
        let unmatched = ApplicationFailure(subject: "text of \(element.name)", reason: .unmatched(Unmatched(subject: "text", query: "\(range)", candidates: [])))
        if case .text(let sought) = range, parameterized.contains(.selectTextWithCriteria) {
            let replacing: [String: Any] = text.map { text in [kAXSelectTextActivity: kAXSelectTextActivityFindAndReplace, kAXSelectTextReplacementString: text] } ?? [:]
            let criteria: [String: Any] = replacing.merging([kAXSelectTextSearchStrings: [sought]]) { first, _ in first }
            let chosen: String? = try element.parameterized(.selectTextWithCriteria, criteria as CFDictionary) as? String
            guard let chosen, !chosen.isEmpty else { throw unmatched }
            let shown: String? = try element.value(.selectedText)?.text
            guard shown == chosen else { throw ApplicationFailure(subject: "selection of \(element.name)", reason: .readBack(shown.map(AttributeValue.Scalar.text))) }
            return (read.element.window, .proven(.value), [])
        }
        let value: String = read.element.text(.value) ?? ""
        let span: NSRange? =
            switch range {
                case .characters(let span): span.upperBound <= value.utf16.count ? NSRange(span) : nil
                case .text(let sought): value.range(of: sought).map { found in NSRange(found, in: value) }
            }
        guard let span else { throw unmatched }
        guard let boxed = AXValue.encode(CFRange(location: span.location, length: span.length)) else {
            throw ApplicationFailure(subject: "selection range", reason: .refused)
        }
        let window: AXUIElement? = read.element.values[.window]?.element.map { id in read.handles[id] }
        let main: AXError =
            try window.map { window throws(ApplicationFailure) -> AXError in
                try window.settable(.main) ? AXUIElementSetAttributeValue(window, NSAccessibility.Attribute.main.rawValue as CFString, true as NSNumber) : .success
            } ?? .success
        let marked: Bool = parameterized.contains(.textMarkerRangeForUIElement)
        let ranged: Bool = try element.settable(.selectedTextRange)
        let whole: CFTypeRef? = try marked && !ranged ? element.parameterized(.textMarkerRangeForUIElement, element) : nil
        let start: AXTextMarker? = whole.flatMap(AXTextMarkerRange.decode).map(AXTextMarkerRangeCopyStartMarker)
        let index = { (marker: AXTextMarker) throws(ApplicationFailure) -> Int? in
            (try element.parameterized(.indexForTextMarker, marker) as? NSNumber).map(\.intValue).flatMap { (index: Int) -> Int? in index == NSNotFound ? nil : index }
        }
        let base: Int? = try start.flatMap(index)
        let offsets: [Int] = base.map { base in [base + span.location, base + span.location + span.length] } ?? []
        let markers: [AXTextMarker] = try offsets.map { index throws(ApplicationFailure) in try element.parameterized(.textMarkerForIndex, index as NSNumber) }.compactMap { raw in
            raw.flatMap(AXTextMarker.decode)
        }
        let marking: AXTextMarkerRange? = markers.count == 2 ? AXTextMarkerRangeCreate(nil, markers[0], markers[1]) : nil
        let remote: Bool = try element.isRemoteWebContent
        let focused: AXError =
            main != .success || read.element.values[.focused]?.bool == true || remote
            ? main : AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.focused.rawValue as CFString, true as NSNumber)
        let selected: AXError =
            switch (focused, marking) {
                case (.success, .some(let marking)): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedTextMarkerRange.rawValue as CFString, marking)
                case (.success, .none): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedTextRange.rawValue as CFString, boxed)
                case (let refused, _): refused
            }
        let reread: (answer: AXError, value: CFTypeRef?) = marking == nil ? (.noValue, nil) : element.rawAttribute(.selectedTextMarkerRange)
        guard [.success, .noValue, .attributeUnsupported].contains(reread.answer) else {
            throw element.failure(reread.answer, reading: NSAccessibility.Attribute.selectedTextMarkerRange.rawValue)
        }
        let selection: AXTextMarkerRange? = reread.value.flatMap(AXTextMarkerRange.decode)
        let ends: [AXTextMarker] = selection.map { selection in [AXTextMarkerRangeCopyStartMarker(selection), AXTextMarkerRangeCopyEndMarker(selection)] } ?? []
        let indexes: [Int] = try ends.map(index).compactMap(\.self)
        let shown: (location: Int, length: Int)? =
            switch (marking, base, indexes.count) {
                case (.some, .some(let origin), 2): (indexes[0] - origin, indexes[1] - indexes[0])
                case (.some, _, _): nil
                case (.none, _, _): try element.value(.selectedTextRange)?.range
            }
        let stated: (location: Int, length: Int)? = read.element.values[.selectedTextRange]?.range
        let held: AttributeValue.Scalar? = read.element.values[.selectedText]?.scalar
        let chosen: AttributeValue.Scalar = .text((value as NSString).substring(with: span))
        let settled: Bool = shown.map { (shown: (location: Int, length: Int)) -> Bool in shown == (span.location, span.length) } == true
        let unmoved: Bool = shown.flatMap { (shown: (location: Int, length: Int)) -> Bool? in stated.map { (stated: (location: Int, length: Int)) -> Bool in shown == stated } } == true
        switch (selected, settled, unmoved) {
            case (.success, true, _), (.success, false, true): break
            case (.success, false, false): throw ApplicationFailure(subject: "selection of \(element.name)", reason: .readBack(try element.value(.selectedText)?.scalar))
            case (let refused, _, _): throw ApplicationFailure(refused, subject: "selection of \(element.name)", process: element.process, call: .action)
        }
        let pending: ReadBack = held == chosen || span.length == 0 ? .change : .value(attribute: .selectedText, before: held, after: chosen)
        guard let text else { return (read.element.window, settled ? .proven(.value) : .answered(pending), []) }
        let expected: String = (value as NSString).replacingCharacters(in: span, with: text)
        let inputs: [Input] =
            text.isEmpty
            ? Self.typing([(Key.special(.delete), [])])
            : [Input(contact: .text(text), path: [], hold: .zero, modifiers: [], schedule: Self.once, edges: Self.everyEdge)]
        let keyed: ExecutionPlan = .posting(
            route: .process(receiver: element.actualProcess),
            inputs: inputs,
            readBack: .value(attribute: .value, before: .text(value), after: .text(expected), masked: read.element.subrole == .secureTextField),
        )
        guard settled, try window?.value(.document)?.text == nil else {
            let skipped: ApplicationFailure =
                settled ? ApplicationFailure(subject: "document undo", reason: .refused) : ApplicationFailure(subject: "selection of \(element.name)", reason: .readBack(held))
            return (read.element.window, keyed, [StepOutcome.Attempt(route: .accessibility, failure: skipped)])
        }
        let written: AXError = AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedText.rawValue as CFString, text as CFString)
        let after: String = try element.value(.value)?.text ?? ""
        guard written != .success || after != expected else { return (read.element.window, .proven(.value), []) }
        let attempt = StepOutcome.Attempt(
            route: .accessibility,
            failure: written == .success
                ? ApplicationFailure(subject: "text of \(element.name)", reason: .readBack(.text(after)))
                : ApplicationFailure(written, subject: "replacing text of \(element.name)", process: element.process, call: .action),
        )
        return (read.element.window, keyed, [attempt])
    }

    private static func typing(_ keys: [(key: Key, modifiers: Set<Modifier>)]) -> [Input] {
        keys.map { key, modifiers in Input(contact: .key(key), path: [], hold: .zero, modifiers: modifiers, schedule: Self.once, edges: Self.everyEdge) }
    }

    private func assign(
        _ target: AttributeValue.Scalar,
        to element: AXUIElement,
        at ref: Int,
        read: Read,
        click: Result<ExecutionPlan, ApplicationFailure>,
        presented: Bool,
        accessible: Bool,
    ) throws(ApplicationFailure) -> Plan {
        let attribute: NSAccessibility.Attribute = read.element.role == .row ? .selected : .value
        let masked: Bool = read.element.subrole == .secureTextField
        let current = { () throws(ApplicationFailure) -> AttributeValue.Scalar? in try element.value(attribute)?.scalar }
        let shown: AttributeValue.Scalar? = read.element.values[attribute]?.scalar
        let settable: Bool = try accessible ? element.settable(attribute) : false
        let menus: [AXUIElement] = try !accessible || settable || target.text == nil ? [] : element.menus()
        let opening: NSAccessibility.Action? =
            switch (read.element.actions.contains(.showMenu), read.element.role ?? .unknown) {
                case (true, _): .showMenu
                case (false, .popUpButton), (false, .comboBox), (false, .menuButton): .press
                case (false, _): nil
            }
        let stepping: Double? = accessible && read.element.actions.contains(.increment) && read.element.actions.contains(.decrement) ? target.number : nil
        let typed = { (tried: [StepOutcome.Attempt]) throws(ApplicationFailure) -> Plan in
            let text = target.text ?? ""
            let body: [Input] =
                text.isEmpty
                ? Self.typing([(Key.special(.delete), [])])
                : [Input(contact: .text(text), path: [], hold: .zero, modifiers: [], schedule: Self.once, edges: Self.everyEdge)]
            let entry: [Input] = Self.typing([(Key.character("a"), [.command])]) + body + Self.typing([(Key.special(.return), [])])
            let readBack: ReadBack = .value(attribute: attribute, before: shown, after: target, masked: masked)
            return try aim(entry, at: element, read: read, click: click, accessible: accessible, readBack: readBack, tried: tried)
        }
        let date: Date? =
            if case .date? = shown, let text = target.text {
                try Result { () throws -> Date in try Date(text, strategy: .iso8601) }
                    .mapError { (error: any Error) -> ApplicationFailure in ApplicationFailure(subject: "ISO 8601 date", reason: .foundation(error as NSError)) }
                    .get()
            } else {
                nil
            }
        let value: AttributeValue.Scalar =
            switch (shown, target.number, target.text.flatMap(Bool.init), date) {
                case (.bool, _, .some(let flag), _): .bool(flag)
                case (.number, .some(let number), _, _): .number(number)
                case (.date, _, _, .some(let date)): .date(date)
                case (_, _, _, _): target
            }
        let step: Double? = read.element.values[.valueIncrement]?.number.flatMap { step in step > 0 ? step : nil }
        let allowed: [AttributeValue.Scalar] = read.element.values[.allowedValues]?.list?.compactMap(\.scalar) ?? []
        guard allowed.isEmpty || allowed.contains(where: { option in option.states(value) }) else {
            throw ApplicationFailure(subject: "value of \(element.name)", reason: .unmatched(Unmatched(subject: "value", query: value.description, candidates: allowed.map(\.description))))
        }
        let toggled = { (tried: [StepOutcome.Attempt]) throws(ApplicationFailure) -> Plan in
            let pressed: Plan = try ActionStep(action: .press(ref: ref, action: .press), from: from).plan(on: element, presented: presented)
            let readBack: ReadBack = .value(attribute: attribute, before: shown, after: value)
            let plan: ExecutionPlan =
                switch pressed.plan {
                    case .posting(let route, let inputs, _): .posting(route: route, inputs: inputs, readBack: readBack)
                    case .proven, .answered: .answered(readBack)
                    case .opening: throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(shown))
                }
            return (pressed.window, plan, tried + pressed.tried)
        }
        if case .bool = value, shown?.states(value) == true { return (read.element.window, .proven(.unchanged), []) }
        switch (settable, target.text, accessible && (!menus.isEmpty || opening != nil), stepping) {
            case (true, _, _, _):
                guard let boxed = value.accessibility else { throw ApplicationFailure(subject: "value \(value)", reason: .refused) }
                let answer = AXUIElementSetAttributeValue(element, attribute.rawValue as CFString, boxed as CFTypeRef)
                let after: AttributeValue.Scalar? = try answer == .success ? current() : nil
                let attempt = StepOutcome.Attempt(
                    route: .accessibility,
                    failure: answer == .success
                        ? ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(after))
                        : ApplicationFailure(answer, subject: "value of \(element.name)", process: element.process, call: .action),
                )
                switch (answer, after?.states(value, within: step, masked: masked) == true, target.text, value) {
                    case (.success, true, _, _): return (read.element.window, .proven(.value), [])
                    case (_, false, .some, _): return try typed([attempt])
                    case (_, false, .none, .bool): return try toggled([attempt])
                    case (.success, false, .none, _): throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(after))
                    case (_, _, _, _): throw ApplicationFailure(answer, subject: "value of \(element.name)", process: element.process, call: .action)
                }
            case (false, .some(let item), true, _): return try choose(item, on: element, listing: menus, opening: opening, read: read, click: click, presented: presented)
            case (false, _, _, .some(let goal)):
                var held: Double? = shown?.number
                var answer: AXError = .success
                var iterations: Int = 0
                while let reached = held, reached != goal, answer == .success, iterations < maxStepIterations, !Task.isCancelled {
                    iterations += 1
                    answer = AXUIElementPerformAction(element, (reached < goal ? NSAccessibility.Action.increment : .decrement).rawValue as CFString)
                    let next = try answer == .success ? current()?.number ?? reached : reached
                    held = answer != .success || abs(goal - next) < abs(goal - reached) ? next : nil
                }
                guard answer == .success else { throw ApplicationFailure(answer, subject: "stepping \(element.name)", process: element.process, call: .action) }
                let after: AttributeValue.Scalar? = try current()
                guard after?.states(.number(goal), within: step) == true else { throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(after)) }
                return (read.element.window, .proven(.value), [])
            case (false, .some, _, .none): return try typed([])
            case (false, .none, _, .none):
                guard case .bool = value else { throw ApplicationFailure(subject: "value of \(element.name)", reason: .readBack(shown)) }
                return try toggled([])
        }
    }

    private func choose(
        _ item: String,
        on element: AXUIElement,
        listing menus: [AXUIElement],
        opening action: NSAccessibility.Action?,
        read: Read,
        click: Result<ExecutionPlan, ApplicationFailure>,
        presented: Bool,
    ) throws(ApplicationFailure) -> Plan {
        let labeled = { (entries: [AXUIElement]) throws(ApplicationFailure) -> [(element: AXUIElement, label: String?)] in
            try entries.map { entry throws(ApplicationFailure) in
                var handles: [AXUIElement] = []
                let read = entry.attributes([.title, .description, .titleUIElement, .value]) { handle in
                    handles.append(handle)
                    return handles.count - 1
                }
                guard read.answer == .success else { throw entry.failure(read.answer, reading: "attributes") }
                let titled: String? = [read.values[.title]?.text, read.values[.description]?.text].compactMap(\.self).first { text in !text.isEmpty }
                let captioned: String? = try titled == nil ? read.values[.titleUIElement]?.element.map { id in handles[id] }?.value(.value)?.text : nil
                return (entry, titled ?? captioned ?? read.values[.value]?.text)
            }
        }
        let items = { (menus: [AXUIElement]) throws(ApplicationFailure) -> [(element: AXUIElement, label: String?)] in
            let entries: [AXUIElement] = Array(try menus.map { menu throws(ApplicationFailure) -> [AXUIElement] in try menu.elements(.children) }.joined())
            return try labeled(entries)
        }
        let unmatched = { (cancelling: [AXUIElement], candidates: [String]) -> ApplicationFailure in
            let cancelled: (menu: AXUIElement, answer: AXError)? = cancelling.map { menu in
                (menu, AXUIElementPerformAction(menu, NSAccessibility.Action.cancel.rawValue as CFString))
            }.first { held in held.answer != .success }
            return cancelled.map { held in
                ApplicationFailure(held.answer, subject: "\(NSAccessibility.Action.cancel.rawValue) on \(held.menu.name)", process: held.menu.process, call: .action)
            } ?? ApplicationFailure(subject: "items of \(element.name)", reason: .unmatched(Unmatched(subject: "item", query: item, candidates: candidates)))
        }
        let before: AttributeValue.Scalar? = read.element.values[.value]?.scalar
        let listed = try items(menus)
        let opening: NSAccessibility.Action? = listed.isEmpty && !presented ? action : nil
        if let opening, opening == .showMenu || read.element.opensPopup {
            return (read.element.window, .opening(action: opening), [])
        }
        if let opening { try ApplicationSession.press(element, action: opening) }
        let opened = try opening == nil ? menus : element.menus()
        let shown = try opening == nil ? listed : items(opened)
        let match: AXUIElement? = shown.first { entry in entry.label == item }?.element
        if match == nil, !shown.isEmpty { throw unmatched(opening == nil ? [] : opened, shown.compactMap(\.label)) }
        if let match {
            let answer: AXError = AXUIElementPerformAction(match, NSAccessibility.Action.press.rawValue as CFString)
            guard answer == .success else { throw ApplicationFailure(answer, subject: "press of \(match.name)", process: match.process, call: .action) }
            let chosen: ExecutionPlan = read.element.role == .menuButton ? .proven(.accepted) : .answered(.value(attribute: .value, before: before, after: .text(item)))
            return (read.element.window, chosen, [])
        }
        let state = try element.element()
        let owned = try labeled((state.element.values[.children]?.elements ?? []).map { id in state.handles[id] }).filter { entry in entry.label != nil }
        let selected: [AXUIElement] = (state.element.values[.selectedChildren]?.elements ?? []).map { id in state.handles[id] }
        let from = owned.firstIndex { entry in selected.contains { chosen in CFEqual(chosen, entry.element) } } ?? owned.firstIndex { entry in entry.label == state.element.text(.value) }
        guard let goal = owned.firstIndex(where: { entry in entry.label == item }), let from else { throw unmatched(opening == nil ? [] : [element], owned.compactMap(\.label)) }
        let arrow: (key: Key, modifiers: Set<Modifier>) = (Key.special(goal > from ? .down : .up), Set<Modifier>())
        let moving: [(key: Key, modifiers: Set<Modifier>)] = Array(repeating: arrow, count: abs(goal - from)) + [(Key.special(.return), Set<Modifier>())]
        let readBack: ReadBack = .value(attribute: .value, before: state.element.values[.value]?.scalar, after: .text(item))
        return try aim(Self.typing(moving), at: element, read: read, click: click, accessible: true, readBack: readBack)
    }

    private func aim(
        _ typed: [Input],
        at element: AXUIElement,
        read: Read,
        click: Result<ExecutionPlan, ApplicationFailure>,
        accessible: Bool,
        readBack: ReadBack,
        tried: [StepOutcome.Attempt] = [],
    ) throws(ApplicationFailure) -> Plan {
        let keyed: ExecutionPlan = .posting(route: .process(receiver: element.actualProcess), inputs: typed, readBack: readBack)
        guard read.element.values[.focused]?.bool != true else { return (read.element.window, keyed, tried) }
        let window: AXUIElement? = read.element.values[.window]?.element.map { id in read.handles[id] }
        let main: AXError =
            try window.map { window throws(ApplicationFailure) -> AXError in
                try (accessible ? window.settable(.main) : false) ? AXUIElementSetAttributeValue(window, NSAccessibility.Attribute.main.rawValue as CFString, true as NSNumber) : .success
            } ?? .success
        let remote: Bool = try element.isRemoteWebContent
        let selection: AXValue? = read.element.values[.selectedTextRange]?.range.flatMap { range in AXValue.encode(CFRange(location: range.location, length: range.length)) }
        let written: AXError =
            switch (accessible && main == .success, remote, selection) {
                case (false, _, _): main
                case (true, false, _): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.focused.rawValue as CFString, true as NSNumber)
                case (true, true, .some(let selection)): AXUIElementSetAttributeValue(element, NSAccessibility.Attribute.selectedTextRange.rawValue as CFString, selection)
                case (true, true, .none): .attributeUnsupported
            }
        let asked: Bool = written == .success && accessible
        let serving: OrderedSet<pid_t> = asked && !remote ? OrderedSet([element.process, element.actualProcess].compactMap(\.self)) : []
        let holders: [AXUIElement] = Array(try serving.map { process throws(ApplicationFailure) in try AXUIElementCreateApplication(process).elements(.focusedUIElement) }.joined())
        let holds = { (holder: AXUIElement) throws(ApplicationFailure) -> Bool in
            guard !CFEqual(holder, element) else { return true }
            guard let editor = try holder.parent else { return false }
            return CFEqual(editor, element)
        }
        let focused: Bool = try asked && remote ? element.value(.focused)?.bool == true : holders.map(holds).contains(true)
        guard !focused else { return (read.element.window, keyed, tried) }
        if case .success(.posting(let route, let clicked, _)) = click { return (read.element.window, .posting(route: route, inputs: clicked + typed, readBack: readBack), tried) }
        let unheld = ApplicationFailure(subject: "focus of \(element.name)", reason: .readBack(holders.first.map { holder in AttributeValue.Scalar.text(holder.name) }))
        switch (written, holders.isEmpty) {
            case (.success, true) where !serving.isEmpty: return (read.element.window, keyed, tried + [StepOutcome.Attempt(route: .accessibility, failure: unheld)])
            case (.success, _): throw unheld
            case (let refused, _): throw ApplicationFailure(refused, subject: "focus of \(element.name)", process: element.process, call: .action)
        }
    }

    // --- [SCROLLING]

    private static let scrollBarAttributes: [NSAccessibility.Attribute] = [.horizontalScrollBar, .verticalScrollBar]

    private static func scrollArea(
        from element: AXUIElement,
        skipSelf: Bool = false,
        matching: (CGRect?, CGSize?, SIMD2<Double>?) -> Bool,
    ) throws(ApplicationFailure) -> (element: AXUIElement, frame: CGRect?, content: CGSize?, span: SIMD2<Double>?)? {
        for link in element.ancestors.dropFirst(skipSelf ? 1 : 0) {
            let ancestor: AXUIElement = try link.get()
            guard try ancestor.role == .scrollArea else { continue }
            let read = ancestor.attributes([.position, .size, .contentSize])
            guard read.answer == .success else { throw ancestor.failure(read.answer, reading: "attributes") }
            let frame: CGRect? = read.values.frame
            let content: CGSize? = read.values[.contentSize]?.size
            let span: SIMD2<Double>? = content.flatMap { content in frame.map { frame in SIMD2(content.width - frame.width, content.height - frame.height) } }
            if matching(frame, content, span) { return (ancestor, frame, content, span) }
        }
        return nil
    }

    static func scroll(_ aimed: AXUIElement?, at sample: Input.Sample?, of process: pid_t, by distance: SIMD2<Double>, scrolling: Scrolling) throws(ApplicationFailure) -> Scroll {
        let reached: HitTarget? = try sample.flatMap { sample throws(ApplicationFailure) in try Self.window(holding: sample, of: process) }
        let deep: AXUIElement? = reached.flatMap { reached in reached.owner != process ? reached.element : nil }
        let under: AXUIElement? = deep ?? aimed ?? reached?.element
        let window: CGWindowID? = try under?.drawingWindow
        let asked: [Int] = scrollBarAttributes.indices.filter { axis in distance[axis] != 0 }
        let area = try under.flatMap { under throws(ApplicationFailure) in
            try scrollArea(from: under) { _, _, span in span.map { span in asked.contains { axis in span[axis] > 0 } } ?? true }
        }
        guard let area else { return (window, reached?.host, [], nil, [], nil) }
        let host: CGWindowID? =
            if let hosting = reached?.host { hosting } else {
                try area.frame.flatMap { (frame: CGRect) throws(ApplicationFailure) -> CGWindowID? in
                    let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, of: process)
                    return rows.first { (row: InstanceState.Window) -> Bool in row.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }?.number
                }
            }
        let showing = { () throws(ApplicationFailure) -> StepOutcome.Scrolled? in
            guard scrolling != .reading else { return nil }
            let values: [Double?] = try scrollBarAttributes.map { attribute throws(ApplicationFailure) in try area.element.elements(attribute).first?.value(.value)?.number }
            let documents: [(document: AXUIElement, rows: [AXUIElement])] = try area.element.elements(.contents).map {
                (document: AXUIElement) throws(ApplicationFailure) -> (document: AXUIElement, rows: [AXUIElement]) in (document, try document.elements(.visibleRows))
            }
            let list: (rows: [AXUIElement], total: Int?)? = documents.first { (entry: (document: AXUIElement, rows: [AXUIElement])) -> Bool in !entry.rows.isEmpty }.map {
                (entry: (document: AXUIElement, rows: [AXUIElement])) -> (rows: [AXUIElement], total: Int?) in
                var total: CFIndex = 0
                let answer: AXError = unsafe AXUIElementGetAttributeValueCount(entry.document, NSAccessibility.Attribute.rows.rawValue as CFString, &total)
                return (rows: entry.rows, total: answer == .success ? total : nil)
            }
            let rows: [StepOutcome.Scrolled.Row] = try (list?.rows ?? []).map { row throws(ApplicationFailure) -> StepOutcome.Scrolled.Row? in
                let placed: Element = try row.element().element
                let index: Int? = placed.values[.index]?.number.map(Int.init)
                guard let index, placed.frame.map({ frame in area.frame?.intersects(frame) ?? true }) ?? true else { return nil }
                var pending: [AXUIElement] = try row.elements(.children).reversed()
                var seen: Set<AXUIElement> = [row]
                var label: Control.Label? = placed.rowLabel(over: [], in: [:])
                while label == nil, seen.count < maxStepIterations, let next = pending.popLast() {
                    guard seen.insert(next).inserted else { continue }
                    label = try next.element().element.rowLabel(over: [], in: [:])
                    pending += try next.elements(.children).reversed()
                }
                return StepOutcome.Scrolled.Row(index: index, label: label?.text)
            }.compactMap(\.self)
            return StepOutcome.Scrolled(horizontal: values[0], vertical: values[1], rows: list?.total, showing: rows)
        }
        let moving: [Int] = asked.filter { axis in area.span.map { span in span[axis] > 0 } ?? true }
        let scrollers: [(axis: Int, bar: AXUIElement, before: Double)] = try moving.map { axis throws(ApplicationFailure) -> (axis: Int, bar: AXUIElement, before: Double)? in
            guard let bar = try area.element.elements(scrollBarAttributes[axis]).first, let before = try bar.value(.value)?.number else { return nil }
            return (axis, bar, before)
        }.compactMap(\.self)
        let position: [Double] = scrollers.map(\.before)
        guard let span = area.span, scrollers.count == moving.count else { return (window, host, position, nil, [], try scrolling == .reporting ? showing() : nil) }
        let pending: [(bar: AXUIElement, before: Double, goal: Double)] = scrollers.compactMap { axis, bar, before in
            let goal = min(max(before - distance[axis] / span[axis], 0), 1)
            return goal == before ? nil : (bar, before, goal)
        }
        guard !pending.isEmpty else { return (window, host, position, .scrollLimit, [], try showing()) }
        let settable: [Bool] = try (scrolling == .writing ? pending : []).map { axis throws(ApplicationFailure) in try axis.bar.settable(.value) }
        guard scrolling == .writing, settable.allSatisfy(\.self) else { return (window, host, position, nil, [], try scrolling == .reporting ? showing() : nil) }
        let moved: [Bool] = try pending.map { axis throws(ApplicationFailure) in
            let answer: AXError = AXUIElementSetAttributeValue(axis.bar, NSAccessibility.Attribute.value.rawValue as CFString, axis.goal as NSNumber)
            let after: Double? = try answer == .success ? axis.bar.value(.value)?.number : nil
            return after.map { after in after != axis.before } ?? false
        }
        guard moved.contains(true) else { throw ApplicationFailure(subject: "scroll bars of \(aimed?.name ?? "process \(process)")", reason: .readBack(nil)) }
        return (window, host, position, .value, [], try showing())
    }

    static func reach(
        _ element: AXUIElement?,
        at ref: Int,
        revealing: Bool,
    ) throws(ApplicationFailure) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) {
        guard let element else { throw ApplicationFailure(subject: "ref \(ref)", reason: .notOpen(nearest: [])) }
        let aimed: CGRect? = try element.frame
        var scrolled: StepOutcome.Scrolled?
        var descended: [StepOutcome.Attempt] = []
        if let aimed,
            let area = try scrollArea(
                from: element,
                skipSelf: true,
                matching: { frame, content, _ in
                    guard let frame, content != nil else { return false }
                    return !frame.contains(CGPoint(x: aimed.midX, y: aimed.midY))
                },
            ), let frame = area.frame, let content = area.content
        {
            var answered: CFTypeRef?
            let shown: AXError = unsafe AXUIElementCopyParameterizedAttributeValue(
                area.element,
                NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue as CFString,
                element,
                &answered,
            )
            let refusal: ApplicationFailure? =
                switch shown {
                    case .success, .illegalArgument, .parameterizedAttributeUnsupported, .attributeUnsupported: nil
                    case let answer:
                        ApplicationFailure(
                            answer,
                            subject: "\(NSAccessibility.ParameterizedAttribute.scrollToShowDescendant.rawValue) of \(area.element.name)",
                            process: area.element.process,
                            call: .action,
                        )
                }
            descended = refusal.map { failure in [StepOutcome.Attempt(route: .accessibility, failure: failure)] } ?? []
            let moved: [Double?] = try scrollBarAttributes.indices.map { axis throws(ApplicationFailure) -> Double? in
                guard let bar = try area.element.elements(scrollBarAttributes[axis]).first else { return nil }
                guard shown != .success else { return try bar.value(.value)?.number }
                let (start, size, extent, center): (Double, Double, Double, Double) =
                    axis == 0 ? (frame.minX, frame.width, content.width, aimed.midX) : (frame.minY, frame.height, content.height, aimed.midY)
                guard extent > size, let value = try bar.value(.value)?.number else { return nil }
                let goal: Double = min(max((center - start + value * (extent - size) - size / 2) / (extent - size), 0), 1)
                let answer: AXError = AXUIElementSetAttributeValue(bar, NSAccessibility.Attribute.value.rawValue as CFString, goal as NSNumber)
                return answer == .success ? try bar.value(.value)?.number : nil
            }
            scrolled = moved.contains { value in value != nil } ? StepOutcome.Scrolled(horizontal: moved[0], vertical: moved[1], rows: nil, showing: []) : nil
        }
        let read = element.attributes([.activationPoint, .position, .size])
        guard read.answer == .success else { throw element.failure(read.answer, reading: "position") }
        let frame: CGRect? = read.values.frame
        let offered: (answer: AXError, actions: [NSAccessibility.Action]) = revealing ? element.actions() : (.success, [])
        let alternate: Bool = try element.answered(offered.answer, offered.actions, reading: "actions")?.contains(.showAlternateUI) == true
        let revealed: AXError = alternate ? AXUIElementPerformAction(element, NSAccessibility.Action.showAlternateUI.rawValue as CFString) : .success
        guard let point = read.values[.activationPoint]?.point ?? frame.map({ frame in CGPoint(x: frame.midX, y: frame.midY) }) else {
            throw ApplicationFailure(subject: "position of \(element.name)", reason: .absent)
        }
        let tried: [StepOutcome.Attempt] =
            revealed == .success
            ? []
            : [
                StepOutcome.Attempt(
                    route: .accessibility,
                    failure: ApplicationFailure(revealed, subject: "\(NSAccessibility.Action.showAlternateUI.rawValue) on \(element.name)", process: element.process, call: .action),
                )
            ]
        return try (Input.Sample(at: SIMD2(point.x, point.y), pressure: nil, tilt: nil), element.window, descended + tried, scrolled)
    }
}

extension ApplicationSession {
    // --- [WINDOW_ARRANGEMENT]

    func plan(_ step: ActionStep, on ref: Int, presented: Bool) async throws(ApplicationFailure) -> ActionStep.Plan {
        let workAreas: [Display.WorkArea] = if case .set(_, .rect) = step.action { await Display.workAreas() } else { [] }
        let element = try await resolve(ref)
        guard !closed else { throw ApplicationFailure(subject: instance.application.name, reason: .system(.noSuchProcess)) }
        if case .set(_, .rect) = step.action, Task.isCancelled { throw ApplicationFailure(subject: instance.application.name, reason: .cancelled) }
        return try step.plan(
            on: element,
            presented: presented,
            workAreas: workAreas,
            beforeFrameWrite: { number in
                guard element.process == instance.process.pid else { return nil }
                if let previous = arrangementWindows[number], previous != element { forgetArrangement(of: number) }
                return windowHistory.stopMotion(of: number)
            },
            recordFrame: { number, before, after in
                guard before != after, element.process == instance.process.pid else { return }
                if let previous = arrangementWindows[number], previous != element { forgetArrangement(of: number) }
                windowHistory.record(window: number, before: before, after: after)
                arrangementWindows[number] = element
            },
        )
    }

    func applyArrangement(_ change: WindowHistory.Change, at ref: Int, motion: ActionStep.WindowMotion) async throws(ApplicationFailure) -> CGRect {
        var workAreas = await Display.workAreas()
        guard !closed else { throw ApplicationFailure(subject: instance.application.name, reason: .system(.noSuchProcess)) }
        guard !Task.isCancelled else { throw ApplicationFailure(subject: instance.application.name, reason: .cancelled) }
        let selected = { () -> AXUIElement? in
            guard self.open[ref] != nil, let id = self.located[ref] else { return nil }
            return self.handles[id]
        }
        guard let element = selected() else { throw ApplicationFailure(subject: "window ref \(ref)", reason: .notOpen(nearest: [])) }
        guard element.process == instance.process.pid, let number = try element.drawingWindow else {
            throw ApplicationFailure(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
        }
        let read = element.attributes([.role, .enabled])
        guard read.answer == .success else { throw element.failure(read.answer, reading: "window attributes") }
        let role = read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
        guard role == .window, let before = try element.frame else {
            throw ApplicationFailure(subject: element.name, reason: .absent)
        }
        guard read.values[.enabled]?.bool != false else { throw ApplicationFailure(subject: element.name, reason: .disabled) }
        if let previous = arrangementWindows[number], previous != element { forgetArrangement(of: number) }
        let destination: (display: Display, usableBounds: CGRect?)? =
            switch change {
                case .stash(let arrangement, let display, _, _): (display, arrangement.usableBounds)
                case .peek, .reveal: windowHistory.stash(for: number).map { stash in (stash.display, nil) }
                case .place, .undo, .cycle, .restore: nil
            }
        let validateDestination = { (areas: [Display.WorkArea]) throws(ApplicationFailure) in
            if let destination,
                !areas.contains(where: { area in
                    area.id == destination.display.id && area.bounds == destination.display.bounds
                        && destination.usableBounds.map(area.usableBounds.contains) != false
                })
            {
                throw ApplicationFailure(subject: "stash display of \(element.name)", reason: .outsideDisplays)
            }
        }
        try validateDestination(workAreas)
        guard let placement = windowHistory.target(for: change, of: number, from: before) else {
            throw ApplicationFailure(subject: "placement of \(element.name)", reason: .absent)
        }
        let initial = windowHistory.stopMotion(of: number) ?? before
        var current = before
        var animation: UUID?
        defer {
            if let animation { windowHistory.stopMotion(of: number, matching: animation) }
        }
        if case .animated = motion, before != placement.frame, WindowFrameTiming.permitsMotion,
            let display = DesktopGeometry.greatestOverlap(with: placement.frame, in: workAreas, bounds: \.bounds),
            try applicationElement.value(.enhancedUserInterface)?.bool != true
        {
            let (progress, ticks) = AsyncStream<CGFloat>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let id = windowHistory.startMotion(of: number, from: initial, ticks: ticks)
            animation = id
            arrangementWindows[number] = element
            let started = ContinuousClock.now
            let deadline = started + windowFrameMotionDuration
            let expiration = Task {
                try await ContinuousClock().sleep(until: deadline)
                ticks.finish()
            }
            let timing = await WindowFrameTiming.start(on: display, at: started, feeding: ticks)
            defer {
                expiration.cancel()
                await timing?.stop()
            }
            var travel: WindowFrameMotion?
            for await fraction in progress {
                guard !closed, !Task.isCancelled, windowHistory.isMoving(number, as: id), selected() == element,
                    ContinuousClock.now < deadline, WindowFrameTiming.permitsMotion
                else { break }
                if travel == nil { travel = try WindowFrameMotion(from: before, to: placement, on: element) }
                try travel?.advance(fraction, on: element, in: workAreas, until: deadline)
            }
            workAreas = await Display.workAreas()
            guard !closed else { throw ApplicationFailure(subject: instance.application.name, reason: .system(.noSuchProcess)) }
            guard !Task.isCancelled, windowHistory.isMoving(number, as: id) else {
                throw ApplicationFailure(subject: "window ref \(ref)", reason: .cancelled)
            }
            guard selected() == element, try element.drawingWindow == number, let settled = try element.frame else {
                throw ApplicationFailure(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
            }
            guard workAreas.contains(where: { area in area.id == display.id && area.bounds == display.bounds && area.usableBounds == display.usableBounds }) else {
                throw ApplicationFailure(subject: "placement display of \(element.name)", reason: .outsideDisplays)
            }
            try validateDestination(workAreas)
            current = settled
        }
        guard !Task.isCancelled else { throw ApplicationFailure(subject: "window ref \(ref)", reason: .cancelled) }
        let after = try ActionStep.setFrame(
            placement.frame,
            on: element,
            from: current,
            role: role,
            workAreas: workAreas,
            acceptingSizeFor: placement.arrangement,
            observingCancellation: true,
        )
        try windowHistory.record(placement, for: number, from: initial, to: after)
        arrangementWindows[number] = element
        return after
    }

    package func arrangementHistory(for window: CGWindowID) throws(ApplicationFailure) -> (initial: CGRect, stash: WindowHistory.Stash?)? {
        guard !closed, let held = arrangementWindows[window], let initial = windowHistory.initialFrame(for: window),
            try applicationElement.elements(.windows).contains(held), try held.drawingWindow == window
        else { return nil }
        return (initial, windowHistory.stash(for: window))
    }
}

extension AttributeValue.Scalar {
    func states(_ asked: Self, within step: Double? = nil, masked: Bool = false) -> Bool {
        switch (self, asked, number, asked.number, step) {
            case (.text(let shown), .text(let goal), _, _, _) where masked: shown.utf16.count == goal.utf16.count
            case (.number(let shown), .bool(let flag), _, _, _): (shown != 0) == flag
            case (_, _, .some(let shown), .some(let goal), .some(let step)): abs(shown - goal) < step
            case (_, _, .some(let shown), .some(let goal), .none): Float(shown) == Float(goal)
            case (_, _, _, _, _): self == asked
        }
    }
}

extension AXUIElement {
    fileprivate func menus() throws(ApplicationFailure) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var seen: Set<AXUIElement> = [self]
        var stack: [(element: AXUIElement, depth: Int)] = try elements(.children).reversed().map { child in (child, 1) }
        while let current = stack.popLast() {
            guard current.depth <= maxMenuDepth, seen.insert(current.element).inserted else { continue }
            switch try current.element.role {
                case .some(.menu), .some(.list): result.append(current.element)
                case .some(.scrollArea):
                    stack.append(contentsOf: try current.element.elements(.children).reversed().map { child in (child, current.depth + 1) })
                case .some, .none: break
            }
        }
        return result
    }
}
