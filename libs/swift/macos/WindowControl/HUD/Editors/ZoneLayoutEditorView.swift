internal import Algorithms
internal import CasePathsCore
internal import Color
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ZoneLayoutEditorView: View {
    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.undoManager) private var undoManager

    @Binding var model: ZoneEditorModel

    @State private var axis = LayoutAxis.horizontal
    @State private var undoTarget = NSObject()

    @Namespace private var canvasSpace

    // --- [CONTENT]

    var body: some View {
        let metrics = model.metrics
        let reference = model.reference
        let zones = model.layout.resolved(in: reference).rects.indexed().filter { _, frame in frame.isFiniteNonEmpty }
        let selected = zones.compactMap { index, _ in model.selection.contains(index) ? index : nil }
        let merge = model.merge
        let outline = theme.surfaceShape(.panel)
        let gridReset = model.gridReset
        let edge = metrics.handleSize?.clamped(to: pixelLength...CGFloat.greatestFiniteMagnitude, fallback: theme.spacing.xl) ?? theme.spacing.xl
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            TextField(LocalizedStringResource("Layout Name", bundle: .module), text: $model.name).textFieldStyle(.bordered)
            HStack(spacing: theme.spacing.item) {
                Picker(LocalizedStringResource("Mode", bundle: .module), selection: Binding(get: { model.mode.kind }, set: { apply(.convert(to: $0)) })) {
                    ForEach(ZoneEditorMode.Kind.allCases, id: \.self) { kind in
                        let edit = ZoneEdit.convert(to: kind)
                        Text(edit.traits.title).tag(kind).disabled(kind == .grid && gridReset != nil)
                    }
                }.pickerStyle(.segmented)
                model.mode.canvas.map { _ in
                    Group {
                        actions([ZoneEdit.add((metrics.addedZone.isFiniteNonEmpty ? metrics.addedZone : ZoneEditorMetrics().addedZone).denormalized(in: reference)), gridReset].compactMap(\.self))
                        Menu(LocalizedStringResource("Select Zone", bundle: .module)) {
                            ForEach(zones.map(\.index), id: \.self) { zone in Button(LocalizedStringResource("Zone \(zone + 1)", bundle: .module)) { model.selection = [zone] } }
                        }.disabled(zones.isEmpty)
                    }
                }
                Menu(LocalizedStringResource("Zone Actions", bundle: .module)) {
                    actions(merge)
                    ForEach(selected, id: \.self) { zone in Section(LocalizedStringResource("Zone \(zone + 1)", bundle: .module)) { actions(model.actions(for: zone, along: axis)) } }
                }.disabled(merge.isEmpty && selected.isEmpty)
            }
            ProportionalFrameLayout(referenceSize: reference.size, minimumSize: CGSize(width: edge, height: edge)) {
                ForEach(zones, id: \.index) { zone, frame in
                    zoneTile(zone, size: frame.size, merging: merge).environment(\.layoutDirection, layoutDirection).proportionalFrame(frame.normalized(in: reference))
                }
            }.clipShape(outline).background(theme.colors.panel, in: outline).hairlineBorder(theme.colors.border, in: outline).overlay {
                GeometryReader { proxy in geometryControls(size: proxy.size, edge: edge, selected: selected) }
            }.coordinateSpace(.named(canvasSpace)).environment(\.layoutDirection, .leftToRight)
            Grid(alignment: .leading, horizontalSpacing: theme.spacing.item, verticalSpacing: theme.spacing.item) {
                GridRow {
                    let title = LocalizedStringResource("Show Spacing", bundle: .module)
                    Toggle(title, isOn: editing($model.showSpacing, named: title))
                    slider(LocalizedStringResource("Column Spacing", bundle: .module), value: $model.spacing.width.real, scale: metrics.spacing)
                    slider(LocalizedStringResource("Row Spacing", bundle: .module), value: $model.spacing.height.real, scale: metrics.spacing)
                }
                GridRow {
                    let title = LocalizedStringResource("Overlap", bundle: .module)
                    Picker(title, selection: editing($model.overlappingAlgorithm, named: title)) {
                        ForEach(OverlappingZonesAlgorithm.allCases, id: \.self) { algorithm in Text(algorithm.title).tag(algorithm) }
                    }
                    slider(LocalizedStringResource("Horizontal Reach", bundle: .module), value: $model.sensitivityRadius.width.real, scale: metrics.sensitivity)
                    slider(LocalizedStringResource("Vertical Reach", bundle: .module), value: $model.sensitivityRadius.height.real, scale: metrics.sensitivity)
                }
                GridRow {
                    let title = LocalizedStringResource("Hotkey", bundle: .module)
                    let label = { (digit: Int?) in digit.map { value in Text(verbatim: String(value)) } ?? Text("None", bundle: .module) }
                    Text(title)
                    Menu {
                        ForEach([Int?.none] + (0...9).map(Int?.some), id: \.self) { digit in
                            Button {
                                editing($model.hotkey, named: title).wrappedValue = .chosen(digit)
                            } label: {
                                label(digit)
                            }
                        }
                    } label: {
                        label(model.quickHotkey)
                    }.accessibilityLabel(Text(title)).accessibilityValue(label(model.quickHotkey))
                }
            }
        }.padding(theme.spacing.contentPadding).onModifierKeysChanged(mask: metrics.rowSplitModifiers) { _, keys in
            axis = !metrics.rowSplitModifiers.isEmpty && keys.isSuperset(of: metrics.rowSplitModifiers) ? .vertical : .horizontal
        }.onDisappear { undoManager?.removeAllActions(withTarget: undoTarget) }
    }

    private func geometryControls(size: CGSize, edge: CGFloat, selected: [Int]) -> some View {
        let reference = model.reference
        let minimumSize = model.minimumSize
        let scale = CGSize(width: size.width / reference.width, height: size.height / reference.height)
        func handle(_ kind: ZoneGeometryHandle.Kind, title: Text, value: Text, edit: @escaping (CGSize) -> ZoneEdit) -> some View {
            ZoneGeometryHandle(kind: kind, space: canvasSpace, edge: edge, title: title, value: value, scale: scale, model: $model, apply: apply, edit: edit)
        }
        return Group {
            switch (size.isPositiveFinite ? model.mode : nil, selected.first) {
            case (.grid(let grid), _):
                ForEach(LayoutAxis.allCases, id: \.self) { axis in
                    ForEach(grid.dividers(along: axis), id: \.index) { divider in
                        let unit = axis.point(divider.position, cross: divider.crossPosition)
                        let title = axis == .horizontal ? Text("Column divider \(divider.index + 1)", bundle: .module) : Text("Row divider \(divider.index + 1)", bundle: .module)
                        handle(.divider(axis), title: title, value: Text(divider.position, format: .percent.precision(.fractionLength(1)))) { translation in
                            let delta = translation[keyPath: axis.length] / reference.size[keyPath: axis.length]
                            return .moveDivider(divider.index, along: axis, to: divider.position + delta)
                        }.position(x: unit.x * size.width, y: unit.y * size.height)
                    }
                }
            case (.canvas(let canvas), let zone?) where selected.count == 1 && canvas.zones.indices.contains(zone):
                let frame = canvas.fitting(canvas.zones[zone], minimumSize: minimumSize)
                handle(
                    .move, title: Text("Move zone \(zone + 1)", bundle: .module),
                    value: Text("\(frame.minX, format: .number.precision(.fractionLength(0))) from left, \(frame.minY, format: .number.precision(.fractionLength(0))) from top", bundle: .module)
                ) { translation in .reshape(zone, to: frame.offsetBy(dx: translation.width, dy: translation.height)) }.position(x: frame.midX * scale.width, y: frame.midY * scale.height)
                ForEach(Self.resizedEdges, id: \.self) { edges in
                    let sides = edges.map { edge in String(localized: edge.edgeTitle) }.formatted(.list(type: .and, width: .narrow))
                    handle(
                        .resize(edges), title: Text("Resize zone \(zone + 1) at \(sides)", bundle: .module),
                        value: Text("\(frame.width, format: .number.precision(.fractionLength(0))) wide, \(frame.height, format: .number.precision(.fractionLength(0))) high", bundle: .module)
                    ) { translation in
                        let action = WindowAction.resize(edges: Set(edges), delta: CGVector(dx: translation.width, dy: translation.height))
                        return .reshape(zone, to: WindowPlacement(action, in: reference, current: frame, minimumSize: minimumSize)?.frame ?? frame)
                    }.position(
                        edges.reduce(CGPoint(x: frame.midX, y: frame.midY)) { point, edge in point.moved(to: edge, of: frame) }.applying(CGAffineTransform(scaleX: scale.width, y: scale.height)))
                }
            case (.canvas, _), (nil, _): EmptyView()
            }
        }
    }

    private static let resizedEdges = [[Direction.up], [.down], [.left], [.right], [.up, .left], [.up, .right], [.down, .left], [.down, .right]]

    private func zoneTile(_ zone: Int, size: CGSize, merging merge: [ZoneEdit]) -> some View {
        let toggle = ZoneEdit.toggle(zone)
        let edits = model.actions(for: zone, along: axis) + merge
        let primary = edits.first ?? toggle
        let title = Text("Zone \(zone + 1)", bundle: .module)
        let colors = theme.colors
        let (halo, fill, border, borderWidth, trait) =
            model.selection.contains(zone)
            ? (
                colors.accent, colors[.selected], colors.accent, model.metrics.selectedBorderWidthMultiplier.clamped(fallback: ZoneEditorMetrics().selectedBorderWidthMultiplier),
                AccessibilityTraits.isSelected
            ) : (colors.borderSubtle, colors.surface, colors.border, 1, [])
        let tile = theme.surfaceShape(.control)
        let pattern = StrokeStyle(lineWidth: pixelLength, dash: [theme.spacing.xs, theme.spacing.xs])
        let text = ViewThatFits {
            VStack(spacing: theme.spacing.xxs) {
                title.textRole(.headline).monospacedDigit()
                Text(primary.traits.title).font(theme.typography.caption2).foregroundStyle(.secondary)
            }
            title.font(theme.typography.caption.monospacedDigit()).lineLimit(1)
        }
        let sensitivity = GeometryReader { proxy in
            let scale = CGSize(width: proxy.size.width / max(size.width, 1), height: proxy.size.height / max(size.height, 1))
            let horizontal = min(max(model.sensitivityRadius.width, 0) * scale.width, proxy.size.width / 2)
            let vertical = min(max(model.sensitivityRadius.height, 0) * scale.height, proxy.size.height / 2)
            tile.stroke(halo, style: pattern).padding(.horizontal, pixelLength / 2 - horizontal).padding(.vertical, pixelLength / 2 - vertical)
        }.allowsHitTesting(false)
        let label = text.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).clipped().background(fill, in: tile).hairlineBorder(border, in: tile, widthMultiplier: borderWidth)
            .background { sensitivity }
        let control = label.contentShape([.interaction, .focusEffect], tile).onTapGesture { apply(toggle) }.simultaneousGesture(TapGesture(count: 2).onEnded { apply(primary) }).accessibilityElement(
            children: .ignore
        ).accessibilityAddTraits(.isButton).focusable(interactions: .activate)
        let keyed = control.onFieldKey(KeyEquivalent.arrows.union([.space, .return, .delete, .deleteForward, .backspace])) { press in
            let distance = model.metrics.nudge(accelerated: press.modifiers.contains(.shift))
            let edit: ZoneEdit? =
                switch (press.key, press.phase) {
                case (.space, .down), (.return, .down): toggle
                case (.delete, .down), (.deleteForward, .down), (.backspace, .down): model.removal(of: zone)
                case (_, _): Direction.allCases.first { direction in direction.editor.key == press.key }.flatMap { direction in model.moving(zone, toward: direction, by: distance) }
                }
            return press.modifiers.isDisjoint(with: [.command, .control, .option]) && apply(edit)
        }
        let accessible = keyed.accessibilityLabel(title).accessibilityAddTraits(trait).accessibilityAction(.default) { apply(toggle) }.accessibilityActions { actions(edits) }
        return accessible.contextMenu { actions(edits + [toggle]) }
    }

    private func actions(_ edits: [ZoneEdit]) -> some View {
        ForEach(edits, id: \.self) { edit in
            let traits = edit.traits
            Button(traits.title, role: traits.role) { apply(edit) }
        }
    }

    // --- [EDITING]

    private func slider(_ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale) -> some View {
        ValueSlider(title, selection: .value(value), scale: scale, unit: Text("pt", bundle: .module)).undoable(title, on: undoTarget)
    }

    private func editing<Value: Equatable & Sendable>(_ source: Binding<Value>, named title: LocalizedStringResource) -> Binding<Value> {
        Binding(
            get: { source.wrappedValue },
            set: { next, transaction in
                let previous = source.wrappedValue
                source.transaction(transaction).commit(next)
                undoManager?.register(previous, over: source.wrappedValue, in: source, named: title, on: undoTarget)
            })
    }

    @discardableResult private func apply(_ edit: ZoneEdit?, from draft: ZoneEditorModel? = nil, final: Bool = true) -> Bool {
        let origin = draft ?? model
        let next = edit.map(origin.applying) ?? origin
        $model.commit(next)
        undoManager?.register(origin, over: final && edit != nil && origin.layout != next.layout ? next : origin, in: $model, named: edit?.traits.title, on: undoTarget)
        return origin != next
    }
}

