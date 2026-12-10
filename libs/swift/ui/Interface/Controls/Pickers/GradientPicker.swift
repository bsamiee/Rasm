import AppKit
import CoreGraphics
import Foundation
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

private final class GradientStopWell: NSColorWell {
    // --- [SESSION]

    var accept: ((GradientStopWell) -> Void)?
    var dismiss: ((GradientStopWell) -> Void)?
    var expected: CGColor?
    private var observations: [NotificationCenter.ObservationToken] = []

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { endEditing() } else { releasePanel() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let host = unsafe window else { return }
        guard host.isVisible, !isHiddenOrHasHiddenAncestor, isEnabled, expected != nil else {
            endEditing()
            return
        }
        activate(true)
        let center = NotificationCenter.default
        let windows: [NSWindow] = [host, NSColorPanel.shared]
        observations = windows.flatMap { window -> [NotificationCenter.ObservationToken] in
            let closing = center.addObserver(of: window, for: .willClose) { [weak self] _ in self?.endEditing() }
            let minimizing = center.addObserver(of: window, for: .willMiniaturize) { [weak self] _ in self?.endEditing() }
            let occlusion = center.addObserver(of: window, for: .didChangeOcclusionState) { [weak self, weak window] _ in
                if window?.isVisible == false { self?.endEditing() }
            }
            return [closing, minimizing, occlusion]
        }
    }

    override func viewDidHide() {
        endEditing()
        super.viewDidHide()
    }

    override func deactivate() {
        let editing = !observations.isEmpty
        observations.removeAll()
        super.deactivate()
        if editing { notifyDismissal() }
    }

    func releasePanel() {
        observations.removeAll()
        if isActive { super.deactivate() }
    }

    private func endEditing() {
        releasePanel()
        notifyDismissal()
    }

    private func notifyDismissal() {
        Task { @MainActor [weak self] in
            guard let self, !isActive else { return }
            dismiss?(self)
        }
    }

    // --- [COLOR_ACTION]

    func display(_ color: CGColor) {
        guard let native = NSColor(cgColor: color) else {
            expected = nil
            endEditing()
            return
        }
        expected = color
        if self.color != native { self.color = native }
    }

