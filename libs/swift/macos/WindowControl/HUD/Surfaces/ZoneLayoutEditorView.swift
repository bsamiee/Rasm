internal import Algorithms
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

struct ZoneEditorMetrics: Equatable, Sendable {
    static let standard = Self()

    var duplicateOffset: CGFloat = 24
    var minimumZoneSize = CGSize(width: 48, height: 48)
    var spacingRange: ClosedRange<Double> = 0...48
    var spacingStep: Double = 2
    var sensitivityRange: ClosedRange<Double> = 0...60
    var sensitivityStep: Double = 2
    var selectedBorderWidthMultiplier: CGFloat = 2
    var maxVisibleCandidateRows = 4
    var maxVisibleArgumentRows = 3
    var argumentLineLimit: ClosedRange<Int> = 1...3
}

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
    var metrics = ZoneEditorMetrics.standard

    init(layout: ZoneLayout, referenceSize: CGSize, selection: Set<Int> = [], metrics: ZoneEditorMetrics = .standard) {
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
        (quickHotkey, overlappingAlgorithm, self.selection, self.metrics) = (layout.quickHotkey, layout.overlappingAlgorithm, selection, metrics)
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
        let offset = metrics.duplicateOffset
        let minimumSize = metrics.minimumZoneSize
        next.mode =
            switch (edit, mode) {
            case (.split(let zone, let axis), .grid(let grid)): .grid(grid.splittingCell(zone, along: axis, fraction: 0.5))
            case (.merge(let zones), .grid(let grid)): .grid(grid.mergingZones(zones))
            case (.moveDivider(let divider, let axis, let position), .grid(let grid)): .grid(grid.movingDivider(along: axis, dividerIndex: divider, normalizedPosition: position))
            case (.add(let rect), .canvas(let canvas)): canvas.holding(canvas.zones + [canvas.fitting(rect, minimumSize: minimumSize)])
            case (.reshape(let zone, let rect), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones.prefix(zone) + [canvas.fitting(rect, minimumSize: minimumSize)] + canvas.zones.dropFirst(zone + 1))
            case (.duplicate(let zone), .canvas(let canvas)) where canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones + [canvas.fitting(canvas.zones[zone].offsetBy(dx: offset, dy: offset), minimumSize: minimumSize)])
            case (.remove(let zone), .canvas(let canvas)) where canvas.zones.count > 1 && canvas.zones.indices.contains(zone):
                canvas.holding(canvas.zones.prefix(zone) + canvas.zones.dropFirst(zone + 1))
            case (.convert(to: .canvas), .grid(let grid)):
                .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: ZoneLayout(name: name, kind: .grid(grid), spacing: 0).resolvedZoneRects(in: CGRect(origin: .zero, size: referenceSize))))
            case (.convert(to: .grid), .canvas): .grid(.uniform(rows: 1, columns: 2))
            case (.split, .canvas), (.merge, .canvas), (.moveDivider, .canvas), (.add, .grid), (.reshape, _), (.duplicate, _), (.remove, _), (.toggle, _), (.convert(to: .grid), .grid),
                (.convert(to: .canvas), .canvas):
                mode
            }
        next.selection =
            switch (edit, mode) {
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
    var documentURL: URL?
}

struct DesktopCaptureEditorModel<WindowID: Hashable & Sendable>: Equatable, Sendable {
    let snapshotID: WorkspaceLayoutSnapshot.ID
    let displays: [DisplayFrame]
    var name: String
    var candidates: [DesktopCaptureCandidate<WindowID>]
    var selectedID: WindowID?
    fileprivate var launchDrafts: [WindowID: WorkspaceLaunchDraft] = [:]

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

    var hasValidLaunchTargets: Bool { candidates.lazy.filter(\.isIncluded).allSatisfy { candidate in launchDrafts[candidate.id].map { $0.target != nil } ?? true } }

