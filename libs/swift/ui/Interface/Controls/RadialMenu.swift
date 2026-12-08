import AppKit
import CoreGraphics
import Observation
public import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

private struct RadialMenuLayout: Layout, Hashable {
    // --- [DIMENSIONS]

    let ringCount: Int
    let cornerRadius: CGFloat?
    let spacing: CGFloat

    var step: CGFloat { 2 * .pi / CGFloat(max(1, ringCount)) }

    private var bandFraction: CGFloat {
        guard ringCount > 0 else { return 1 }
        let halfChord = ringCount > 1 ? sin(step / 2) : 1
        let centerReach = cornerRadius == nil ? 1 : CGFloat(2).squareRoot()
        return min(1 / (2 + centerReach), halfChord / (1 + halfChord))
    }

    func radius(in bounds: CGRect) -> CGFloat { min(bounds.width, bounds.height) / 2 }

    func centerInset(in bounds: CGRect) -> CGFloat { radius(in: bounds) * (1 - bandFraction) }

    func outline(in bounds: CGRect) -> RoundedRectangle {
        let radius = radius(in: bounds)
        return RoundedRectangle(cornerRadius: min(cornerRadius ?? radius, radius), style: .circular)
    }

    // --- [POSITIONS]

    func direction(for slot: Int, layoutDirection: LayoutDirection = .leftToRight) -> CGPoint {
        let angle = CGFloat(slot - 1) * step
        let x = sin(angle)
        return CGPoint(x: layoutDirection == .rightToLeft ? -x : x, y: -cos(angle))
    }

    func slot(at point: CGPoint, in bounds: CGRect, layoutDirection: LayoutDirection) -> Int {
        guard ringCount > 0 else { return 0 }
        let x = layoutDirection == .rightToLeft ? bounds.midX - point.x : point.x - bounds.midX
        let index = Int((atan2(x, bounds.midY - point.y) / step + 0.5).rounded(.down))
        return (index + ringCount) % ringCount + 1
    }

    func isHalfTurn(from previous: Int?, to next: Int?) -> Bool {
        guard let previous, let next, previous > 0, next > 0 else { return false }
        return ringCount.isMultiple(of: 2) && abs(next - previous) == ringCount / 2
    }

    // --- [LAYOUT]

    func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let diameter =
            subviews.lazy.map { subview in
                let size = subview.sizeThatFits(.unspecified)
                return hypot(size.width, size.height)
            }.max() ?? 0
        let side = (diameter + spacing) / bandFraction
        return CGSize(width: side, height: side)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let orbit = centerInset(in: bounds)
        for subview in subviews {
            let slot = subview[RadialSlotKey.self]
            let offset = slot == 0 ? CGPoint.zero : direction(for: slot)
            let point = CGPoint(x: bounds.midX + orbit * offset.x, y: bounds.midY + orbit * offset.y)
            subview.place(at: point, anchor: .center, proposal: .unspecified)
        }
    }
}

private enum RadialSlotKey: LayoutValueKey {
    static let defaultValue = 0
}

@Animatable
private struct RadialSector: Shape {
    let width: CGFloat
    var direction: CGPoint

    func path(in bounds: CGRect) -> Path {
        let fullTurn = CGFloat.pi * 2
        guard width < fullTurn else { return Path(bounds) }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return Path { path in
            path.move(to: center)
            path.addRelativeArc(
                center: center,
                radius: hypot(bounds.width, bounds.height) / 2,
                startAngle: .radians(atan2(direction.y, direction.x) - width / 2),
                delta: .radians(width),
            )
            path.closeSubpath()
        }
    }
}

public struct RadialMenu<ID: Hashable & Sendable, SlotID: Hashable & Sendable>: View {
    // --- [CONTENT]

    public struct StrokeAdvancement: Sendable {
        fileprivate let stepsPerRadius: UInt16
        fileprivate let perform: @MainActor @Sendable (_ slot: SlotID, _ command: ID, _ signedSteps: Int) -> Void

        public init?(
            stepsPerRadius: UInt16,
            perform: @escaping @MainActor @Sendable (_ slot: SlotID, _ command: ID, _ signedSteps: Int) -> Void,
        ) {
            guard stepsPerRadius > 0 else { return nil }
            self.stepsPerRadius = stepsPerRadius
            self.perform = perform
        }
    }

    private struct Slot: Identifiable {
        let id: SlotID
        let position: Int
        let command: InterfaceCommand<ID>

        var target: Target? { command.isEnabled ? Target(slot: id, command: command.id) : nil }
    }

