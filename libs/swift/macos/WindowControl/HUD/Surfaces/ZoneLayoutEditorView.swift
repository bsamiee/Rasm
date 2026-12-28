internal import Algorithms
internal import Color
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ZONE_LAYOUTS]

struct ZoneLayoutEditorView: View {
    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.undoManager) private var undoManager
    @Binding var model: ZoneEditorModel
    @State private var axis = LayoutAxis.horizontal
    @Namespace private var canvasSpace

    init(model: Binding<ZoneEditorModel>) { _model = model }

    var body: some View {
        let metrics = model.metrics
        let reference = CGRect(origin: .zero, size: model.referenceSize)
        let zones = model.layout.resolvedZoneRects(in: reference)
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
                        ForEach(zones.indices, id: \.self) { zone in Button(LocalizedStringResource("Zone \(zone + 1)", bundle: .module)) { model.selection = [zone] } }
                    }.disabled(zones.isEmpty)
                }
                let selected = model.selection.sorted()
                let merge = [ZoneEdit.merge(model.selection)].filter(model.offers)
                let groups = selected.map { (zone: $0, edits: zoneActions($0)) }.filter { !$0.edits.isEmpty }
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
                ForEach(zones.indexed(), id: \.index) { zone, frame in
                    zoneTile(zone, size: frame.size).environment(\.layoutDirection, layoutDirection).layoutValue(key: HUDTileFrame.self, value: frame.normalized(in: reference))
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
        }.padding(theme.spacing.contentPadding).onModifierKeysChanged(mask: .shift) { _, keys in axis = keys.contains(.shift) ? .vertical : .horizontal }
    }

    @ContentBuilder private func geometryControls(size: CGSize, reference: CGRect) -> some View {
        let minimumSize = model.metrics.minimumZoneSize
        let origin = model
        switch (model.mode, size.isPositiveFinite, model.selection.first) {
        case (.grid(let grid), true, _):
            ForEach([LayoutAxis.horizontal, .vertical], id: \.self) { axis in
                ForEach(grid.dividers(along: axis), id: \.index) { divider in
                    let (unit, title): (CGPoint, Text) =
                        axis == .horizontal
                        ? (CGPoint(x: divider.position, y: divider.crossPosition), Text("Column divider \(divider.index + 1)", bundle: .module))
                        : (CGPoint(x: divider.crossPosition, y: divider.position), Text("Row divider \(divider.index + 1)", bundle: .module))
                    ZoneGeometryHandle(kind: .divider(axis), space: canvasSpace, title: title, value: Text(divider.position, format: .percent.precision(.fractionLength(1)))) { translation, isFinal in
                        let delta = translation[keyPath: axis.lanes.length] / size[keyPath: axis.lanes.length]
                        apply(.moveDivider(divider.index, along: axis, to: divider.position + delta), undoingTo: isFinal ? origin : nil)
                    }.position(x: unit.x * size.width, y: unit.y * size.height)
                }
            }
        case (.canvas(let canvas), true, let zone?) where model.selection.count == 1 && canvas.zones.indices.contains(zone):
            let frame = canvas.fitting(canvas.zones[zone], minimumSize: minimumSize)
            let scale = CGSize(width: size.width / reference.width, height: size.height / reference.height)
            ZoneGeometryHandle(
                kind: .move, space: canvasSpace, title: Text("Move zone \(zone + 1)", bundle: .module),
                value: Text("\(frame.minX, format: .number.precision(.fractionLength(0))) from left, \(frame.minY, format: .number.precision(.fractionLength(0))) from top", bundle: .module)
            ) { translation, isFinal in apply(.reshape(zone, to: frame.offsetBy(dx: translation.width / scale.width, dy: translation.height / scale.height)), undoingTo: isFinal ? origin : nil) }
            .position(x: frame.midX * scale.width, y: frame.midY * scale.height)
            ZoneGeometryHandle(
                kind: .resize, space: canvasSpace, title: Text("Resize zone \(zone + 1)", bundle: .module),
                value: Text("\(frame.width, format: .number.precision(.fractionLength(0))) wide, \(frame.height, format: .number.precision(.fractionLength(0))) high", bundle: .module)
            ) { translation, isFinal in
                let width = min(max(minimumSize.width, frame.width + translation.width / scale.width), reference.maxX - frame.minX)
                let height = min(max(minimumSize.height, frame.height + translation.height / scale.height), reference.maxY - frame.minY)
                apply(.reshape(zone, to: CGRect(origin: frame.origin, size: CGSize(width: width, height: height))), undoingTo: isFinal ? origin : nil)
            }.position(x: frame.maxX * scale.width, y: frame.maxY * scale.height)
        case (.canvas, _, _), (_, false, _): EmptyView()
        }
    }

    private func zoneActions(_ zone: Int) -> [ZoneEdit] { [.split(zone, along: axis), .split(zone, along: axis.opposite), .duplicate(zone), .remove([zone])].filter(model.offers) }

    private func zoneTile(_ zone: Int, size: CGSize) -> some View {
        let toggle = ZoneEdit.toggle(zone)
        let edits = zoneActions(zone) + [.merge(model.selection)].filter(model.offers)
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

    private func apply(_ edit: ZoneEdit, undoingTo origin: ZoneEditorModel?) {
        let next = model.applying(edit)
        model = next
        switch origin {
        case let origin? where origin.layout != next.layout: undoManager?.registerUndo(of: $model, from: origin, to: next, named: edit.traits.title)
        case .some, nil: ()
        }
    }

    private func apply(_ edit: ZoneEdit) { apply(edit, undoingTo: model) }

    private func actions(_ edits: [ZoneEdit]) -> some View {
        ForEach(edits, id: \.self) { edit in
            Button(role: edit.traits.role) {
                apply(edit)
            } label: {
                Text(edit.traits.title)
            }
        }
    }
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
    @State private var started: ((CGSize, _ isFinal: Bool) -> Void)?

    let kind: Kind
    let space: Namespace.ID
    let title: Text
    let value: Text
    let adjust: (CGSize, _ isFinal: Bool) -> Void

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
                    case let sample?: perform(sample.translation, false)
                    case nil: ()
                    }
                case .ended:
                    let perform = started ?? adjust
                    started = nil
                    switch transition.sample {
                    case let sample?: perform(sample.translation, true)
                    case nil: ()
                    }
                case .cancelled:
                    started?(.zero, false)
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

    private func nudge(_ direction: Direction, step: CGFloat) { adjust(CGSize(width: CGFloat(direction.step.dx) * step, height: CGFloat(direction.step.dy) * step), true) }
}