    @objc func acceptStopColor() {
        guard isActive, isEnabled else { return }
        guard !isHiddenOrHasHiddenAncestor, unsafe window?.isVisible == true, NSColorPanel.shared.isVisible else {
            endEditing()
            return
        }
        accept?(self)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GradientPicker: View {
    private let label: Text
    private let gradient: EditableField<EditableGradient>
    private let supportsOpacity: Bool

    public init(
        _ label: Text,
        gradient: EditableField<EditableGradient>,
        supportsOpacity: Bool = true,
    ) {
        self.label = label
        self.gradient = gradient
        self.supportsOpacity = supportsOpacity
    }

    public var body: some View {
        GradientEditor(label: label, supportsOpacity: supportsOpacity, source: gradient)
            .id(gradient.id)
    }
}

private struct GradientEditor: View {
    // --- [SESSION]

    private struct DragContact: Equatable, Sendable {
        let stopID: UUID
        let start: CGPoint
    }

    private struct Drag {
        let contact: DragContact
        let origin: CGFloat
        var expected: CGFloat?
    }

    // --- [VALUES]

    let label: Text
    let supportsOpacity: Bool
    let source: EditableField<EditableGradient>
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: UUID?
    @State private var selection: (stopID: UUID, well: GradientStopWell)?
    @State private var drag: Drag?
    @GestureState private var dragContact: DragContact?
    @Namespace private var trackCoordinates
    @ScaledMetric(relativeTo: .body) private var handleWidth = 18.0

    init(label: Text, supportsOpacity: Bool, source: EditableField<EditableGradient>) {
        self.label = label
        self.supportsOpacity = supportsOpacity
        self.source = source
    }

    private var gradient: EditableGradient? { source.value }

    // --- [PRESENTATION]

    var body: some View {
        if let gradient { editor(gradient) }
    }

    private func editor(_ current: EditableGradient) -> some View {
        let stop = selection.flatMap { selected in current[id: selected.stopID] }
        let content = VStack(alignment: .leading, spacing: 8) {
            label
                .accessibilityHidden(true)
            track(current)
            HStack {
                editButton(LocalizedStringResource("Add Stop", bundle: .module), symbol: "plus") { insert(near: selectedStop) }
                editButton(LocalizedStringResource("Remove Stop", bundle: .module), symbol: "minus") { if let stop { remove(stop.id) } }
                    .disabled(stop == nil)
                editButton(
                    LocalizedStringResource("Distribute Stops", bundle: .module),
                    symbol: "distribute.horizontal.center",
                    action: distribute,
                )
                .disabled(current.stops.isEmpty)

                Spacer(minLength: 0)
                if let selection, let stop { colorWell(for: stop, using: selection.well) }
            }
            .controlSize(.small)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        let keyboard = content.onKeyPress(.escape, phases: .down) { event in
            guard isEnabled, event.modifiers.isEmpty, selection != nil else { return .ignored }
            deselect()
            return .handled
        }
        let editing = keyboard.onChange(of: stop?.id) { if selectedStop == nil { deselect() } }
        return
            editing
            .onChange(of: dragContact) { previous, _ in
                if let previous, drag?.contact == previous { drag = nil }
            }
            .onChange(of: isEnabled) { _, enabled in
                guard !enabled else { return }
                drag?.expected = nil
                deselect()
            }
            .onDisappear {
                deselect()
                drag = nil
            }
    }

    private func track(_ current: EditableGradient) -> some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - handleWidth)
            let height = geometry.size.height
            let shape = RoundedRectangle(cornerRadius: 5)
            let preview = current.preview(horizontal: true)
                .scaleEffect(x: layoutDirection == .leftToRight ? 1 : -1, y: 1)
                .background(.quaternary)
                .clipShape(shape)
                .overlay { shape.strokeBorder(.separator) }
                .overlay { Rectangle().fill(.separator).frame(width: 1, height: 8) }
            ZStack(alignment: .topLeading) {
                preview
                    .frame(width: width, height: height - 8)
                    .contentShape(shape)
                    .gesture(trackTap(in: width))
                    .position(x: geometry.size.width / 2, y: height / 2)
                    .accessibilityHidden(true)

                ForEach(current.stops.enumerated(), id: \.element.id) { index, stop in
                    handle(stop, number: index + 1, width: width, height: height)
                }
            }
            .coordinateSpace(.named(trackCoordinates))
            .environment(\.layoutDirection, .leftToRight)
        }
        .frame(minWidth: handleWidth * 6, minHeight: handleWidth + 12, maxHeight: handleWidth + 12)
    }

    private func editButton(_ title: LocalizedStringResource, symbol: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .help(Text(title))
    }

