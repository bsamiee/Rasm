internal import Algorithms
internal import Interface
internal import CoreGraphics
internal import Foundation
internal import SwiftUI
internal import Tagged
internal import Desktop
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

enum ZoneEditorMode: Equatable, Sendable {
    case grid(GridZoneModel)
    case canvas(CanvasZoneModel)

    enum Kind: Hashable, Sendable, CaseIterable {
        case grid
        case canvas
    }

    var kind: Kind {
        switch self {
        case .grid: .grid
        case .canvas: .canvas
        }
    }
}

enum ZoneEdit: Hashable, Sendable {
    case split(Int, along: LayoutAxis)
    case merge(Set<Int>)
    case moveDivider(Int, along: LayoutAxis, to: Double)
    case add(CGRect)
    case reshape(Int, to: CGRect)
    case duplicate(Int)
    case remove(Int)
    case toggle(Int)
    case convert(to: ZoneEditorMode.Kind)

    fileprivate var traits: (title: LocalizedStringKey, role: ButtonRole?) {
        switch self {
        case .split(_, along: .horizontal): ("Split into Columns", nil)
        case .split(_, along: .vertical): ("Split into Rows", nil)
        case .merge: ("Merge Selected", nil)
        case .moveDivider: ("Move Divider", nil)
        case .add: ("Add Zone", nil)
        case .reshape: ("Resize Zone", nil)
        case .duplicate: ("Duplicate", nil)
        case .remove: ("Remove", .destructive)
        case .toggle: ("Toggle Selection", nil)
        case .convert(to: .grid): ("Grid", nil)
        case .convert(to: .canvas): ("Canvas", nil)
        }
    }
}

struct ZoneEditorModel: Equatable, Sendable {
    let id: UUID
    let referenceSize: CGSize
    var name: String
    var mode: ZoneEditorMode
    var showSpacing: Bool
    var spacing: Double
    var sensitivityRadius: Double
    var quickHotkey: Int?
    var overlappingAlgorithm: OverlappingZonesAlgorithm
    var selection: Set<Int>

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = []) {
        let reference = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let resolved: (mode: ZoneEditorMode, referenceSize: CGSize) =
            switch layout.kind {
            case .blank: (.grid(.uniform(rows: 1, columns: 1)), reference)
            case .focus: (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolvedZoneRects(in: CGRect(origin: .zero, size: reference)))), reference)
            case .columns(let count): (.grid(.uniform(rows: 1, columns: count)), reference)
            case .rows(let count): (.grid(.uniform(rows: count, columns: 1)), reference)
            case .grid(let grid): (.grid(grid), reference)
            case .priorityGrid(let count): (.grid(.priorityGrid(count: count)), reference)
            case .canvas(let canvas) where canvas.referenceSize.isPositiveFinite: (.canvas(canvas), canvas.referenceSize)
            case .canvas(let canvas): (.canvas(CanvasZoneModel(referenceSize: reference, zones: canvas.zones)), reference)
            }
        (id, self.referenceSize, name, mode, showSpacing, spacing, sensitivityRadius) = (
            layout.id, resolved.referenceSize, layout.name, resolved.mode, layout.showSpacing, layout.spacing, layout.sensitivityRadius
        )
        (quickHotkey, overlappingAlgorithm, self.selection) = (layout.quickHotkey, layout.overlappingAlgorithm, selection)
    }

    var layout: ZoneLayout {
        let kind: ZoneLayoutKind =
            switch mode {
            case .grid(let grid): .grid(grid)
            case .canvas(let canvas): .canvas(canvas)
            }
        return ZoneLayout(
            name: name, kind: kind, id: id, sensitivityRadius: sensitivityRadius, showSpacing: showSpacing, spacing: spacing, quickHotkey: quickHotkey, overlappingAlgorithm: overlappingAlgorithm)
    }

    func applying(_ edit: ZoneEdit) -> Self {
        var next = self
        next.mode =
            switch (edit, mode) {
            case (.split(let zone, let axis), .grid(let grid)): .grid(grid.splittingCell(zone, along: axis, fraction: 0.5))
            case (.merge(let zones), .grid(let grid)): .grid(grid.mergingZones(zones))
            case (.moveDivider(let divider, let axis, let position), .grid(let grid)): .grid(grid.movingDivider(along: axis, dividerIndex: divider, normalizedPosition: position))
            case (.add(let rect), .canvas(let canvas)): canvas.holding(canvas.zones + [canvas.fitting(rect)])
            case (.reshape(let zone, let rect), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones.prefix(zone) + [canvas.fitting(rect)] + canvas.zones.dropFirst(zone + 1))
            case (.duplicate(let zone), .canvas(let canvas)) where canvas.zones.indices.contains(zone): canvas.holding(canvas.zones + [canvas.fitting(canvas.zones[zone].offsetBy(dx: 24, dy: 24))])
            case (.remove(let zone), .canvas(let canvas)) where canvas.zones.count > 1 && canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones.prefix(zone) + canvas.zones.dropFirst(zone + 1))
            case (.convert(to: .canvas), .grid(let grid)):
                .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: ZoneLayout(name: name, kind: .grid(grid), spacing: 0).resolvedZoneRects(in: CGRect(origin: .zero, size: referenceSize))))
            case (.convert(to: .grid), .canvas): .grid(.uniform(rows: 1, columns: 2))
            case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, _), (.duplicate, _), (.remove, _), (.toggle, _), (.convert(to: .grid), .grid),
                (.convert(to: .canvas), .canvas):
                mode
            }
        next.selection = switch (edit, mode) {
        case (.toggle(let zone), _): selection.symmetricDifference([zone])
        case (.merge(let zones), .grid(let grid)) where mode != next.mode: grid.selection(selection, merging: zones)
        case (.remove(let zone), .canvas) where mode != next.mode: Set(selection.subtracting([zone]).map { $0 > zone ? $0 - 1 : $0 })
        case (.convert(to: .grid), .canvas): []
        default: selection
        }
        return next
    }

    func offers(_ edit: ZoneEdit) -> Bool { applying(edit) != self }
}