// --- [DESKTOP_CAPTURE]

struct DesktopCaptureCandidate<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    let id: WindowID
    let bundleID: String
    let title: String
    let frame: CGRect
    let display: Display
    var launchTarget: WorkspaceLaunchTarget?
    var isIncluded = true
    var zones: [Int] = []
    var documentURL: URL?
}

struct DesktopCaptureEditorModel<WindowID: Hashable & Sendable>: Equatable, Sendable {
    let snapshotID: WorkspaceLayoutSnapshot.ID
    let displays: [Display]
    var name: String
    var candidates: [DesktopCaptureCandidate<WindowID>]
    var selectedID: WindowID?
    fileprivate var launchDrafts: [WindowID: WorkspaceLaunchDraft] = [:]

    init(name: String, displays: [Display], windows: [DesktopCaptureCandidate<WindowID>], activeLayout: ZoneLayout? = nil, snapshotID: WorkspaceLayoutSnapshot.ID = .init(UUID())) {
        (self.snapshotID, self.displays, self.name, selectedID) = (snapshotID, displays, name, windows.first?.id)
        candidates = windows.map { window in
            var matched = window
            matched.zones =
                window.zones.isEmpty ? activeLayout?.selectZone(at: CGPoint(x: window.frame.midX, y: window.frame.midY), in: window.display.usableBounds).map { index in [index] } ?? [] : window.zones
            return matched
        }
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && candidates.lazy.filter(\.isIncluded).allSatisfy { candidate in launchDrafts[candidate.id].map { $0.target != nil } ?? true }
    }

