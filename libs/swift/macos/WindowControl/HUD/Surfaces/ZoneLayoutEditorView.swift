internal import Appearance
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Interaction
internal import SwiftUI
internal import Tagged
internal import WindowLayout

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
        let reference = CGSize(width: max(referenceSize.width, 320), height: max(referenceSize.height, 240))
        let resolved: (mode: ZoneEditorMode, referenceSize: CGSize) =
            switch layout.kind {
            case .blank: (.grid(.uniform(rows: 1, columns: 1)), reference)
            case .focus: (.canvas(CanvasZoneModel(referenceSize: reference, zones: layout.resolvedZoneRects(in: CGRect(origin: .zero, size: reference)))), reference)
            case .columns(let count): (.grid(.uniform(rows: 1, columns: count)), reference)
            case .rows(let count): (.grid(.uniform(rows: count, columns: 1)), reference)
            case .grid(let grid): (.grid(grid), reference)
            case .priorityGrid(let count): (.grid(.priorityGrid(count: count)), reference)
            case .canvas(let canvas): (.canvas(canvas), canvas.referenceSize)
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
        next.selection =
            switch edit {
            case .toggle(let zone): selection.symmetricDifference([zone])
            case .split, .merge, .remove, .convert: next.mode == mode ? selection : []
            case .moveDivider, .add, .reshape, .duplicate: selection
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
    var matchedZoneIndex: Int?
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
            matched.matchedZoneIndex = window.matchedZoneIndex ?? activeLayout?.selectZone(at: CGPoint(x: window.frame.midX, y: window.frame.midY), in: window.displayFrame.usableBounds)
            return matched
        }
    }

    var snapshot: WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { candidate in
            WorkspaceAppSnapshot(
                bundleID: candidate.bundleID, displayUUID: candidate.displayFrame.uuid, normalizedFrame: DisplayFrame.normalizedRect(candidate.frame, within: candidate.displayFrame.usableBounds),
                zoneIndices: candidate.matchedZoneIndex.map { index in [index] } ?? [], launchTarget: candidate.launchTarget)
        }
        return WorkspaceLayoutSnapshot(id: snapshotID, name: name, displays: displays, apps: apps)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasZoneModel {
    fileprivate func holding(_ zones: some Sequence<CGRect>) -> ZoneEditorMode { .canvas(CanvasZoneModel(referenceSize: referenceSize, zones: Array(zones))) }

    fileprivate func fitting(_ rect: CGRect) -> CGRect { DisplayFrame.clampedRect(rect, to: CGRect(origin: .zero, size: referenceSize), minSize: CGSize(width: 48, height: 48)) }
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

private struct ZoneCanvasLayout: Layout {
    let zones: [CGRect]

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions(by: CGSize(width: 480, height: 260)) }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        zip(subviews, zones).forEach { subview, zone in
            let frame = DisplayFrame.denormalizedRect(zone, within: bounds)
            subview.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(width: max(frame.width, 24), height: max(frame.height, 24)))
        }
    }
}

struct ZoneLayoutEditorView: View {
    @Environment(\.theme) private var theme
    @Binding var model: ZoneEditorModel
    @State private var axis = LayoutAxis.horizontal

    init(model: Binding<ZoneEditorModel>) { _model = model }