struct DesktopCaptureCandidate<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    let id: WindowID
    let bundleID: String
    let title: String
    let frame: CGRect
    let displayFrame: DisplayFrame
    var launchTarget: WorkspaceLaunchTarget?
    var isIncluded = true
    var zones: [Int] = []
}

struct DesktopCaptureEditorModel<WindowID: Hashable & Sendable>: Equatable, Sendable {
    let snapshotID: WorkspaceLayoutSnapshot.ID
    let displays: [DisplayFrame]
    var name: String
    var candidates: [DesktopCaptureCandidate<WindowID>]
    var selectedID: WindowID?

    init(name: String, displays: [DisplayFrame], windows: [DesktopCaptureCandidate<WindowID>], activeLayout: ZoneLayout? = nil, snapshotID: WorkspaceLayoutSnapshot.ID = .init(UUID())) {
        (self.snapshotID, self.displays, self.name, selectedID) = (snapshotID, displays, name, windows.first?.id)
        candidates = windows.map { window in
            var matched = window
            matched.zones =
                window.zones.isEmpty
                ? activeLayout?.selectZone(at: CGPoint(x: window.frame.midX, y: window.frame.midY), in: window.displayFrame.usableBounds).map { index in [index] } ?? [] : window.zones
            return matched
        }
    }

    var snapshot: WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { candidate in
            WorkspaceAppSnapshot(
                bundleID: candidate.bundleID, displayUUID: candidate.displayFrame.uuid, normalizedFrame: DisplayFrame.normalizedRect(candidate.frame, within: candidate.displayFrame.usableBounds),
                zoneIndices: candidate.zones, launchTarget: candidate.launchTarget)
        }
        return WorkspaceLayoutSnapshot(id: snapshotID, name: name, displays: displays, apps: apps)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasZoneModel {
    fileprivate static let editorMinimum = CGSize(width: 48, height: 48)

    fileprivate func holding(_ zones: some Sequence<CGRect>) -> ZoneEditorMode { .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: Array(zones))) }

    fileprivate func fitting(_ rect: CGRect) -> CGRect { DisplayFrame.clampedRect(rect, to: CGRect(origin: .zero, size: referenceSize), minSize: Self.editorMinimum) }
}