    private let slots: [Slot?]
    private let cornerRadius: CGFloat?
    private let selection: SlotID?
    private let strokeAdvancement: StrokeAdvancement?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.interfaceTheme) private var theme
    @State private var drag = DragTracking()
    @State private var radialSize = CGSize.zero
    @ScaledMetric(relativeTo: .body) private var minimumLabelSize: CGFloat = 24

    public init(
        _ inventory: CommandInventory<ID>,
        slots: OrderedDictionary<SlotID, ID?>,
        center: SlotID? = nil,
        selection: SlotID? = nil,
        cornerRadius: CGFloat? = nil,
        strokeAdvancement: StrokeAdvancement? = nil,
    ) {
        var resolved: [Slot?] = [nil]
        resolved.reserveCapacity(slots.count + 1)
        for (id, commandID) in slots {
            let position = center == .some(id) ? 0 : resolved.endIndex
            let slot = commandID.flatMap { inventory[$0] }.map { Slot(id: id, position: position, command: $0) }
            if position == 0 {
                resolved[0] = slot
            } else {
                resolved.append(slot)
            }
        }
        self.slots = resolved
        self.selection = selection
        self.cornerRadius = cornerRadius.flatMap { radius in radius.isFinite ? max(0, radius) : nil }
        self.strokeAdvancement = strokeAdvancement
    }

    public var body: some View {
        let items = slots.compactMap(\.self)
        if !items.isEmpty {
            let spacing = theme.metrics.itemSpacing ?? 8
            let layout = RadialMenuLayout(ringCount: slots.count - 1, cornerRadius: cornerRadius, spacing: spacing)
            let targets = slots.map { item in isEnabled ? item?.target : nil }
            let context = DragContext(
                targets: targets,
                size: radialSize,
                direction: layoutDirection,
                layout: layout,
                stepsPerRadius: strokeAdvancement?.stepsPerRadius,
            )
            let selected = items.first { item in item.id == selection }?.position
            ViewThatFits {
                layout {
                    buttons(items, selected: displayedSelection(in: context, resting: selected), showTitles: false)
                }
                .background { dragSurface(context, selected: selected) }
                .onGeometryChange(for: CGSize.self) { proxy in
                    let size = proxy.size
                    return size.width.isFinite && size.height.isFinite ? size : .zero
                } action: { size in
                    radialSize = size
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: spacing) {
                        buttons(items, selected: selected, showTitles: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .focusSection()
            .accessibilityElement(children: .contain)
        }
    }

    // --- [ACTIVATION]

    private func buttons(_ items: [Slot], selected: Int?, showTitles: Bool) -> some View {
        ForEach(items) { item in
            button(item.command, isSelected: selected == item.position, showTitle: showTitles)
                .layoutValue(key: RadialSlotKey.self, value: item.position)
                .accessibilitySortPriority(-Double(item.position))
        }
    }

    private func button(_ command: InterfaceCommand<ID>, isSelected: Bool, showTitle: Bool) -> some View {
        let title = Text(verbatim: command.title)
        return Button(role: command.role) {
            command.perform()
        } label: {
            Group {
                if let symbol = command.systemImage, showTitle {
                    Label {
                        title
                    } icon: {
                        Image(systemName: symbol)
                    }
                } else if let symbol = command.systemImage {
                    Image(systemName: symbol)
                } else {
                    title
                }
            }
            .frame(minWidth: minimumLabelSize, minHeight: minimumLabelSize)
        }
        .buttonStyle(SurfaceButtonStyle(isSelected ? .filled : .tinted))
        .disabled(!command.isEnabled)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityHint(Text(verbatim: command.subtitle ?? ""), isEnabled: command.subtitle != nil)
        .selectionCue(isSelected, in: Capsule())
        .motionAnimation(.smooth(duration: 0.14), value: isSelected)
    }

    // --- [DRAG]

    fileprivate struct Target: Hashable {
        let slot: SlotID
        let command: ID
    }

    fileprivate struct DragContext: Hashable {
        let targets: [Target?]
        let size: CGSize
        let direction: LayoutDirection
        let layout: RadialMenuLayout
        let stepsPerRadius: UInt16?

        var bounds: CGRect { CGRect(origin: .zero, size: size) }

        func sample(at point: CGPoint, outline: CGPath, center: CGPath) -> DragSample? {
            guard point.x.isFinite, point.y.isFinite, outline.contains(point) else { return nil }
            let position = center.contains(point) ? 0 : layout.slot(at: point, in: bounds, layoutDirection: direction)
            guard targets[position] != nil else { return nil }
            let band: Int? = stepsPerRadius.flatMap { steps in
                let radius = layout.radius(in: bounds)
                let distance = hypot(point.x - bounds.midX, point.y - bounds.midY) / radius
                return Int(exactly: (distance * CGFloat(steps)).rounded(.down))
            }
            return DragSample(position: position, band: band)
        }
    }

    fileprivate struct DragSample {
        let position: Int
        let band: Int?

        func steps(from previous: Self?) -> Int? {
            guard let previous, previous.position == position, let band, let previousBand = previous.band, band != previousBand else {
                return nil
            }
            return band - previousBand
        }
    }

    fileprivate struct DragSelection: Equatable {
        let context: DragContext
        let position: Int?
    }

    @Observable
    fileprivate final class DragTracking {
        @ObservationIgnored var sample: DragSample?
        var selection: DragSelection?

        func reset() {
            sample = nil
            selection = nil
        }
    }

    private func displayedSelection(in context: DragContext, resting: Int?) -> Int? {
        if let selection = drag.selection, selection.context == context { selection.position } else { resting }
    }

    private func dragSurface(_ context: DragContext, selected: Int?) -> some View {
        let shape = context.layout.outline(in: context.bounds)
        let outline = shape.path(in: context.bounds)
        let center = shape.inset(by: context.layout.centerInset(in: context.bounds)).path(in: context.bounds)
        let outlinePath = outline.cgPath
        let centerPath = center.cgPath
        let shown = displayedSelection(in: context, resting: selected)
        let canDrag = !context.bounds.isEmpty && context.targets.contains { $0 != nil }
        return Color.clear
            .interfaceMaterial(.floating, in: outline)
            .overlay {
                highlight(shown, context: context, outline: outline, center: center)
                    .transaction(value: shown) { transaction in
                        if drag.selection?.context != context { transaction.disablesAnimations = true }
                    }
                    .allowsHitTesting(false)
            }
            .contentShape(.interaction, outline)
            .gesture(
                RadialPanGesture(isEnabled: canDrag) { state, converter in
                    receiveDrag(state, converter: converter, in: context, outline: outlinePath, center: centerPath)
                }
            )
            .onDisappear {
                if drag.selection?.context == context { drag.reset() }
            }
            .id(context)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
    }

    @ViewBuilder private func highlight(_ position: Int?, context: DragContext, outline: Path, center: Path) -> some View {
        let fill = theme.colors.selection.opacity(0.24)
        switch position {
            case 0: center.fill(fill)
            case let position?:
                Path { path in
                    path.addPath(outline)
                    path.addPath(center)
                }
                .fill(fill, style: FillStyle(eoFill: true))
                .mask {
                    RadialSector(
                        width: context.layout.step,
                        direction: context.layout.direction(for: position, layoutDirection: context.direction),
                    )
                    .motionAnimation(.easeOut(duration: 0.14), value: position)
                }
            case nil: EmptyView()
        }
    }

    private func receiveDrag(
        _ state: NSGestureRecognizer.State,
        converter: NSGestureRecognizerRepresentableCoordinateSpaceConverter,
        in context: DragContext,
        outline: CGPath,
        center: CGPath,
    ) {
        let active = drag.selection?.context == context ? drag.selection : nil
        guard isEnabled, radialSize == context.size, layoutDirection == context.direction, !context.bounds.isEmpty,
            state != .cancelled
        else {
            if active != nil { drag.reset() }
            return
        }

        let point = converter.localLocation
        let previous: DragSample?
        switch state {
            case .began:
                if active != nil { drag.reset() }
                guard let translation = converter.localTranslation else { return }
                let start = CGPoint(x: point.x - translation.x, y: point.y - translation.y)
                guard start.x.isFinite, start.y.isFinite, outline.contains(start) else { return }
                previous = context.sample(at: start, outline: outline, center: center)
            case .changed, .ended:
                guard active != nil else { return }
                previous = drag.sample
            default:
                return
        }

        let sample = context.sample(at: point, outline: outline, center: center)
        let next: DragSelection? = state == .ended ? nil : DragSelection(context: context, position: sample?.position)
        drag.sample = state == .ended ? nil : sample
        if drag.selection != next {
            var transaction = Transaction()
            transaction.disablesAnimations = context.layout.isHalfTurn(from: active?.position, to: sample?.position)
            withTransaction(transaction) { drag.selection = next }
        }
        guard let sample, let target = context.targets[sample.position], let item = slots[sample.position], item.target == target else {
            return
        }
        if let strokeAdvancement, let steps = sample.steps(from: previous) {
            strokeAdvancement.perform(target.slot, target.command, steps)
        } else if state == .ended {
            item.command.perform()
        }
    }
}

private struct RadialPanGesture: NSGestureRecognizerRepresentable {
    let isEnabled: Bool
    let receive: @MainActor (NSGestureRecognizer.State, CoordinateSpaceConverter) -> Void

    func makeNSGestureRecognizer(context _: Context) -> NSPanGestureRecognizer {
        let recognizer = NSPanGestureRecognizer(target: nil, action: nil)
        recognizer.allowedTouchTypes = []
        recognizer.isCancellableByScrollGesture = true
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: NSPanGestureRecognizer, context _: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleNSGestureRecognizerAction(_ recognizer: NSPanGestureRecognizer, context: Context) {
        receive(recognizer.state, context.converter)
    }
}
