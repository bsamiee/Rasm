internal import Algorithms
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
    @State private var held: ZoneEditorModel?

    @Namespace private var canvasSpace

    init(model: Binding<ZoneEditorModel>) { _model = model }

    // --- [CONTENT]

    var body: some View {
        let metrics = model.metrics
        let reference = CGRect(origin: .zero, size: model.referenceSize)
        let zones = model.layout.resolved(in: reference).rects.indexed().filter { _, frame in frame.isFiniteNonEmpty }
        let merge = [ZoneEdit.merge(model.selection)].filter(model.offers)
        let outline = theme.surfaceShape(.panel)
        let gridReset = model.gridReset
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            TextField(LocalizedStringResource("Layout Name", bundle: .module), text: $model.name).textFieldStyle(.bordered)
            HStack(spacing: theme.spacing.item) {
                Picker(LocalizedStringResource("Mode", bundle: .module), selection: Binding(get: { model.mode.kind }, set: { apply(.convert(to: $0)) })) {
                    ForEach(ZoneEditorMode.Kind.allCases, id: \.self) { kind in
                        let edit = ZoneEdit.convert(to: kind)
                        Text(edit.traits.title).tag(kind).disabled(kind == .grid && gridReset != nil)
                    }
                }.pickerStyle(.segmented)
                switch model.mode {
                case .grid: EmptyView()
                case .canvas:
                    actions([ZoneEdit.add(reference.insetBy(dx: reference.width / 4, dy: reference.height / 4)), gridReset].compactMap(\.self))
                    Menu(LocalizedStringResource("Select Zone", bundle: .module)) {
                        ForEach(zones.map(\.index), id: \.self) { zone in Button(LocalizedStringResource("Zone \(zone + 1)", bundle: .module)) { model.selection = [zone] } }
                    }.disabled(zones.isEmpty)
                }
                let selected = model.selection.sorted()
                let groups = selected.map { zone in (zone: zone, edits: zoneActions(zone)) }.filter { group in !group.edits.isEmpty }
                Menu(LocalizedStringResource("Zone Actions", bundle: .module)) {
                    actions(merge)
                    ForEach(groups, id: \.zone) { group in
                        Section {
                            actions(group.edits)
                        } header: {
                            Text("Zone \(group.zone + 1)", bundle: .module)
                        }
                    }
                }.disabled(merge.isEmpty && groups.isEmpty)
            }
            HUDCanvasLayout(referenceSize: reference.size, minimumTileEdge: theme.spacing.xl) {
                ForEach(zones, id: \.index) { zone, frame in
                    zoneTile(zone, size: frame.size, merging: merge).environment(\.layoutDirection, layoutDirection).layoutValue(key: HUDTileFrame.self, value: frame.normalized(in: reference))
                }
            }.clipShape(outline).background(theme.colors.panel, in: outline).hairlineBorder(theme.colors.border, in: outline).overlay {
                GeometryReader { proxy in geometryControls(size: proxy.size, reference: reference) }
            }.coordinateSpace(.named(canvasSpace)).environment(\.layoutDirection, .leftToRight)
            Grid(alignment: .leading, horizontalSpacing: theme.spacing.item, verticalSpacing: theme.spacing.item) {
                GridRow {
                    Toggle(LocalizedStringResource("Show Spacing", bundle: .module), isOn: $model.showSpacing)
                    ValueSlider(
                        LocalizedStringResource("Spacing", bundle: .module), value: $model.spacing, scale: NumericScale(in: metrics.spacingRange, step: metrics.spacingStep),
                        unit: Text("pt", bundle: .module))
                }
                GridRow {
                    Picker(LocalizedStringResource("Overlap", bundle: .module), selection: $model.overlappingAlgorithm) {
                        ForEach(OverlappingZonesAlgorithm.allCases, id: \.self) { algorithm in Text(algorithm.title).tag(algorithm) }
                    }
                    ValueSlider(
                        LocalizedStringResource("Sensitivity", bundle: .module), value: $model.sensitivityRadius, scale: NumericScale(in: metrics.sensitivityRange, step: metrics.sensitivityStep),
                        unit: Text("pt", bundle: .module))
                }
                GridRow {
                    Picker(LocalizedStringResource("Hotkey", bundle: .module), selection: $model.quickHotkey) {
                        Text("None", bundle: .module).tag(Int?.none)
                        ForEach(0...9, id: \.self) { digit in Text(verbatim: "\(digit)").tag(Int?.some(digit)) }
                    }
                }
            }
        }.padding(theme.spacing.contentPadding).onModifierKeysChanged(mask: .shift) { _, keys in axis = keys.contains(.shift) ? .vertical : .horizontal }.onDisappear {
            undoManager?.removeAllActions(withTarget: undoTarget)
        }
    }

    @ContentBuilder private func geometryControls(size: CGSize, reference: CGRect) -> some View {
        let minimumSize = model.metrics.minimumZoneSize
        let origin = model
        let restore = { model = model == held ? origin : model }
        switch (model.mode, size.isPositiveFinite, model.selection.first) {
        case (.grid(let grid), true, _):
            ForEach([LayoutAxis.horizontal, .vertical], id: \.self) { axis in
                ForEach(grid.dividers(along: axis), id: \.index) { divider in
                    let (unit, title): (CGPoint, Text) =
                        axis == .horizontal
                        ? (CGPoint(x: divider.position, y: divider.crossPosition), Text("Column divider \(divider.index + 1)", bundle: .module))
                        : (CGPoint(x: divider.crossPosition, y: divider.position), Text("Row divider \(divider.index + 1)", bundle: .module))
                    ZoneGeometryHandle(kind: .divider(axis), space: canvasSpace, title: title, value: Text(divider.position, format: .percent.precision(.fractionLength(1))), restore: restore) {
                        translation, isFinal in
                        let delta = translation[keyPath: axis.length] / size[keyPath: axis.length]
                        apply(.moveDivider(divider.index, along: axis, to: divider.position + delta), undoingTo: isFinal ? origin : nil)
                    }.position(x: unit.x * size.width, y: unit.y * size.height)
                }
            }
        case (.canvas(let canvas), true, let zone?) where model.selection.count == 1 && canvas.zones.indices.contains(zone):
            let frame = canvas.fitting(canvas.zones[zone], minimumSize: minimumSize)
            let scale = CGSize(width: size.width / reference.width, height: size.height / reference.height)
            ZoneGeometryHandle(
                kind: .move, space: canvasSpace, title: Text("Move zone \(zone + 1)", bundle: .module),
                value: Text("\(frame.minX, format: .number.precision(.fractionLength(0))) from left, \(frame.minY, format: .number.precision(.fractionLength(0))) from top", bundle: .module),
                restore: restore
            ) { translation, isFinal in apply(.reshape(zone, to: frame.offsetBy(dx: translation.width / scale.width, dy: translation.height / scale.height)), undoingTo: isFinal ? origin : nil) }
            .position(x: frame.midX * scale.width, y: frame.midY * scale.height)
            ZoneGeometryHandle(
                kind: .resize, space: canvasSpace, title: Text("Resize zone \(zone + 1)", bundle: .module),
                value: Text("\(frame.width, format: .number.precision(.fractionLength(0))) wide, \(frame.height, format: .number.precision(.fractionLength(0))) high", bundle: .module),
                restore: restore
            ) { translation, isFinal in
                let width = min(max(minimumSize.width, frame.width + translation.width / scale.width), reference.maxX - frame.minX)
                let height = min(max(minimumSize.height, frame.height + translation.height / scale.height), reference.maxY - frame.minY)
                apply(.reshape(zone, to: CGRect(origin: frame.origin, size: CGSize(width: width, height: height))), undoingTo: isFinal ? origin : nil)
            }.position(x: frame.maxX * scale.width, y: frame.maxY * scale.height)
        case (.canvas, _, _), (_, false, _): EmptyView()
        }
    }

    private func zoneTile(_ zone: Int, size: CGSize, merging merge: [ZoneEdit]) -> some View {
        let toggle = ZoneEdit.toggle(zone)
        let edits = zoneActions(zone) + merge
        let primary = edits.first ?? toggle
        let title = Text("Zone \(zone + 1)", bundle: .module)
        let colors = theme.colors
        let (halo, fill, border, borderWidth, trait) =
            model.selection.contains(zone)
            ? (colors.accent, colors[.selected], colors.accent, model.metrics.selectedBorderWidthMultiplier, AccessibilityTraits.isSelected)
            : (colors.borderSubtle, colors.surface, colors.border, 1, [])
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
            let extent = min(proxy.size.width, proxy.size.height)
            let scale = min(proxy.size.width / max(size.width, 1), proxy.size.height / max(size.height, 1))
            let reach = min(max(model.sensitivityRadius, 0) * scale, extent / 2)
            tile.stroke(halo, style: pattern).padding(pixelLength / 2 - reach)
        }.allowsHitTesting(false)
        let label = text.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).clipped().background(fill, in: tile).hairlineBorder(border, in: tile, widthMultiplier: borderWidth)
            .background { sensitivity }
        let control = label.contentShape([.interaction, .focusEffect], tile).onTapGesture { apply(toggle) }.simultaneousGesture(TapGesture(count: 2).onEnded { apply(primary) }).accessibilityElement(
            children: .ignore
        ).accessibilityAddTraits(.isButton).focusable(interactions: .activate)
        let keyed = control.onKeyPress(phases: [.down, .repeat]) { press in
            let distance = press.modifiers.contains(.shift) ? model.metrics.acceleratedNudgeDistance : model.metrics.nudgeDistance
            let edit: ZoneEdit? =
                switch press.key {
                case .space where press.phase == .down, .return where press.phase == .down: toggle
                case .delete, .deleteForward: model.removal(of: zone)
                default: Direction.allCases.first { direction in direction.editorKey == press.key }.flatMap { direction in model.moving(zone, toward: direction, by: distance) }
                }
            switch (press.modifiers.isDisjoint(with: [.command, .control, .option]), edit) {
            case (true, let edit?) where model.offers(edit):
                apply(edit)
                return .handled
            default: return .ignored
            }
        }
        let accessible = keyed.accessibilityLabel(title).accessibilityAddTraits(trait).accessibilityAction(.default) { apply(toggle) }.accessibilityActions { actions(edits) }
        return accessible.contextMenu { actions(edits + [toggle]) }
    }

    private func actions(_ edits: [ZoneEdit]) -> some View {
        ForEach(edits, id: \.self) { edit in
            Button(role: edit.traits.role) {
                apply(edit)
            } label: {
                Text(edit.traits.title)
            }
        }
    }

    // --- [EDITING]

    private func zoneActions(_ zone: Int) -> [ZoneEdit] { [.split(zone, along: axis), .split(zone, along: axis.opposite), .duplicate(zone), .remove([zone])].filter(model.offers) }

    private func apply(_ edit: ZoneEdit, undoingTo origin: ZoneEditorModel?) {
        let next = model.applying(edit)
        (model, held) = (next, origin == nil ? next : nil)
        switch origin {
        case let origin? where origin.layout != next.layout: undoManager?.registerUndo(of: $model, from: origin, to: next, named: edit.traits.title, on: undoTarget)
        case .some, nil: ()
        }
    }

    private func apply(_ edit: ZoneEdit) { apply(edit, undoingTo: model) }
}