extension GridZoneModel {
    fileprivate func selection(_ selected: Set<Int>, merging zones: Set<Int>) -> Set<Int> {
        let ids = Set(cellChildMap.joined().filter { $0 >= 0 })
        let merged = zones.intersection(ids)
        return merged.min().map { survivor in
            let order = ids.subtracting(merged.subtracting([survivor])).sorted()
            return Set(selected.compactMap { zone in order.firstIndex(of: merged.contains(zone) ? survivor : zone) })
        } ?? selected
    }

    fileprivate func dividers(along axis: LayoutAxis) -> [(index: Int, position: Double, crossPosition: Double)] {
        let (primary, cross) = axis == .horizontal ? (columnsPercents, rowsPercents) : (rowsPercents, columnsPercents)
        let edges = primary.reductions(0, +)
        let crossEdges = cross.reductions(0, +)
        let extent = edges.last ?? 0
        let crossExtent = crossEdges.last ?? 0
        return edges.indices.dropFirst().dropLast().compactMap { edge in
            let index = edge - 1
            return cross.indices.filter { lane in
                switch axis {
                case .horizontal: cellChildMap[lane][index] != cellChildMap[lane][edge]
                case .vertical: cellChildMap[index][lane] != cellChildMap[edge][lane]
                }
            }.max { cross[$0] < cross[$1] }.map { lane in
                (index, edges[edge] / extent, (crossEdges[lane] + cross[lane] / 2) / crossExtent)
            }
        }
    }
}