    private func handle(_ stop: EditableGradient.Stop, number: Int, width: CGFloat, height: CGFloat) -> some View {
        let isSelected = selection?.stopID == stop.id
        let isFrontmost = (dragContact?.stopID ?? focused) == stop.id
        let shape = RoundedRectangle(cornerRadius: 4)
        let fromLeading = layoutDirection == .leftToRight ? stop.location : 1 - stop.location
        let swatch = shape.fill(Color(cgColor: stop.color))
            .background(.background, in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.55), lineWidth: 1) }
            .overlay { shape.strokeBorder(.tint, lineWidth: isSelected ? 3 : 0) }
            .frame(width: handleWidth, height: height)
            .contentShape([.interaction, .focusEffect], shape)
        let button = Button {
            if selection?.stopID == stop.id, selection?.well.isActive == true {
                focused = stop.id
                deselect()
            } else {
                select(stop.id)
            }
        } label: {
            swatch
        }
        .buttonStyle(.plain)
        .focused($focused, equals: stop.id)
        .selectionCue(isSelected, in: shape)
        .position(x: handleWidth / 2 + width * fromLeading, y: height / 2)
        let input = button.zIndex(isFrontmost ? 2 : isSelected ? 1 : 0)
            .gesture(dragGesture(for: stop.id, in: width), isEnabled: isEnabled && width > 0)
            .onKeyPress(phases: [.down, .repeat]) { event in handle(event, for: stop.id) }
        let percent = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))
        let accessibleLabel = Text("Stop \(number)", bundle: .module)
        let accessibleValue = Text(Double(stop.location), format: percent)
        let accessibility = input.accessibilityLabel(accessibleLabel)
            .accessibilityValue(accessibleValue)
        return
            accessibility
            .accessibilityAdjustableAction { direction in adjust(stop.id, direction: direction) }
            .accessibilityAction(named: Text("Remove Stop", bundle: .module)) { remove(stop.id) }
    }

    private func handle(_ event: KeyPress, for id: UUID) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        switch event.key {
            case .leftArrow, .rightArrow:
                guard event.modifiers.isSubset(of: .option) else { return .ignored }
                let increasing: KeyEquivalent = layoutDirection == .leftToRight ? .rightArrow : .leftArrow
                let amount: CGFloat = event.modifiers.contains(.option) ? 0.01 : 0.05
                nudge(id, by: event.key == increasing ? amount : -amount)
            case .delete, .deleteForward:
                guard event.phase == .down, event.modifiers.isEmpty else { return .ignored }
                remove(id)
            case "+", "=":
                guard event.phase == .down, event.modifiers.isSubset(of: .shift), let stop = gradient?[id: id] else { return .ignored }
                insert(near: stop)
            case "e":
                guard event.phase == .down, event.modifiers.isEmpty else { return .ignored }
                distribute()
            default: return .ignored
        }
        return .handled
    }

    // --- [GESTURES]

    private func trackTap(in width: CGFloat) -> some Gesture {
        let coordinates = NamedCoordinateSpace.named(trackCoordinates)
        return SpatialTapGesture(count: 2, coordinateSpace: coordinates)
            .exclusively(before: SpatialTapGesture(coordinateSpace: coordinates))
            .onEnded { tap in
                guard isEnabled, width > 0 else { return }
                switch tap {
                    case .first: distribute()
                    case .second(let value):
                        let fraction = (value.location.x - handleWidth / 2) / width
                        insert(at: centerSnap(layoutDirection == .leftToRight ? fraction : 1 - fraction))
                }
            }
    }

    private func dragGesture(for id: UUID, in width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(trackCoordinates))
            .updating($dragContact) { event, contact, _ in
                contact = DragContact(stopID: id, start: event.startLocation)
            }
            .onChanged { move($0, stopID: id, width: width, ended: false) }
            .onEnded { move($0, stopID: id, width: width, ended: true) }
    }

    private func move(_ event: DragGesture.Value, stopID: UUID, width: CGFloat, ended: Bool) {
        let contact = DragContact(stopID: stopID, start: event.startLocation)
        let isActive = drag?.contact == contact
        guard isActive || (drag == nil && !ended) else { return }
        defer { if ended { drag = nil } }
        guard isEnabled, width > 0, let current = gradient, var stop = current[id: stopID] else {
            drag?.expected = nil
            return
        }
        let location = stop.location
        var next = drag ?? Drag(contact: contact, origin: location, expected: location)
        guard next.expected == location else {
            drag?.expected = nil
            return
        }
        if !isActive { focused = stopID }
        let offset = event.translation.width / width
        let proposed = next.origin + (layoutDirection == .leftToRight ? offset : -offset)
        let snaps = abs(event.velocity.width) <= 75 && !NSEvent.modifierFlags.contains(.command)
        stop.location = snaps ? centerSnap(proposed) : proposed
        if location != stop.location {
            var updated = current
            updated[id: stopID] = stop
            next.expected = source.commit(updated, replacing: current)?[id: stopID]?.location
        }
        if !ended { drag = next }
    }

    private func centerSnap(_ location: CGFloat) -> CGFloat {
        abs(location - 0.5) <= 0.025 ? 0.5 : location
    }

    // --- [SELECTION]

    private var selectedStop: EditableGradient.Stop? {
        selection.flatMap { selected in gradient?[id: selected.stopID] }
    }

    private func select(_ id: UUID) {
        guard isEnabled, gradient?[id: id] != nil else { return }
        selection?.well.releasePanel()
        selection = (id, GradientStopWell())
        focused = id
    }

    private func deselect() {
        let well = selection?.well
        selection = nil
        well?.releasePanel()
    }

    private func colorWell(for stop: EditableGradient.Stop, using well: GradientStopWell) -> some View {
        let id = stop.id
        return GradientWellView(well: well, color: stop.color, supportsOpacity: supportsOpacity) { well in
            guard selection?.well === well else { return }
            let current = gradient
            guard selection?.well === well else { return }
            guard let current, var stop = current[id: id] else {
                deselect()
                return
            }
            guard stop.color == well.expected else {
                well.display(stop.color)
                return
            }
            let color = well.color.cgColor
            guard color != stop.color else { return }
            stop.color = color
            var updated = current
            updated[id: id] = stop
            let accepted = source.commit(updated, replacing: current) ?? gradient
            guard selection?.well === well else { return }
            guard let saved = accepted?[id: id]?.color else {
                deselect()
                return
            }
            if saved == color { well.expected = saved } else { well.display(saved) }
        } dismiss: { well in
            guard selection?.well === well else { return }
            selection = nil
        }
        .id(ObjectIdentifier(well))
    }

    // --- [EDITS]

    private func insert(near stop: EditableGradient.Stop?) {
        guard let stop, let gradient else {
            insert(at: 0.5)
            return
        }
        let neighbor =
            if stop.location == 1 {
                gradient.stops.last { candidate in candidate.location < stop.location }?.location ?? 0
            } else {
                gradient.stops.first { candidate in candidate.location > stop.location }?.location ?? 1
            }
        insert(at: (stop.location + neighbor) / 2)
    }

    private func insert(at location: CGFloat) {
        guard isEnabled, let current = gradient else { return }
        let color = current.color(at: location) ?? .black
        let stop = EditableGradient.Stop(color: color, location: location)
        var updated = current
        updated[id: stop.id] = stop
        if source.commit(updated, replacing: current)?[id: stop.id] != nil { select(stop.id) }
    }

    private func distribute() {
        guard isEnabled, let current = gradient else { return }
        let slots = CGFloat(current.stops.count - 1)
        let stops = current.stops.enumerated().map { position, stop in
            var updated = stop
            updated.location = slots == 0 ? 0.5 : CGFloat(position) / slots
            return updated
        }
        if stops != current.stops { source.commit(EditableGradient(stops: stops, angle: current.angle), replacing: current) }
    }

    private func remove(_ id: UUID) {
        guard isEnabled, let current = gradient,
            let index = current.stops.firstIndex(where: { stop in stop.id == id })
        else { return }
        var updated = current
        updated[id: id] = nil
        guard let accepted = source.commit(updated, replacing: current), accepted[id: id] == nil else { return }
        let successor = accepted.stops.dropFirst(index).first ?? accepted.stops.last
        if selection?.stopID == id {
            if let successor { select(successor.id) } else { deselect() }
        }
        if focused == id { focused = successor?.id }
    }

    private func adjust(_ id: UUID, direction: AccessibilityAdjustmentDirection) {
        switch direction {
            case .increment: nudge(id, by: 0.05)
            case .decrement: nudge(id, by: -0.05)
            @unknown default: break
        }
    }

    private func nudge(_ id: UUID, by offset: CGFloat) {
        guard isEnabled, let current = gradient, var stop = current[id: id] else { return }
        let location = stop.location
        stop.location += offset
        guard stop.location != location else { return }
        var updated = current
        updated[id: id] = stop
        source.commit(updated, replacing: current)
    }
}

private struct GradientWellView: NSViewRepresentable {
    let well: GradientStopWell
    let color: CGColor
    let supportsOpacity: Bool
    let accept: (GradientStopWell) -> Void
    let dismiss: (GradientStopWell) -> Void

    func makeNSView(context: Context) -> GradientStopWell {
        well.target = well
        well.action = #selector(GradientStopWell.acceptStopColor)
        well.setAccessibilityLabel(String(localized: "Stop Color", bundle: .module))
        updateNSView(well, context: context)
        return well
    }

    func updateNSView(_ view: GradientStopWell, context: Context) {
        view.accept = accept
        view.dismiss = dismiss
        if !context.environment.isEnabled { view.releasePanel() }
        view.isEnabled = context.environment.isEnabled
        view.supportsAlpha = supportsOpacity
        if view.expected != color { view.display(color) }
    }

    static func dismantleNSView(_ view: GradientStopWell, coordinator _: ()) {
        view.accept = nil
        view.dismiss = nil
        view.releasePanel()
    }
}