    var snapshot: WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { candidate in
            let target = launchDrafts[candidate.id]?.target ?? candidate.launchTarget
            let sameTarget = target == candidate.launchTarget
            return WorkspaceAppSnapshot(
                bundleID: candidate.bundleID, displayUUID: candidate.displayFrame.uuid, normalizedFrame: DisplayFrame.normalizedRect(candidate.frame, within: candidate.displayFrame.usableBounds),
                zoneIndices: candidate.zones, launchTarget: target, windowTitle: sameTarget && !candidate.title.isEmpty ? candidate.title : nil, documentURL: sameTarget ? candidate.documentURL : nil)
        }
        return WorkspaceLayoutSnapshot(id: snapshotID, name: name, displays: displays, apps: apps)
    }
}

private struct WorkspaceLaunchDraft: Equatable, Sendable {
    enum Kind: CaseIterable, Sendable {
        case application
        case document
        case url
        case executable

        var traits: (title: LocalizedStringKey, field: LocalizedStringKey) {
            switch self {
            case .application: ("Application", "Bundle Identifier")
            case .document: ("Document", "File Path")
            case .url: ("URL", "URL")
            case .executable: ("Executable", "Executable Path")
            }
        }
    }

    struct Argument: Identifiable, Equatable, Sendable {
        let id: Int
        var value: String
    }

    var kind: Kind
    var arguments: IdentifiedArrayOf<Argument>
    private var nextArgumentID: Int
    private var values: [Kind: String]

    init(_ target: WorkspaceLaunchTarget?, defaultBundleID: String) {
        let input: (Kind, String, [String]) =
            switch target ?? .appBundle(bundleID: defaultBundleID) {
            case .appBundle(let bundleID): (.application, bundleID, [])
            case .file(let url): (.document, url.absoluteString, [])
            case .url(let url): (.url, url.absoluteString, [])
            case .executable(let url, let arguments): (.executable, url.absoluteString, arguments)
            }
        kind = input.0
        arguments = IdentifiedArray(uniqueElements: input.2.enumerated().map { offset, value in Argument(id: offset, value: value) })
        nextArgumentID = input.2.count
        values = [.application: defaultBundleID].merging([input.0: input.1]) { _, authored in authored }
    }

    var value: String {
        get { values[kind, default: ""] }
        set { values[kind] = newValue }
    }