extension OverlappingZonesAlgorithm {
    fileprivate var title: LocalizedStringKey {
        switch self {
        case .smallest: "Smallest"
        case .largest: "Largest"
        case .positional: "Positional"
        case .closestCenter: "Closest Center"
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ZoneLayoutEditorView: View {
    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.layoutDirection) private var layoutDirection
    @Binding var model: ZoneEditorModel
    @State private var axis = LayoutAxis.horizontal
    @Namespace private var canvasSpace

    init(model: Binding<ZoneEditorModel>) { _model = model }

    var body: some View {
        let reference = CGRect(origin: .zero, size: model.referenceSize)
        let zones = model.layout.resolvedZoneRects(in: reference)
        let outline = theme.radii.concentricShape(tier: .panel)
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            TextField("Layout Name", text: $model.name).textFieldStyle(.bordered)
            HStack(spacing: theme.spacing.item) {
                Picker("Mode", selection: Binding(get: { model.mode.kind }, set: { apply(.convert(to: $0)) })) {
                    ForEach(ZoneEditorMode.Kind.allCases, id: \.self) { kind in Text(ZoneEdit.convert(to: kind).traits.title).tag(kind) }
                }.pickerStyle(.segmented)
                if case .canvas = model.mode {
                    actions([.add(reference.insetBy(dx: reference.width / 4, dy: reference.height / 4))])
                    Menu("Select Zone") {
                        ForEach(zones.indices, id: \.self) { zone in Button("Zone \(zone + 1)") { model.selection = [zone] } }
                    }.disabled(zones.isEmpty)
                }
                let edits = model.selection.sorted().flatMap { zone in zoneActions(zone) }.filter { edit in edit != .merge(model.selection) }
                Menu("Zone Actions") { actions([.merge(model.selection)].filter(model.offers) + edits) }.disabled(edits.isEmpty && !model.offers(.merge(model.selection)))
            }
            HUDCanvasLayout(referenceSize: reference.size, minimumTileEdge: theme.spacing.xl) {
                ForEach(zones.indexed(), id: \.index) { zone, frame in
                    zoneTile(zone, size: frame.size).environment(\.layoutDirection, layoutDirection).layoutValue(key: HUDTileFrame.self, value: DisplayFrame.normalizedRect(frame, within: reference))
                }
            }.clipShape(outline).background(theme.colors.panel, in: outline).hairlineBorder(theme.colors.border, in: outline).overlay {
                GeometryReader { proxy in geometryControls(size: proxy.size, reference: reference) }
            }.coordinateSpace(.named(canvasSpace)).environment(\.layoutDirection, .leftToRight)
            Grid(alignment: .leading, horizontalSpacing: theme.spacing.item, verticalSpacing: theme.spacing.item) {
                GridRow {
                    Toggle("Spacing", isOn: $model.showSpacing)
                    Slider(value: $model.spacing, in: 0...48, step: 2) { Text("Spacing") }
                }
                GridRow {
                    Picker("Overlap", selection: $model.overlappingAlgorithm) { ForEach(OverlappingZonesAlgorithm.allCases, id: \.self) { algorithm in Text(algorithm.title).tag(algorithm) } }
                    Slider(value: $model.sensitivityRadius, in: 0...60, step: 2) { Text("Sensitivity") }
                }
                GridRow {
                    Picker("Hotkey", selection: $model.quickHotkey) {
                        Text("None").tag(Int?.none)
                        ForEach(0...9, id: \.self) { digit in Text("\(digit)").tag(Int?.some(digit)) }
                    }
                }
            }
        }.padding(theme.spacing.contentPadding).onModifierKeysChanged(mask: .shift) { _, keys in axis = keys.contains(.shift) ? .vertical : .horizontal }
    }

    @ViewBuilder private func geometryControls(size: CGSize, reference: CGRect) -> some View {
        switch model.mode {
        case .grid(let grid):
            ForEach([LayoutAxis.horizontal, .vertical], id: \.self) { axis in
                ForEach(grid.dividers(along: axis), id: \.index) { divider in
                    let isAcross = axis == .horizontal
                    let unit = isAcross ? CGPoint(x: divider.position, y: divider.crossPosition) : CGPoint(x: divider.crossPosition, y: divider.position)
                    let title: Text = isAcross ? Text("Column divider \(divider.index + 1)") : Text("Row divider \(divider.index + 1)")
                    ZoneGeometryHandle(
                        kind: .divider(axis), space: canvasSpace, title: title, value: Text(divider.position, format: .percent.precision(.fractionLength(1)))
                    ) { translation in
                        let delta = translation[keyPath: axis.lanes.length] / size[keyPath: axis.lanes.length]
                        apply(.moveDivider(divider.index, along: axis, to: divider.position + delta))
                    }.position(x: unit.x * size.width, y: unit.y * size.height)
                }
            }
        case .canvas(let canvas):
            if model.selection.count == 1, let zone = model.selection.first, canvas.zones.indices.contains(zone) {
                let frame = canvas.fitting(canvas.zones[zone])
                let scale = CGSize(width: size.width / reference.width, height: size.height / reference.height)
                ZoneGeometryHandle(
                    kind: .move, space: canvasSpace, title: Text("Move zone \(zone + 1)"),
                    value: Text("\(frame.minX, format: .number.precision(.fractionLength(0))) from left, \(frame.minY, format: .number.precision(.fractionLength(0))) from top")
                ) { translation in
                    apply(.reshape(zone, to: frame.offsetBy(dx: translation.width / scale.width, dy: translation.height / scale.height)))
                }.position(x: frame.midX * scale.width, y: frame.midY * scale.height)
                ZoneGeometryHandle(
                    kind: .resize, space: canvasSpace, title: Text("Resize zone \(zone + 1)"),
                    value: Text("\(frame.width, format: .number.precision(.fractionLength(0))) wide, \(frame.height, format: .number.precision(.fractionLength(0))) high")
                ) { translation in
                    let width = min(max(CanvasZoneModel.editorMinimum.width, frame.width + translation.width / scale.width), reference.maxX - frame.minX)
                    let height = min(max(CanvasZoneModel.editorMinimum.height, frame.height + translation.height / scale.height), reference.maxY - frame.minY)
                    apply(.reshape(zone, to: CGRect(origin: frame.origin, size: CGSize(width: width, height: height))))
                }.position(x: frame.maxX * scale.width, y: frame.maxY * scale.height)
            }
        }
    }

    private func zoneActions(_ zone: Int) -> [ZoneEdit] {
        [.split(zone, along: axis), .split(zone, along: axis.opposite), .duplicate(zone), .remove(zone)].filter(model.offers)
    }

    private func zoneTile(_ zone: Int, size: CGSize) -> some View {
        let toggle = ZoneEdit.toggle(zone)
        let edits = zoneActions(zone) + [.merge(model.selection)].filter(model.offers)
        let primary = edits.first ?? toggle
        let title = Text("Zone \(zone + 1)")
        let selected = model.selection.contains(zone)
        let tile = RoundedRectangle(cornerRadius: theme.radii.control)
        let pixel = 1 / displayScale
        let halo = selected ? theme.colors.accent : theme.colors.borderSubtle
        let pattern = StrokeStyle(lineWidth: pixel, dash: [theme.spacing.xs, theme.spacing.xs])
        let outline = tile.strokeBorder(selected ? theme.colors.accent : theme.colors.border, lineWidth: selected ? pixel * 2 : pixel)
        let text = ViewThatFits {
            VStack(spacing: theme.spacing.xxs) {
                title.font(theme.typography.headline.monospacedDigit())
                Text(primary.traits.title).font(theme.typography.caption2).foregroundStyle(.secondary)
            }
            title.font(theme.typography.caption.monospacedDigit()).lineLimit(1)
        }
        let fill = selected ? theme.colors[.selected] : theme.colors.surface
        let sensitivity = GeometryReader { proxy in
            let extent = min(proxy.size.width, proxy.size.height)
            let scale = min(proxy.size.width / max(size.width, 1), proxy.size.height / max(size.height, 1))
            let reach = min(max(model.sensitivityRadius, 0) * scale, extent / 2)
            tile.strokeBorder(halo, style: pattern).padding(-reach)
        }.allowsHitTesting(false)
        let label = text.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).clipped().background(fill, in: tile).overlay { outline }.background { sensitivity }
        let control = label.contentShape([.interaction, .focusEffect], tile).onTapGesture(count: 2) { apply(primary) }.onTapGesture { apply(toggle) }.accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton).focusable(interactions: .activate)
        let keys: Set<KeyEquivalent> = [.space, .return]
        let keyed = control.onKeyPress(keys: keys, phases: .down) { _ -> KeyPress.Result in
            apply(toggle)
            return .handled
        }
        let accessible = keyed.accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : []).accessibilityAction(.default) { apply(toggle) }.accessibilityActions { actions(edits) }
        return accessible.contextMenu { actions(edits + [toggle]) }
    }

    private func apply(_ edit: ZoneEdit) { model = model.applying(edit) }

    private func actions(_ edits: [ZoneEdit]) -> some View { ForEach(edits, id: \.self) { edit in Button(edit.traits.title, role: edit.traits.role) { apply(edit) } } }
}