private struct ZoneGeometryHandle: View {
    enum Kind {
        case divider(LayoutAxis)
        case move
        case resize([Direction])

        func traits(isDragging: Bool) -> (symbol: String, cursor: PointerStyle, axisLock: Drag.AxisLock, directions: [Direction]) {
            switch self {
            case .divider(.horizontal): ("arrow.left.and.right", .columnResize, .horizontal, [.left, .right])
            case .divider(.vertical): ("arrow.up.and.down", .rowResize, .vertical, [.up, .down])
            case .move: ("arrow.up.and.down.and.arrow.left.and.right", isDragging ? .grabActive : .grabIdle, .free, Direction.allCases)
            case .resize([.up]): ("arrow.up", .frameResize(position: .top), .vertical, [.up, .down])
            case .resize([.down]): ("arrow.down", .frameResize(position: .bottom), .vertical, [.up, .down])
            case .resize([.left]): ("arrow.left", .frameResize(position: .leading), .horizontal, [.left, .right])
            case .resize([.right]): ("arrow.right", .frameResize(position: .trailing), .horizontal, [.left, .right])
            case .resize([.up, .left]): ("arrow.up.left", .frameResize(position: .topLeading), .free, Direction.allCases)
            case .resize([.up, .right]): ("arrow.up.right", .frameResize(position: .topTrailing), .free, Direction.allCases)
            case .resize([.down, .left]): ("arrow.down.left", .frameResize(position: .bottomLeading), .free, Direction.allCases)
            case .resize: ("arrow.down.right", .frameResize(position: .bottomTrailing), .free, Direction.allCases)
            }
        }
    }