    var target: WorkspaceLaunchTarget? {
        switch kind {
        case .application:
            let bundleID = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return bundleID.isEmpty || bundleID.contains(where: \.isWhitespace) ? nil : .appBundle(bundleID: bundleID)
        case .document: return file.map { .file(url: $0) }
        case .url:
            let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines))
            return url.flatMap { $0.scheme == nil || $0.isFileURL ? nil : .url(url: $0) }
        case .executable: return file.map { .executable(url: $0, arguments: arguments.map(\.value)) }
        }
    }

    mutating func addArgument() {
        arguments.append(Argument(id: nextArgumentID, value: ""))
        nextArgumentID += 1
    }

    private var file: URL? { value.hasPrefix("/") ? URL(filePath: value) : URL(string: value).flatMap { $0.isFileURL && $0.path(percentEncoded: false).hasPrefix("/") ? $0 : nil } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasZoneModel {
    fileprivate func holding(_ zones: some Sequence<CGRect>) -> ZoneEditorMode { .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: Array(zones))) }

    fileprivate func fitting(_ rect: CGRect, minimumSize: CGSize = ZoneEditorMetrics.standard.minimumZoneSize) -> CGRect {
        DisplayFrame.clampedRect(rect, to: CGRect(origin: .zero, size: referenceSize), minSize: minimumSize)
    }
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
            }.max { lhs, rhs in cross[lhs] < cross[rhs] }.map { lane in (index, edges[edge] / extent, (crossEdges[lane] + cross[lane] / 2) / crossExtent) }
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
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection
    @Binding var model: ZoneEditorModel
    @State private var axis = LayoutAxis.horizontal
    @Namespace private var canvasSpace

    init(model: Binding<ZoneEditorModel>) { _model = model }

    var body: some View {
        let metrics = model.metrics
        let reference = CGRect(origin: .zero, size: model.referenceSize)
        let zones = model.layout.resolvedZoneRects(in: reference)
        let outline = theme.surfaceShape(.panel)
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            TextField("Layout Name", text: $model.name).textFieldStyle(.bordered)
            HStack(spacing: theme.spacing.item) {
                Picker("Mode", selection: Binding(get: { model.mode.kind }, set: { apply(.convert(to: $0)) })) {
                    ForEach(ZoneEditorMode.Kind.allCases, id: \.self) { kind in Text(ZoneEdit.convert(to: kind).traits.title).tag(kind) }
                }.pickerStyle(.segmented)
                switch model.mode {
                case .grid: EmptyView()
                case .canvas:
                    actions([.add(reference.insetBy(dx: reference.width / 4, dy: reference.height / 4))])
                    Menu("Select Zone") { ForEach(zones.indices, id: \.self) { zone in Button("Zone \(zone + 1)") { model.selection = [zone] } } }.disabled(zones.isEmpty)
                }
                let selected = model.selection.sorted()
                let merge = [ZoneEdit.merge(model.selection)].filter(model.offers)
                let groups = selected.map { (zone: $0, edits: zoneActions($0)) }.filter { !$0.edits.isEmpty }
                Menu("Zone Actions") {
                    actions(merge)
                    ForEach(groups, id: \.zone) { group in Section("Zone \(group.zone + 1)") { actions(group.edits) } }
                }.disabled(merge.isEmpty && groups.isEmpty)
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
                    Slider(value: $model.spacing, in: metrics.spacingRange, step: metrics.spacingStep) { Text("Spacing") }
                }
                GridRow {
                    Picker("Overlap", selection: $model.overlappingAlgorithm) { ForEach(OverlappingZonesAlgorithm.allCases, id: \.self) { algorithm in Text(algorithm.title).tag(algorithm) } }
                    Slider(value: $model.sensitivityRadius, in: metrics.sensitivityRange, step: metrics.sensitivityStep) { Text("Sensitivity") }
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
        let minimumSize = model.metrics.minimumZoneSize
        switch (model.mode, size.isPositiveFinite, model.selection.first) {
        case (.grid(let grid), true, _):
            ForEach([LayoutAxis.horizontal, .vertical], id: \.self) { axis in
                ForEach(grid.dividers(along: axis), id: \.index) { divider in
                    let isAcross = axis == .horizontal
                    let unit = isAcross ? CGPoint(x: divider.position, y: divider.crossPosition) : CGPoint(x: divider.crossPosition, y: divider.position)
                    let title: Text = isAcross ? Text("Column divider \(divider.index + 1)") : Text("Row divider \(divider.index + 1)")
                    ZoneGeometryHandle(kind: .divider(axis), space: canvasSpace, title: title, value: Text(divider.position, format: .percent.precision(.fractionLength(1)))) { translation in
                        let delta = translation[keyPath: axis.lanes.length] / size[keyPath: axis.lanes.length]
                        apply(.moveDivider(divider.index, along: axis, to: divider.position + delta))
                    }.position(x: unit.x * size.width, y: unit.y * size.height)
                }
            }
        case (.canvas(let canvas), true, let zone?) where model.selection.count == 1 && canvas.zones.indices.contains(zone):
            let frame = canvas.fitting(canvas.zones[zone], minimumSize: minimumSize)
            let scale = CGSize(width: size.width / reference.width, height: size.height / reference.height)
            ZoneGeometryHandle(
                kind: .move, space: canvasSpace, title: Text("Move zone \(zone + 1)"),
                value: Text("\(frame.minX, format: .number.precision(.fractionLength(0))) from left, \(frame.minY, format: .number.precision(.fractionLength(0))) from top")
            ) { translation in apply(.reshape(zone, to: frame.offsetBy(dx: translation.width / scale.width, dy: translation.height / scale.height))) }.position(
                x: frame.midX * scale.width, y: frame.midY * scale.height)
            ZoneGeometryHandle(
                kind: .resize, space: canvasSpace, title: Text("Resize zone \(zone + 1)"),
                value: Text("\(frame.width, format: .number.precision(.fractionLength(0))) wide, \(frame.height, format: .number.precision(.fractionLength(0))) high")
            ) { translation in
                let width = min(max(minimumSize.width, frame.width + translation.width / scale.width), reference.maxX - frame.minX)
                let height = min(max(minimumSize.height, frame.height + translation.height / scale.height), reference.maxY - frame.minY)
                apply(.reshape(zone, to: CGRect(origin: frame.origin, size: CGSize(width: width, height: height))))
            }.position(x: frame.maxX * scale.width, y: frame.maxY * scale.height)
        case (.canvas, _, _), (_, false, _): EmptyView()
        }
    }

    private func zoneActions(_ zone: Int) -> [ZoneEdit] { [.split(zone, along: axis), .split(zone, along: axis.opposite), .duplicate(zone), .remove(zone)].filter(model.offers) }

    private func zoneTile(_ zone: Int, size: CGSize) -> some View {
        let toggle = ZoneEdit.toggle(zone)
        let edits = zoneActions(zone) + [.merge(model.selection)].filter(model.offers)
        let primary = edits.first ?? toggle
        let title = Text("Zone \(zone + 1)")
        let selected = model.selection.contains(zone)
        let tile = theme.surfaceShape(.control)
        let halo = selected ? theme.colors.accent : theme.colors.borderSubtle
        let pattern = StrokeStyle(lineWidth: pixelLength, dash: [theme.spacing.xs, theme.spacing.xs])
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
            tile.stroke(halo, style: pattern).padding(pixelLength / 2 - reach)
        }.allowsHitTesting(false)
        let label = text.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).clipped().background(fill, in: tile).hairlineBorder(
            selected ? theme.colors.accent : theme.colors.border, in: tile, widthMultiplier: selected ? model.metrics.selectedBorderWidthMultiplier : 1
        ).background { sensitivity }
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

        func traits(isDragging: Bool) -> (symbol: String, cursor: PointerStyle, axisLock: Drag.AxisLock, directions: [DisplayDirection]) {
            switch self {
            case .divider(.horizontal): ("arrow.left.and.right", .columnResize, .horizontal, [.left, .right])
            case .divider(.vertical): ("arrow.up.and.down", .rowResize, .vertical, [.up, .down])
            case .move: ("arrow.up.and.down.and.arrow.left.and.right", isDragging ? .grabActive : .grabIdle, .free, DisplayDirection.allCases)
            case .resize: ("arrow.up.left.and.arrow.down.right", .frameResize(position: .bottomTrailing), .free, DisplayDirection.allCases)
            }
        }
    }

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @FocusState private var focused: Bool
    @State private var started: ((CGSize) -> Void)?

    let kind: Kind
    let space: Namespace.ID
    let title: Text
    let value: Text
    let adjust: (CGSize) -> Void

    var body: some View {
        let traits = kind.traits(isDragging: started != nil)
        let edge = theme.spacing.xl
        ZStack { Image(systemName: traits.symbol).accessibilityHidden(true) }.font(theme.typography.caption.weight(.semibold)).frame(width: edge, height: edge).surface(.control(), in: Circle())
            .contentShape(Circle()).pointerStyle(traits.cursor).pointerDrag(.init(axisLock: traits.axisLock), coordinateSpace: .named(space)) { transition in
                switch transition.phase {
                case .active:
                    let perform = started ?? adjust
                    started = perform
                    switch transition.sample {
                    case let sample?: perform(sample.translation)
                    case nil: ()
                    }
                case .ended:
                    let perform = started ?? adjust
                    started = nil
                    switch transition.sample {
                    case let sample?: perform(sample.translation)
                    case nil: ()
                    }
                case .cancelled:
                    started?(.zero)
                    started = nil
                case .idle, .pending: ()
                }
            }.focusable(interactions: .edit).focused($focused).focusEffectDisabled().focusVisibleRing(isFocused: focused, in: Circle()).onKeyPress(keys: Set(traits.directions.map(\.editorKey))) {
                press in
                switch (traits.directions.first(where: { $0.editorKey == press.key }), press.modifiers.isDisjoint(with: [.command, .control, .option])) {
                case (let direction?, true):
                    nudge(direction, step: press.modifiers.contains(.shift) ? theme.spacing.sm : pixelLength)
                    return .handled
                default: return .ignored
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value).accessibilityActions {
                ForEach(traits.directions, id: \.self) { direction in Button(direction.editorTitle) { nudge(direction, step: theme.spacing.xs) } }
            }
    }

    private func nudge(_ direction: DisplayDirection, step: CGFloat) { adjust(CGSize(width: CGFloat(direction.step.dx) * step, height: CGFloat(direction.step.dy) * step)) }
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
    var metrics = ZoneEditorMetrics.standard

    var body: some View {
        let rowHeight = Typography.Role.body.defaultPointSize + theme.spacing.lg
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            TextField("Workspace Snapshot Name", text: $model.name).textFieldStyle(.bordered)
            ViewThatFits(in: .horizontal) {
                previews
                ScrollView(.horizontal) { previews }
            }
            List($model.candidates, selection: $model.selectedID) { $candidate in
                HStack {
                    Toggle(candidate.title.isEmpty ? candidate.bundleID : candidate.title, isOn: $candidate.isIncluded)
                    Spacer()
                    Text(candidate.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(candidate.zones.map { zone in String(localized: "Zone \(zone + 1)") }.formatted()).font(.caption2.monospacedDigit())
                }.tag(candidate.id)
            }.frame(minHeight: rowHeight, idealHeight: rowHeight * CGFloat(min(metrics.maxVisibleCandidateRows, max(1, model.candidates.count))))
            model.candidates.first(where: { $0.id == model.selectedID }).map { selected in
                WorkspaceLaunchTargetEditor(
                    draft: Binding {
                        model.launchDrafts[selected.id] ?? WorkspaceLaunchDraft(selected.launchTarget, defaultBundleID: selected.bundleID)
                    } set: { authored in
                        model.launchDrafts[selected.id] = authored
                    }, metrics: metrics
                ).id(selected.id)
            }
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

private struct WorkspaceLaunchTargetEditor: View {
    @Environment(\.theme) private var theme
    @Binding var draft: WorkspaceLaunchDraft
    let metrics: ZoneEditorMetrics
    @State private var isChoosingFile = false
    @State private var fileError: String?

    var body: some View {
        let traits = draft.kind.traits
        GroupBox("Launch Target") {
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                Picker("Kind", selection: $draft.kind) { ForEach(WorkspaceLaunchDraft.Kind.allCases, id: \.self) { kind in Text(kind.traits.title).tag(kind) } }
                HStack {
                    TextField(traits.field, text: $draft.value).textFieldStyle(.bordered)
                    switch draft.kind {
                    case .document, .executable: Button("Choose File…") { isChoosingFile = true }
                    case .application, .url: EmptyView()
                    }
                }
                switch draft.kind {
                case .application, .document, .url: EmptyView()
                case .executable:
                    draft.arguments.isEmpty
                        ? nil
                        : ScrollView {
                            VStack(spacing: theme.spacing.xs) {
                                ForEach(draft.arguments.enumerated(), id: \.element.id) { index, argument in
                                    HStack {
                                        let value = Binding {
                                            draft.arguments[id: argument.id]?.value ?? argument.value
                                        } set: { value in
                                            draft.arguments[id: argument.id]?.value = value
                                        }
                                        TextField("Argument \(index + 1)", text: value, axis: .vertical).textFieldStyle(.bordered).lineLimit(metrics.argumentLineLimit)
                                        Button(role: .destructive) {
                                            draft.arguments.remove(id: argument.id)
                                        } label: {
                                            Label("Remove Argument \(index + 1)", systemImage: "minus.circle")
                                        }.labelStyle(.iconOnly)
                                    }
                                }
                            }
                        }.frame(idealHeight: CGFloat(min(draft.arguments.count, metrics.maxVisibleArgumentRows)) * (Typography.Role.body.defaultPointSize + theme.spacing.lg))
                    Button("Add Argument", systemImage: "plus") { draft.addArgument() }
                }
                Group {
                    fileError.map { Text($0) }
                    draft.target == nil ? Text("Enter a valid \(Text(traits.field)) to save this launch target.") : nil
                }.font(theme.typography.caption).foregroundStyle(.secondary)
            }
        }.fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let file):
                draft.value = file.path(percentEncoded: false)
                fileError = nil
            case .failure(let error): fileError = error.localizedDescription
            }
        }.onChange(of: draft.kind) { fileError = nil }
    }
}