    var snapshot: WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { candidate in
            let target = launchDrafts[candidate.id]?.target ?? candidate.launchTarget
            let sameTarget = target == candidate.launchTarget
            return WorkspaceAppSnapshot(
                bundleID: candidate.bundleID, displayUUID: candidate.display.uuid, normalizedFrame: candidate.frame.normalized(in: candidate.display.usableBounds), zoneIndices: candidate.zones,
                launchTarget: target, windowTitle: sameTarget && !candidate.title.isEmpty ? candidate.title : nil, documentURL: sameTarget ? candidate.documentURL : nil)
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

        var traits: (title: LocalizedStringResource, field: LocalizedStringResource) {
            switch self {
            case .application: (LocalizedStringResource("Application", bundle: .module), LocalizedStringResource("Bundle Identifier", bundle: .module))
            case .document: (LocalizedStringResource("Document", bundle: .module), LocalizedStringResource("File Path", bundle: .module))
            case .url: (LocalizedStringResource("URL", bundle: .module), LocalizedStringResource("URL", bundle: .module))
            case .executable: (LocalizedStringResource("Executable", bundle: .module), LocalizedStringResource("Executable Path", bundle: .module))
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

    private var file: URL? { value.hasPrefix("/") ? URL(filePath: value) : URL(string: value).flatMap { $0.isFileURL && $0.path(percentEncoded: false).hasPrefix("/") ? $0 : nil } }

    mutating func addArgument() {
        arguments.append(Argument(id: nextArgumentID, value: ""))
        nextArgumentID += 1
    }
}

struct DesktopCaptureEditorView<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme
    @Binding var model: DesktopCaptureEditorModel<WindowID>
    var metrics = ZoneEditorMetrics.standard

    var body: some View {
        let rowHeight = Typography.Role.body.defaultPointSize + theme.spacing.lg
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            TextField(LocalizedStringResource("Workspace Snapshot Name", bundle: .module), text: $model.name).textFieldStyle(.bordered)
            ViewThatFits(in: .horizontal) {
                previews
                ScrollView(.horizontal) { previews }
            }
            List($model.candidates, selection: $model.selectedID) { $candidate in
                HStack {
                    Toggle(candidate.title.isEmpty ? candidate.bundleID : candidate.title, isOn: $candidate.isIncluded)
                    Spacer()
                    Text(candidate.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(candidate.zones.map { zone in String(localized: "Zone \(zone + 1)", bundle: .module) }.formatted()).font(.caption2.monospacedDigit())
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
        let included = Dictionary(grouping: model.candidates.filter(\.isIncluded), by: \.display.id)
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
        GroupBox(LocalizedStringResource("Launch Target", bundle: .module)) {
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                Picker(LocalizedStringResource("Kind", bundle: .module), selection: $draft.kind) {
                    ForEach(WorkspaceLaunchDraft.Kind.allCases, id: \.self) { kind in Text(kind.traits.title).tag(kind) }
                }
                HStack {
                    TextField(traits.field, text: $draft.value).textFieldStyle(.bordered)
                    switch draft.kind {
                    case .document, .executable: Button(LocalizedStringResource("Choose File…", bundle: .module)) { isChoosingFile = true }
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
                                        TextField(LocalizedStringResource("Argument \(index + 1)", bundle: .module), text: value, axis: .vertical).textFieldStyle(.bordered).lineLimit(
                                            metrics.argumentLineLimit)
                                        Button(role: .destructive) {
                                            draft.arguments.remove(id: argument.id)
                                        } label: {
                                            Label(LocalizedStringResource("Remove Argument \(index + 1)", bundle: .module), systemImage: "minus.circle")
                                        }.labelStyle(.iconOnly).help(Text("Remove Argument \(index + 1)", bundle: .module))
                                    }
                                }
                            }
                        }.frame(idealHeight: CGFloat(min(draft.arguments.count, metrics.maxVisibleArgumentRows)) * (Typography.Role.body.defaultPointSize + theme.spacing.lg))
                    Button(LocalizedStringResource("Add Argument", bundle: .module), systemImage: "plus") { draft.addArgument() }
                }
                Group {
                    fileError.map { Text($0) }
                    draft.target == nil ? Text("Enter a valid \(Text(traits.field)) to save this launch target.", bundle: .module) : nil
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

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension UndoManager {
    @MainActor func registerUndo<Value: Sendable>(of value: Binding<Value>, from previous: Value, to next: Value, named name: LocalizedStringResource) {
        registerUndo(withTarget: self) { manager in
            value.wrappedValue = previous
            manager.registerUndo(of: value, from: next, to: previous, named: name)
        }
        setActionName(name)
    }
}

extension GridZoneModel {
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