    @Environment(\.theme) private var theme
    @FocusState private var focused: Bool
    @State private var started: (origin: ZoneEditorModel, latest: ZoneEditorModel, scale: CGSize, edit: (CGSize) -> ZoneEdit)?

    let kind: Kind
    let space: Namespace.ID
    let edge: CGFloat
    let title: Text
    let value: Text
    let scale: CGSize
    @Binding var model: ZoneEditorModel
    let apply: (ZoneEdit?, ZoneEditorModel?, Bool) -> Bool
    let edit: (CGSize) -> ZoneEdit

    var body: some View {
        let traits = kind.traits(isDragging: started != nil)
        ZStack { Image(systemName: traits.symbol).accessibilityHidden(true) }.font(theme.typography.caption.weight(.semibold)).frame(width: edge, height: edge).surface(.control(), in: Circle())
            .contentShape(Circle()).pointerStyle(traits.cursor).pointerDrag(
                .init(axisLock: traits.axisLock), coordinateSpace: .named(space),
                shouldBegin: { _ in
                    started = (model, model, scale, edit)
                    return true
                }, onTransition: drag
            ).focusable(interactions: .edit).focused($focused).focusEffectDisabled().focusVisibleRing(isFocused: focused, in: Circle()).onFieldKey(Set(traits.directions.map(\.editor.key))) { press in
                press.modifiers.isDisjoint(with: [.command, .control, .option])
                    && traits.directions.first { direction in direction.editor.key == press.key }.map { direction in nudge(direction, accelerated: press.modifiers.contains(.shift)) } == true
            }.accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value).accessibilityActions {
                ForEach(traits.directions, id: \.self) { direction in Button(direction.editor.title) { nudge(direction) } }
            }
    }

    private func drag(_ transition: Drag.Transition) {
        switch started {
        case let held? where held.latest == model:
            let delta = transition.phase == .cancelled ? CGSize.zero : transition.sample?.translation ?? .zero
            let distance = CGSize(width: delta.width / held.scale.width, height: delta.height / held.scale.height)
            _ = apply(delta == .zero ? nil : held.edit(distance), held.origin, transition.phase == .ended)
            started = transition.phase == .active || transition.phase == .pending ? (held.origin, model, held.scale, held.edit) : nil
        case .some, nil: started = nil
        }
    }

    @discardableResult private func nudge(_ direction: Direction, accelerated: Bool = false) -> Bool {
        let shift = direction.displacement(model.metrics.nudge(accelerated: accelerated))
        return shift != .zero && apply(edit(CGSize(width: shift.dx, height: shift.dy)), nil, true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint {
    fileprivate func moved(to edge: Direction, of frame: CGRect) -> CGPoint {
        switch edge {
        case .left: CGPoint(x: frame.minX, y: y)
        case .right: CGPoint(x: frame.maxX, y: y)
        case .up: CGPoint(x: x, y: frame.minY)
        case .down: CGPoint(x: x, y: frame.maxY)
        }
    }
}

extension UndoManager {
    @MainActor fileprivate func register<Value: Equatable & Sendable>(_ previous: Value, over next: Value, in source: Binding<Value>, named title: LocalizedStringResource?, on target: NSObject) {
        switch title {
        case let title? where previous != next: registerUndo(to: previous, in: source, named: title, on: target)
        case .some, nil: return
        }
    }
}

extension ZoneEditorMetrics { fileprivate func nudge(accelerated: Bool) -> CGFloat { (accelerated ? acceleratedNudgeDistance : nudgeDistance).clamped(fallback: 0) } }

extension ZoneEdit {
    fileprivate var traits: (title: LocalizedStringResource, role: ButtonRole?) {
        switch self {
        case .split(_, along: .horizontal, _): (LocalizedStringResource("Split into Columns", bundle: .module), nil)
        case .split(_, along: .vertical, _): (LocalizedStringResource("Split into Rows", bundle: .module), nil)
        case .merge: (LocalizedStringResource("Merge Selected", bundle: .module), nil)
        case .moveDivider: (LocalizedStringResource("Move Divider", bundle: .module), nil)
        case .add: (LocalizedStringResource("Add Zone", bundle: .module), nil)
        case .reshape: (LocalizedStringResource("Resize Zone", bundle: .module), nil)
        case .duplicate: (LocalizedStringResource("Duplicate", bundle: .module), nil)
        case .remove: (LocalizedStringResource("Remove", bundle: .module), .destructive)
        case .toggle: (LocalizedStringResource("Toggle Selection", bundle: .module), nil)
        case .convert(to: .grid): (LocalizedStringResource("Grid", bundle: .module), nil)
        case .convert(to: .canvas): (LocalizedStringResource("Canvas", bundle: .module), nil)
        case .resetGrid: (LocalizedStringResource("Reset as Grid", bundle: .module), .destructive)
        }
    }
}

extension OverlappingZonesAlgorithm {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .smallest: LocalizedStringResource("Smallest", bundle: .module)
        case .largest: LocalizedStringResource("Largest", bundle: .module)
        case .positional: LocalizedStringResource("Positional", bundle: .module)
        case .closestCenter: LocalizedStringResource("Closest Center", bundle: .module)
        }
    }
}

extension Direction {
    fileprivate var editor: (key: KeyEquivalent, title: LocalizedStringResource) {
        switch self {
        case .left: (.leftArrow, LocalizedStringResource("Adjust Left", bundle: .module))
        case .right: (.rightArrow, LocalizedStringResource("Adjust Right", bundle: .module))
        case .up: (.upArrow, LocalizedStringResource("Adjust Up", bundle: .module))
        case .down: (.downArrow, LocalizedStringResource("Adjust Down", bundle: .module))
        }
    }
}