private struct ZoneGeometryHandle: View {
    enum Kind {
        case divider(LayoutAxis)
        case move
        case resize

        var traits: (symbol: String, cursor: PointerStyle, directions: [DisplayDirection]) {
            switch self {
            case .divider(.horizontal): ("arrow.left.and.right", .columnResize, [.left, .right])
            case .divider(.vertical): ("arrow.up.and.down", .rowResize, [.up, .down])
            case .move: ("arrow.up.and.down.and.arrow.left.and.right", .grabIdle, DisplayDirection.allCases)
            case .resize: ("arrow.up.left.and.arrow.down.right", .frameResize(position: .bottomTrailing), DisplayDirection.allCases)
            }
        }
    }

    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale
    @FocusState private var focused: Bool
    @GestureState private var isDragging = false
    @State private var started: ((CGSize) -> Void)?

    let kind: Kind
    let space: Namespace.ID
    let title: Text
    let value: Text
    let adjust: (CGSize) -> Void

    var body: some View {
        let traits = kind.traits
        let edge = theme.spacing.lg
        Image(systemName: traits.symbol).font(theme.typography.caption.weight(.semibold)).frame(width: edge, height: edge)
            .surface(.control(), in: Circle()).contentShape(Circle()).pointerStyle(isDragging && traits.symbol == Kind.move.traits.symbol ? .grabActive : traits.cursor)
            .gesture(DragGesture(coordinateSpace: .named(space)).updating($isDragging) { _, active, _ in active = true }.onChanged { sample in
                let perform = started ?? adjust
                started = perform
                perform(sample.translation)
            }.onEnded { sample in
                (started ?? adjust)(sample.translation)
                started = nil
            }).onChange(of: isDragging) { _, active in if !active { started = nil } }
            .focusable(interactions: .edit).focused($focused).onKeyPress(keys: Set(traits.directions.map(\.editorKey))) { press in
                switch traits.directions.first(where: { $0.editorKey == press.key }) {
                case let direction?:
                    nudge(direction, step: press.modifiers.contains(.shift) ? theme.spacing.sm : 1 / displayScale)
                    return .handled
                case nil: return .ignored
                }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value).accessibilityActions {
                ForEach(traits.directions, id: \.self) { direction in
                    Button(direction.editorTitle) { nudge(direction, step: theme.spacing.xs) }
                }
            }
    }