private struct ZoneGeometryHandle: View {
    enum Kind {
        case divider(LayoutAxis)
        case move
        case resize

        func traits(isDragging: Bool) -> (symbol: String, cursor: PointerStyle, axisLock: Drag.AxisLock, directions: [Direction]) {
            switch self {
            case .divider(.horizontal): ("arrow.left.and.right", .columnResize, .horizontal, [.left, .right])
            case .divider(.vertical): ("arrow.up.and.down", .rowResize, .vertical, [.up, .down])
            case .move: ("arrow.up.and.down.and.arrow.left.and.right", isDragging ? .grabActive : .grabIdle, .free, Direction.allCases)
            case .resize: ("arrow.up.left.and.arrow.down.right", .frameResize(position: .bottomTrailing), .free, Direction.allCases)
            }
        }
    }

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength

    @FocusState private var focused: Bool
    @State private var started: (adjust: (CGSize, _ isFinal: Bool) -> Void, restore: () -> Void)?

    let kind: Kind
    let space: Namespace.ID
    let title: Text
    let value: Text
    let restore: () -> Void
    let adjust: (CGSize, _ isFinal: Bool) -> Void

    var body: some View {
        let traits = kind.traits(isDragging: started != nil)
        let edge = theme.spacing.xl
        ZStack { Image(systemName: traits.symbol).accessibilityHidden(true) }.font(theme.typography.caption.weight(.semibold)).frame(width: edge, height: edge).surface(.control(), in: Circle())
            .contentShape(Circle()).pointerStyle(traits.cursor).pointerDrag(.init(axisLock: traits.axisLock), coordinateSpace: .named(space)) { transition in
                let edit = started ?? (adjust, restore)
                started = transition.phase == .active ? edit : nil
                switch (transition.phase, transition.sample?.translation ?? .zero) {
                case (.active, .zero), (.idle, _), (.pending, _): ()
                case (.active, let translation): edit.adjust(translation, false)
                case (.ended, .zero), (.cancelled, _): edit.restore()
                case (.ended, let translation): edit.adjust(translation, true)
                }
            }.focusable(interactions: .edit).focused($focused).focusEffectDisabled().focusVisibleRing(isFocused: focused, in: Circle()).onKeyPress(keys: Set(traits.directions.map(\.editorKey))) {
                press in
                switch (traits.directions.first { direction in direction.editorKey == press.key }, press.modifiers.isDisjoint(with: [.command, .control, .option])) {
                case (let direction?, true):
                    nudge(direction, step: press.modifiers.contains(.shift) ? theme.spacing.sm : pixelLength)
                    return .handled
                default: return .ignored
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value).accessibilityActions {
                ForEach(traits.directions, id: \.self) { direction in Button(direction.editorTitle) { nudge(direction, step: theme.spacing.xs) } }
            }
    }

    private func nudge(_ direction: Direction, step: CGFloat) {
        let shift = direction.displacement(step)
        adjust(CGSize(width: shift.dx, height: shift.dy), true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UndoManager {
    @MainActor func registerUndo<Value: Sendable>(of value: Binding<Value>, from previous: Value, to next: Value, named name: LocalizedStringResource, on target: NSObject) {
        registerUndo(withTarget: target) { [weak self] target in
            value.wrappedValue = previous
            self?.registerUndo(of: value, from: next, to: previous, named: name, on: target)
        }
        setActionName(name)
    }
}

extension ZoneEdit {
    fileprivate var traits: (title: LocalizedStringResource, role: ButtonRole?) {
        switch self {
        case .split(_, along: .horizontal): (LocalizedStringResource("Split into Columns", bundle: .module), nil)
        case .split(_, along: .vertical): (LocalizedStringResource("Split into Rows", bundle: .module), nil)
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
    fileprivate var editorKey: KeyEquivalent {
        switch self {
        case .left: .leftArrow
        case .right: .rightArrow
        case .up: .upArrow
        case .down: .downArrow
        }
    }

    fileprivate var editorTitle: LocalizedStringResource {
        switch self {
        case .left: LocalizedStringResource("Adjust Left", bundle: .module)
        case .right: LocalizedStringResource("Adjust Right", bundle: .module)
        case .up: LocalizedStringResource("Adjust Up", bundle: .module)
        case .down: LocalizedStringResource("Adjust Down", bundle: .module)
        }
    }
}