    var body: some View {
        let reference = CGRect(origin: .zero, size: model.referenceSize)
        let zones: [CGRect] = model.layout.resolvedZoneRects(in: reference).map { zone in DisplayFrame.normalizedRect(zone, within: reference) }
        let outline = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                TextField("Layout Name", text: $model.name).textFieldStyle(.bordered)
                Picker("Mode", selection: Binding(get: { model.mode.kind }, set: { kind in model = model.applying(.convert(to: kind)) })) {
                    ForEach(ZoneEditorMode.Kind.allCases, id: \.self) { kind in Text(ZoneEdit.convert(to: kind).traits.title).tag(kind) }
                }.pickerStyle(.segmented).frame(width: 150)
                actions([ZoneEdit.merge(model.selection), .add(reference.insetBy(dx: reference.width / 4, dy: reference.height / 4))].filter(model.offers)).buttonStyle(.borderedProminent)
            }
            ZoneCanvasLayout(zones: zones) {
                ForEach(zones.indices, id: \.self) { (zone: Int) in
                    let edits = [ZoneEdit.split(zone, along: axis), .split(zone, along: axis.opposite), .merge(model.selection), .duplicate(zone), .remove(zone), .toggle(zone)].filter(model.offers)
                    let primary = edits.first ?? .toggle(zone)
                    let style: (halo: AdaptiveColor, fill: AdaptiveColor, stroke: AdaptiveColor, width: CGFloat) =
                        model.selection.contains(zone)
                        ? (theme.colors.accent, theme.colors[.selected], theme.colors.accent, 2) : (theme.colors.borderSubtle, theme.colors.surface, theme.colors.border, 1)
                    let tile = RoundedRectangle(cornerRadius: 8, style: .continuous)
                    ZStack {
                        tile.strokeBorder(style.halo, style: StrokeStyle(lineWidth: 1, dash: [4, 4])).padding(-model.sensitivityRadius.clamped(to: 0...40) * 0.35)
                        tile.fill(style.fill).overlay { tile.strokeBorder(style.stroke, lineWidth: style.width) }
                        VStack(spacing: 4) {
                            Text("Zone \(zone + 1)").font(.headline.monospacedDigit())
                            Text(primary.traits.title).font(.caption2).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(tile).onTapGesture(count: 2) { model = model.applying(primary) }.onTapGesture {
                        model = model.applying(.toggle(zone))
                    }.accessibilityAddTraits(.isButton).contextMenu { actions(edits) }
                }
            }.frame(minHeight: 260).background(theme.colors.panel, in: outline).overlay { outline.strokeBorder(theme.colors.border, lineWidth: 1) }
            HStack(spacing: 16) {
                Toggle("Spacing", isOn: $model.showSpacing)
                Slider(value: $model.spacing, in: 0...48, step: 2) { Text("Spacing") }.frame(maxWidth: 140)
                Slider(value: $model.sensitivityRadius, in: 0...60, step: 2) { Text("Sensitivity") }.frame(maxWidth: 140)
                Picker("Overlap", selection: $model.overlappingAlgorithm) { ForEach(OverlappingZonesAlgorithm.allCases, id: \.self) { algorithm in Text(algorithm.title).tag(algorithm) } }.frame(
                    width: 150)
                Picker("Hotkey", selection: $model.quickHotkey) {
                    Text("None").tag(Int?.none)
                    ForEach(0...9, id: \.self) { digit in Text("\(digit)").tag(Int?.some(digit)) }
                }.frame(width: 110)
            }
        }.padding(16).onModifierKeysChanged(mask: .shift) { _, keys in axis = keys.contains(.shift) ? .vertical : .horizontal }
    }

    private func actions(_ edits: [ZoneEdit]) -> some View { ForEach(edits, id: \.self) { edit in Button(edit.traits.title, role: edit.traits.role) { model = model.applying(edit) } } }
}

struct DesktopCaptureEditorView<WindowID: Hashable & Sendable>: View {
    @Binding var model: DesktopCaptureEditorModel<WindowID>

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Workspace Snapshot Name", text: $model.name).textFieldStyle(.bordered)
            HStack(spacing: 12) {
                ForEach(model.displays) { display in
                    let windows: [WindowArrangementItem<WindowID>] = model.candidates.filter { candidate in candidate.isIncluded && candidate.displayFrame.id == display.id }.map { candidate in
                        WindowArrangementItem(id: candidate.id, title: candidate.title, frame: candidate.frame, isFocused: candidate.id == model.selectedID)
                    }
                    WindowArrangementPreview(displayFrame: display.usableBounds, windows: windows, selectedID: $model.selectedID).frame(height: 180)
                }
            }
            List($model.candidates) { $candidate in
                HStack {
                    Toggle(candidate.title, isOn: $candidate.isIncluded)
                    Spacer()
                    Text(candidate.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    candidate.matchedZoneIndex.map { zone in Text("Zone \(zone + 1)").font(.caption2.monospacedDigit()) }
                }
            }.frame(minHeight: 140)
        }.padding(16)
    }
}