    private func nudge(_ direction: DisplayDirection, step: CGFloat) {
        adjust(CGSize(width: CGFloat(direction.step.dx) * step, height: CGFloat(direction.step.dy) * step))
    }
}

extension DisplayDirection {
    fileprivate var editorKey: KeyEquivalent {
        switch self {
        case .left: .leftArrow
        case .right: .rightArrow
        case .up: .upArrow
        case .down: .downArrow
        }
    }

    fileprivate var editorTitle: LocalizedStringKey {
        switch self {
        case .left: "Adjust Left"
        case .right: "Adjust Right"
        case .up: "Adjust Up"
        case .down: "Adjust Down"
        }
    }
}

struct DesktopCaptureEditorView<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme
    @Binding var model: DesktopCaptureEditorModel<WindowID>

    var body: some View {
        let rowHeight = Typography.Role.body.defaultPointSize + theme.spacing.lg
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            TextField("Workspace Snapshot Name", text: $model.name).textFieldStyle(.bordered)
            ViewThatFits(in: .horizontal) {
                previews
                ScrollView(.horizontal) { previews }
            }
            List($model.candidates) { $candidate in
                HStack {
                    Toggle(candidate.title, isOn: $candidate.isIncluded)
                    Spacer()
                    Text(candidate.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(candidate.zones.map { zone in String(localized: "Zone \(zone + 1)") }.formatted()).font(.caption2.monospacedDigit())
                }
            }.frame(minHeight: rowHeight, idealHeight: rowHeight * CGFloat(min(4, max(1, model.candidates.count))))
        }.padding(theme.spacing.contentPadding)
    }

    private var previews: some View {
        let included = Dictionary(grouping: model.candidates.filter(\.isIncluded), by: \.displayFrame.id)
        return HStack(spacing: theme.spacing.item) {
            ForEach(model.displays) { display in
                let windows = included[display.id, default: []].map { candidate in
                    WindowArrangementItem(id: candidate.id, title: candidate.title, frame: candidate.frame, isFocused: candidate.id == model.selectedID)
                }
                WindowArrangementPreview(displayFrame: display.usableBounds, windows: windows, selectedID: $model.selectedID)
            }
        }
    }
}
