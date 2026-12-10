public import Appearance
public import CoreGraphics
public import Foundation
public import OrderedCollections
public import SwiftUI
public import WindowLayout
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum ZoneSplitAxis: Hashable, Sendable {
    case vertical
    case horizontal

    public var flipped: Self {
        switch self {
            case .vertical: .horizontal
            case .horizontal: .vertical
        }
    }
}

public enum ZoneEditorMode: Equatable, Sendable {
    case grid(GridZoneModel)
    case canvas(CanvasZoneModel)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ZoneEditorModel: Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let mode: ZoneEditorMode
    public let showSpacing: Bool
    public let spacing: Double
    public let sensitivityRadius: Double
    public let quickHotkey: Int?
    public let overlappingAlgorithm: OverlappingZonesAlgorithm
    public let selectedZoneIndices: Set<Int>

    public init(
        name: String,
        mode: ZoneEditorMode,
        id: UUID = UUID(),
        showSpacing: Bool = true,
        spacing: Double = 16,
        sensitivityRadius: Double = 20,
        quickHotkey: Int? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm = .smallest,
        selectedZoneIndices: Set<Int> = [],
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.showSpacing = showSpacing
        self.spacing = max(0, spacing)
        self.sensitivityRadius = max(0, sensitivityRadius)
        self.quickHotkey = quickHotkey.map { value in min(max(value, 0), 9) }
        self.overlappingAlgorithm = overlappingAlgorithm
        self.selectedZoneIndices = selectedZoneIndices
    }

    public init(
        layout: ZoneLayout,
        referenceSize: CGSize = CGSize(width: 1920, height: 1080),
    ) {
        let safeRef = CGSize(width: max(referenceSize.width, 320), height: max(referenceSize.height, 240))
        let resolvedMode: ZoneEditorMode =
            switch layout.kind {
                case .blank:
                    .grid(
                        GridZoneModel(
                            rows: 1,
                            columns: 1,
                            rowsPercents: [1],
                            columnsPercents: [1],
                            cellChildMap: [[0]],
                            showSpacing: layout.showSpacing,
                            spacing: layout.spacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        ),
                    )
                case .focus:
                    .canvas(
                        CanvasZoneModel(
                            referenceSize: safeRef,
                            zones: layout.resolvedZoneRects(in: CGRect(origin: .zero, size: safeRef)),
                            showSpacing: layout.showSpacing,
                            spacing: layout.spacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        ),
                    )
                case .columns(let count, let localSpacing):
                    .grid(
                        ZoneGridOperations.uniformGrid(
                            rows: 1,
                            columns: max(1, count),
                            showSpacing: layout.showSpacing,
                            spacing: localSpacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        ),
                    )
                case .rows(let count, let localSpacing):
                    .grid(
                        ZoneGridOperations.uniformGrid(
                            rows: max(1, count),
                            columns: 1,
                            showSpacing: layout.showSpacing,
                            spacing: localSpacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        ),
                    )
                case .grid(let model):
                    .grid(model)
                case .priorityGrid(let localSpacing):
                    .grid(
                        GridZoneModel(
                            rows: 1,
                            columns: 3,
                            rowsPercents: [1],
                            columnsPercents: [0.25, 0.5, 0.25],
                            cellChildMap: [[0, 1, 2]],
                            showSpacing: layout.showSpacing,
                            spacing: localSpacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        ),
                    )
                case .canvas(let model):
                    .canvas(model)
            }

        self.init(
            name: layout.name,
            mode: resolvedMode,
            id: layout.id,
            showSpacing: layout.showSpacing,
            spacing: layout.spacing,
            sensitivityRadius: layout.sensitivityRadius,
            quickHotkey: layout.quickHotkey,
            overlappingAlgorithm: layout.overlappingAlgorithm,
        )
    }

    public func toZoneLayout() -> ZoneLayout {
        let kind: ZoneLayoutKind =
            switch mode {
                case .grid(let model):
                    .grid(
                        GridZoneModel(
                            rows: model.rows,
                            columns: model.columns,
                            rowsPercents: model.rowsPercents,
                            columnsPercents: model.columnsPercents,
                            cellChildMap: model.cellChildMap,
                            showSpacing: showSpacing,
                            spacing: spacing,
                            sensitivityRadius: sensitivityRadius,
                        ),
                    )
                case .canvas(let model):
                    .canvas(
                        CanvasZoneModel(
                            referenceSize: model.referenceSize,
                            zones: model.zones,
                            showSpacing: showSpacing,
                            spacing: spacing,
                            sensitivityRadius: sensitivityRadius,
                        ),
                    )
            }

        return ZoneLayout(
            name: name,
            kind: kind,
            id: id,
            sensitivityRadius: sensitivityRadius,
            showSpacing: showSpacing,
            spacing: spacing,
            quickHotkey: quickHotkey,
            overlappingAlgorithm: overlappingAlgorithm,
        )
    }

    public func resolvedRects(in bounds: CGRect) -> [CGRect] {
        toZoneLayout().resolvedZoneRects(in: bounds)
    }

    public func withName(_ updatedName: String) -> Self {
        updating(name: updatedName)
    }

    public func withQuickHotkey(_ key: Int?) -> Self {
        updating(quickHotkey: .some(key.map { value in min(max(value, 0), 9) }))
    }

    public func withSpacing(_ updatedSpacing: Double, showSpacing updatedShow: Bool) -> Self {
        updating(showSpacing: updatedShow, spacing: max(0, updatedSpacing))
    }

    public func withSensitivityRadius(_ radius: Double) -> Self {
        updating(sensitivityRadius: max(0, radius))
    }

    public func withOverlappingAlgorithm(_ algorithm: OverlappingZonesAlgorithm) -> Self {
        updating(overlappingAlgorithm: algorithm)
    }

    public func togglingZoneSelection(_ index: Int) -> Self {
        var next = selectedZoneIndices
        if next.contains(index) {
            next.remove(index)
        } else {
            next.insert(index)
        }
        return updating(selectedZoneIndices: next)
    }

    public func splittingGridZone(
        _ zoneIndex: Int,
        fraction: Double = 0.5,
        axis: ZoneSplitAxis = .vertical,
        shiftPressed: Bool = false,
    ) -> Self {
        guard case .grid(let grid) = mode else { return self }
        let effectiveAxis = shiftPressed ? axis.flipped : axis
        let updated = ZoneGridOperations.splitZone(
            in: grid,
            zoneIndex: zoneIndex,
            fraction: fraction,
            axis: effectiveAxis,
        )
        return updating(mode: .grid(updated), selectedZoneIndices: [])
    }

    public func mergingSelectedGridZones() -> Self {
        mergingGridZones(selectedZoneIndices)
    }

    public func mergingGridZones(_ indices: Set<Int>) -> Self {
        guard case .grid(let grid) = mode, indices.count > 1 else { return self }
        let merged = ZoneGridOperations.mergeZones(in: grid, zoneIndices: indices)
        return updating(mode: .grid(merged), selectedZoneIndices: [])
    }

    public func movingGridDivider(
        axis: ZoneSplitAxis,
        index: Int,
        normalizedPosition: Double,
    ) -> Self {
        guard case .grid(let grid) = mode else { return self }
        let updated = ZoneGridOperations.moveDivider(
            in: grid,
            axis: axis,
            dividerIndex: index,
            normalizedPosition: normalizedPosition,
        )
        return updating(mode: .grid(updated))
    }

    public func addingCanvasZone(_ rect: CGRect) -> Self {
        guard case .canvas(let canvas) = mode else { return self }
        let clamped = ZoneGridOperations.clampedCanvasRect(rect, referenceSize: canvas.referenceSize)
        return updating(
            mode: .canvas(
                CanvasZoneModel(
                    referenceSize: canvas.referenceSize,
                    zones: canvas.zones + [clamped],
                    showSpacing: showSpacing,
                    spacing: spacing,
                    sensitivityRadius: sensitivityRadius,
                ),
            ),
        )
    }

    public func updatingCanvasZone(at index: Int, rect: CGRect) -> Self {
        guard case .canvas(let canvas) = mode, canvas.zones.indices.contains(index) else { return self }
        var zones = canvas.zones
        zones[index] = ZoneGridOperations.clampedCanvasRect(rect, referenceSize: canvas.referenceSize)
        return updating(
            mode: .canvas(
                CanvasZoneModel(
                    referenceSize: canvas.referenceSize,
                    zones: zones,
                    showSpacing: showSpacing,
                    spacing: spacing,
                    sensitivityRadius: sensitivityRadius,
                ),
            ),
        )
    }

    public func duplicatingCanvasZone(at index: Int) -> Self {
        guard case .canvas(let canvas) = mode, canvas.zones.indices.contains(index) else { return self }
        let offset = CGRect(
            x: canvas.zones[index].minX + 24,
            y: canvas.zones[index].minY + 24,
            width: canvas.zones[index].width,
            height: canvas.zones[index].height,
        )
        return addingCanvasZone(offset)
    }

    public func removingCanvasZone(at index: Int) -> Self {
        guard case .canvas(let canvas) = mode, canvas.zones.indices.contains(index), canvas.zones.count > 1 else {
            return self
        }
        var zones = canvas.zones
        zones.remove(at: index)
        return updating(
            mode: .canvas(
                CanvasZoneModel(
                    referenceSize: canvas.referenceSize,
                    zones: zones,
                    showSpacing: showSpacing,
                    spacing: spacing,
                    sensitivityRadius: sensitivityRadius,
                ),
            ),
            selectedZoneIndices: [],
        )
    }

    public func switchingMode(
        toCanvas: Bool,
        referenceSize: CGSize = CGSize(width: 1920, height: 1080),
    ) -> Self {
        switch (mode, toCanvas) {
            case (.grid, true):
                let rects = resolvedRects(in: CGRect(origin: .zero, size: referenceSize))
                return updating(
                    mode: .canvas(
                        CanvasZoneModel(
                            referenceSize: referenceSize,
                            zones: rects,
                            showSpacing: showSpacing,
                            spacing: spacing,
                            sensitivityRadius: sensitivityRadius,
                        ),
                    ),
                    selectedZoneIndices: [],
                )
            case (.canvas, false):
                return updating(
                    mode: .grid(
                        ZoneGridOperations.uniformGrid(
                            rows: 1,
                            columns: 2,
                            showSpacing: showSpacing,
                            spacing: spacing,
                            sensitivityRadius: sensitivityRadius,
                        ),
                    ),
                    selectedZoneIndices: [],
                )
            default:
                return self
        }
    }

    private func updating(
        name: String? = nil,
        mode: ZoneEditorMode? = nil,
        showSpacing: Bool? = nil,
        spacing: Double? = nil,
        sensitivityRadius: Double? = nil,
        quickHotkey: Int?? = nil,
        overlappingAlgorithm: OverlappingZonesAlgorithm? = nil,
        selectedZoneIndices: Set<Int>? = nil,
    ) -> Self {
        Self(
            name: name ?? self.name,
            mode: mode ?? self.mode,
            id: id,
            showSpacing: showSpacing ?? self.showSpacing,
            spacing: spacing ?? self.spacing,
            sensitivityRadius: sensitivityRadius ?? self.sensitivityRadius,
            quickHotkey: quickHotkey ?? self.quickHotkey,
            overlappingAlgorithm: overlappingAlgorithm ?? self.overlappingAlgorithm,
            selectedZoneIndices: selectedZoneIndices ?? self.selectedZoneIndices,
        )
    }
}

public struct DesktopCaptureCandidate<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: WindowID
    public let bundleID: String
    public let title: String
    public let frame: CGRect
    public let displayFrame: DisplayFrame
    public let launchTarget: WorkspaceLaunchTarget
    public let isIncluded: Bool
    public let matchedZoneIndex: Int?

    public init(
        id: WindowID,
        bundleID: String,
        title: String,
        frame: CGRect,
        displayFrame: DisplayFrame,
        launchTarget: WorkspaceLaunchTarget? = nil,
        isIncluded: Bool = true,
        matchedZoneIndex: Int? = nil,
    ) {
        self.id = id
        self.bundleID = bundleID
        self.title = title
        self.frame = frame
        self.displayFrame = displayFrame
        self.launchTarget = launchTarget ?? .appBundle(bundleID: bundleID)
        self.isIncluded = isIncluded
        self.matchedZoneIndex = matchedZoneIndex
    }
}

public struct DesktopCaptureEditorModel<WindowID: Hashable & Sendable>: Equatable, Sendable {
    public let snapshotID: UUID
    public let name: String
    public let displays: [DisplayFrame]
    public let candidates: [DesktopCaptureCandidate<WindowID>]
    public let selectedID: WindowID?

    public init(
        name: String,
        displays: [DisplayFrame],
        candidates: [DesktopCaptureCandidate<WindowID>],
        snapshotID: UUID = UUID(),
        selectedID: WindowID? = nil,
    ) {
        self.snapshotID = snapshotID
        self.name = name
        self.displays = displays
        self.candidates = candidates
        self.selectedID = selectedID ?? candidates.first?.id
    }

    public static func capture(
        name: String,
        displays: [DisplayFrame],
        windows: [DesktopCaptureCandidate<WindowID>],
        activeLayout: ZoneLayout? = nil,
    ) -> Self {
        let matched = windows.map { item in
            let zoneIndex = activeLayout?.selectZone(
                at: CGPoint(x: item.frame.midX, y: item.frame.midY),
                in: item.displayFrame.visibleBounds,
            )
            return DesktopCaptureCandidate(
                id: item.id,
                bundleID: item.bundleID,
                title: item.title,
                frame: item.frame,
                displayFrame: item.displayFrame,
                launchTarget: item.launchTarget,
                isIncluded: item.isIncluded,
                matchedZoneIndex: item.matchedZoneIndex ?? zoneIndex,
            )
        }
        return Self(name: name, displays: displays, candidates: matched)
    }

    public func withName(_ updatedName: String) -> Self {
        Self(
            name: updatedName,
            displays: displays,
            candidates: candidates,
            snapshotID: snapshotID,
            selectedID: selectedID,
        )
    }

    public func togglingInclusion(id: WindowID) -> Self {
        let updated = candidates.map { item in
            guard item.id == id else { return item }
            return DesktopCaptureCandidate(
                id: item.id,
                bundleID: item.bundleID,
                title: item.title,
                frame: item.frame,
                displayFrame: item.displayFrame,
                launchTarget: item.launchTarget,
                isIncluded: !item.isIncluded,
                matchedZoneIndex: item.matchedZoneIndex,
            )
        }
        return Self(
            name: name,
            displays: displays,
            candidates: updated,
            snapshotID: snapshotID,
            selectedID: selectedID,
        )
    }

    public func updatingLaunchTarget(id: WindowID, target: WorkspaceLaunchTarget) -> Self {
        let updated = candidates.map { item in
            guard item.id == id else { return item }
            return DesktopCaptureCandidate(
                id: item.id,
                bundleID: item.bundleID,
                title: item.title,
                frame: item.frame,
                displayFrame: item.displayFrame,
                launchTarget: target,
                isIncluded: item.isIncluded,
                matchedZoneIndex: item.matchedZoneIndex,
            )
        }
        return Self(
            name: name,
            displays: displays,
            candidates: updated,
            snapshotID: snapshotID,
            selectedID: selectedID,
        )
    }

    public func snapshot() -> WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { item in
            WorkspaceAppSnapshot(
                bundleID: item.bundleID,
                displayUUID: item.displayFrame.uuid,
                normalizedFrame: DisplayFrame.normalizedRect(item.frame, within: item.displayFrame.visibleBounds),
                zoneIndex: item.matchedZoneIndex,
                launchTarget: item.launchTarget,
            )
        }
        return WorkspaceLayoutSnapshot(name: name, apps: apps, id: snapshotID, displays: displays)
    }

    public func arrangementItems(on display: DisplayFrame) -> [WindowArrangementItem<WindowID>] {
        candidates
            .filter { item in item.isIncluded && item.displayFrame.id == display.id }
            .map { item in
                WindowArrangementItem(
                    id: item.id,
                    title: item.title,
                    frame: item.frame,
                    isFocused: item.id == selectedID,
                )
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private enum ZoneGridOperations {
    private static let minimumTrackFraction = 0.05

    static func uniformGrid(
        rows: Int,
        columns: Int,
        showSpacing: Bool,
        spacing: Double,
        sensitivityRadius: Double,
    ) -> GridZoneModel {
        let safeRows = max(1, rows)
        let safeCols = max(1, columns)
        let rowPercent = 1.0 / Double(safeRows)
        let colPercent = 1.0 / Double(safeCols)
        let childMap = (0..<safeRows).map { row in
            (0..<safeCols).map { col in row * safeCols + col }
        }
        return GridZoneModel(
            rows: safeRows,
            columns: safeCols,
            rowsPercents: Array(repeating: rowPercent, count: safeRows),
            columnsPercents: Array(repeating: colPercent, count: safeCols),
            cellChildMap: childMap,
            showSpacing: showSpacing,
            spacing: spacing,
            sensitivityRadius: sensitivityRadius,
        )
    }

    static func splitZone(
        in grid: GridZoneModel,
        zoneIndex: Int,
        fraction: Double,
        axis: ZoneSplitAxis,
    ) -> GridZoneModel {
        guard let bounds = cellBounds(for: zoneIndex, in: grid) else { return grid }
        let clampedFraction = min(max(fraction, minimumTrackFraction), 1 - minimumTrackFraction)

        switch axis {
            case .vertical:
                let track = splitAxisTrack(
                    percents: grid.columnsPercents,
                    span: bounds.cols,
                    fraction: clampedFraction,
                )
                var nextMap = grid.cellChildMap.map { row in
                    row.enumerated().flatMap { colIndex, value in
                        track.insertedAt == colIndex ? [value, value] : [value]
                    }
                }
                let nextZoneID = (nextMap.flatMap(\.self).max() ?? -1) + 1
                let splitStart = track.splitIndex
                for row in bounds.rows {
                    for col in splitStart...(bounds.cols.upperBound + (track.insertedAt == nil ? 0 : 1)) {
                        nextMap[row][col] = nextZoneID
                    }
                }
                return renumberGrid(
                    GridZoneModel(
                        rows: grid.rows,
                        columns: track.percents.count,
                        rowsPercents: grid.rowsPercents,
                        columnsPercents: track.percents,
                        cellChildMap: nextMap,
                        showSpacing: grid.showSpacing,
                        spacing: grid.spacing,
                        sensitivityRadius: grid.sensitivityRadius,
                    ),
                )

            case .horizontal:
                let track = splitAxisTrack(
                    percents: grid.rowsPercents,
                    span: bounds.rows,
                    fraction: clampedFraction,
                )
                var nextMap = grid.cellChildMap.enumerated().flatMap { rowIndex, row in
                    track.insertedAt == rowIndex ? [row, row] : [row]
                }
                let nextZoneID = (nextMap.flatMap(\.self).max() ?? -1) + 1
                let splitStart = track.splitIndex
                for row in splitStart...(bounds.rows.upperBound + (track.insertedAt == nil ? 0 : 1)) {
                    for col in bounds.cols {
                        nextMap[row][col] = nextZoneID
                    }
                }
                return renumberGrid(
                    GridZoneModel(
                        rows: track.percents.count,
                        columns: grid.columns,
                        rowsPercents: track.percents,
                        columnsPercents: grid.columnsPercents,
                        cellChildMap: nextMap,
                        showSpacing: grid.showSpacing,
                        spacing: grid.spacing,
                        sensitivityRadius: grid.sensitivityRadius,
                    ),
                )
        }
    }

    static func mergeZones(in grid: GridZoneModel, zoneIndices: Set<Int>) -> GridZoneModel {
        let cells = grid.cellChildMap.enumerated().flatMap { rowIndex, row in
            row.enumerated().compactMap { colIndex, value in
                zoneIndices.contains(value) ? (row: rowIndex, col: colIndex) : nil
            }
        }
        guard !cells.isEmpty, let targetID = zoneIndices.min() else { return grid }
        let minRow = cells.map(\.row).min() ?? 0
        let maxRow = cells.map(\.row).max() ?? 0
        let minCol = cells.map(\.col).min() ?? 0
        let maxCol = cells.map(\.col).max() ?? 0

        var nextMap = grid.cellChildMap
        for row in minRow...maxRow {
            for col in minCol...maxCol {
                nextMap[row][col] = targetID
            }
        }
        return renumberGrid(
            GridZoneModel(
                rows: grid.rows,
                columns: grid.columns,
                rowsPercents: grid.rowsPercents,
                columnsPercents: grid.columnsPercents,
                cellChildMap: nextMap,
                showSpacing: grid.showSpacing,
                spacing: grid.spacing,
                sensitivityRadius: grid.sensitivityRadius,
            ),
        )
    }

    static func moveDivider(
        in grid: GridZoneModel,
        axis: ZoneSplitAxis,
        dividerIndex: Int,
        normalizedPosition: Double,
    ) -> GridZoneModel {
        var percents = axis == .horizontal ? grid.rowsPercents : grid.columnsPercents
        guard dividerIndex >= 0, dividerIndex + 1 < percents.count else { return grid }

        let prefix = percents[0..<dividerIndex].reduce(0, +)
        let pairTotal = percents[dividerIndex] + percents[dividerIndex + 1]
        let minLeading = minimumTrackFraction
        let maxLeading = max(minLeading, pairTotal - minimumTrackFraction)
        let updatedLeading = min(max(normalizedPosition - prefix, minLeading), maxLeading)
        percents[dividerIndex] = updatedLeading
        percents[dividerIndex + 1] = pairTotal - updatedLeading

        return GridZoneModel(
            rows: grid.rows,
            columns: grid.columns,
            rowsPercents: axis == .horizontal ? percents : grid.rowsPercents,
            columnsPercents: axis == .vertical ? percents : grid.columnsPercents,
            cellChildMap: grid.cellChildMap,
            showSpacing: grid.showSpacing,
            spacing: grid.spacing,
            sensitivityRadius: grid.sensitivityRadius,
        )
    }

    static func clampedCanvasRect(_ rect: CGRect, referenceSize: CGSize) -> CGRect {
        let minDim = 48.0
        let width = min(max(rect.width, minDim), referenceSize.width)
        let height = min(max(rect.height, minDim), referenceSize.height)
        let x = min(max(rect.minX, 0), max(0, referenceSize.width - width))
        let y = min(max(rect.minY, 0), max(0, referenceSize.height - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func cellBounds(
        for zoneIndex: Int,
        in grid: GridZoneModel,
    ) -> (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        let matching = grid.cellChildMap.enumerated().flatMap { rowIndex, row in
            row.enumerated().compactMap { colIndex, value in
                value == zoneIndex ? (row: rowIndex, col: colIndex) : nil
            }
        }
        guard !matching.isEmpty else { return nil }
        let minRow = matching.map(\.row).min() ?? 0
        let maxRow = matching.map(\.row).max() ?? 0
        let minCol = matching.map(\.col).min() ?? 0
        let maxCol = matching.map(\.col).max() ?? 0
        return (minRow...maxRow, minCol...maxCol)
    }

    private static func splitAxisTrack(
        percents: [Double],
        span: ClosedRange<Int>,
        fraction: Double,
    ) -> (percents: [Double], insertedAt: Int?, splitIndex: Int) {
        let totalSpan = span.map { index in percents[index] }.reduce(0, +)
        let targetOffset = totalSpan * fraction
        var accumulated = 0.0
        for index in span {
            let trackSize = percents[index]
            let endOffset = accumulated + trackSize
            if targetOffset <= endOffset || index == span.upperBound {
                let localFraction = trackSize > 0 ? (targetOffset - accumulated) / trackSize : 0.5
                if localFraction < 0.08, index > span.lowerBound {
                    return (percents, nil, index)
                }
                if localFraction > 0.92, index < span.upperBound {
                    return (percents, nil, index + 1)
                }
                let clampedLocal = min(max(localFraction, minimumTrackFraction), 1 - minimumTrackFraction)
                var nextPercents = percents
                nextPercents[index] = trackSize * clampedLocal
                nextPercents.insert(trackSize * (1 - clampedLocal), at: index + 1)
                return (nextPercents, index, index + 1)
            }
            accumulated = endOffset
        }
        return (percents, nil, span.upperBound)
    }

    private static func renumberGrid(_ grid: GridZoneModel) -> GridZoneModel {
        var mapping: [Int: Int] = [:]
        var nextID = 0
        let normalizedMap = grid.cellChildMap.map { row in
            row.map { value in
                if let existing = mapping[value] {
                    return existing
                }
                mapping[value] = nextID
                defer { nextID += 1 }
                return nextID
            }
        }
        return GridZoneModel(
            rows: grid.rows,
            columns: grid.columns,
            rowsPercents: grid.rowsPercents,
            columnsPercents: grid.columnsPercents,
            cellChildMap: normalizedMap,
            showSpacing: grid.showSpacing,
            spacing: grid.spacing,
            sensitivityRadius: grid.sensitivityRadius,
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ZoneLayoutEditorView: View {
    @Environment(\.theme) private var theme

    @Binding public var model: ZoneEditorModel
    @State private var shiftHeld = false

    public init(model: Binding<ZoneEditorModel>) {
        self._model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerControls
            zoneCanvas
                .frame(minHeight: 260)
            inspectorControls
        }
        .padding(16)
        .onModifierKeysChanged(mask: .shift) { _, newFlags in
            shiftHeld = newFlags.contains(.shift)
        }
    }

    private var headerControls: some View {
        HStack(spacing: 12) {
            TextField(
                "Layout Name",
                text: Binding(
                    get: { model.name },
                    set: { updated in model = model.withName(updated) },
                ),
            )
            .textFieldStyle(.roundedBorder)

            Picker(
                "Mode",
                selection: Binding(
                    get: {
                        if case .canvas = model.mode { true } else { false }
                    },
                    set: { isCanvas in model = model.switchingMode(toCanvas: isCanvas) },
                ),
            ) {
                Text("Grid").tag(false)
                Text("Canvas").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 150)

            if case .grid = model.mode, model.selectedZoneIndices.count > 1 {
                Button("Merge Selected") {
                    model = model.mergingSelectedGridZones()
                }
                .buttonStyle(.borderedProminent)
            }

            if case .canvas = model.mode {
                Button("Add Zone") {
                    model = model.addingCanvasZone(CGRect(x: 120, y: 120, width: 640, height: 420))
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var zoneCanvas: some View {
        GeometryReader { proxy in
            let canvasBounds = CGRect(origin: .zero, size: proxy.size)
            let rects = model.resolvedRects(in: canvasBounds)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.surface.fill.opacity(0.35))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.surface.stroke, lineWidth: 1),
                    )

                ForEach(Array(rects.enumerated()), id: \.offset) { index, rect in
                    zoneTile(index: index, rect: rect, canvasBounds: canvasBounds)
                }
            }
        }
    }

    private func zoneTile(index: Int, rect: CGRect, canvasBounds: CGRect) -> some View {
        let isSelected = model.selectedZoneIndices.contains(index)
        let haloRadius = min(max(model.sensitivityRadius, 0), 40)

        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    theme.palette.accent.opacity(isSelected ? 0.45 : 0.16),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 4]),
                )
                .padding(-haloRadius * 0.35)

            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? theme.palette.accent.opacity(0.28) : theme.surface.fill.opacity(0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isSelected ? theme.palette.accent : theme.surface.stroke, lineWidth: isSelected ? 2 : 1),
                )

            VStack(spacing: 4) {
                Text("Zone \(index + 1)")
                    .font(.headline.monospacedDigit())
                Text(shiftHeld ? "Split Horizontal" : "Split Vertical")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: max(rect.width, 24), height: max(rect.height, 24))
        .position(x: rect.midX, y: rect.midY)
        .onTapGesture(count: 2) {
            model =
                if case .grid = model.mode {
                    model.splittingGridZone(index, fraction: 0.5, axis: .vertical, shiftPressed: shiftHeld)
                } else {
                    model.duplicatingCanvasZone(at: index)
                }
        }
        .onTapGesture {
            model = model.togglingZoneSelection(index)
        }
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            if case .grid = model.mode {
                Button("Split Vertical") {
                    model = model.splittingGridZone(index, fraction: 0.5, axis: .vertical)
                }
                Button("Split Horizontal") {
                    model = model.splittingGridZone(index, fraction: 0.5, axis: .horizontal)
                }
                if model.selectedZoneIndices.count > 1 {
                    Button("Merge Selected") {
                        model = model.mergingSelectedGridZones()
                    }
                }
            } else {
                Button("Duplicate") {
                    model = model.duplicatingCanvasZone(at: index)
                }
                Button("Remove", role: .destructive) {
                    model = model.removingCanvasZone(at: index)
                }
            }
            if canvasBounds.width > 0 {
                Button("Toggle Selection") {
                    model = model.togglingZoneSelection(index)
                }
            }
        }
    }

    private var inspectorControls: some View {
        HStack(spacing: 16) {
            Toggle(
                "Spacing",
                isOn: Binding(
                    get: { model.showSpacing },
                    set: { show in model = model.withSpacing(model.spacing, showSpacing: show) },
                ),
            )
            Slider(
                value: Binding(
                    get: { model.spacing },
                    set: { value in model = model.withSpacing(value, showSpacing: model.showSpacing) },
                ),
                in: 0...48,
                step: 2,
            ) {
                Text("Spacing")
            }
            .frame(maxWidth: 140)

            Slider(
                value: Binding(
                    get: { model.sensitivityRadius },
                    set: { radius in model = model.withSensitivityRadius(radius) },
                ),
                in: 0...60,
                step: 2,
            ) {
                Text("Sensitivity")
            }
            .frame(maxWidth: 140)

            Picker(
                "Overlap",
                selection: Binding(
                    get: { model.overlappingAlgorithm },
                    set: { algorithm in model = model.withOverlappingAlgorithm(algorithm) },
                ),
            ) {
                ForEach(OverlappingZonesAlgorithm.allCases, id: \.self) { algorithm in
                    Text(algorithm.rawValue.capitalized).tag(algorithm)
                }
            }
            .frame(width: 150)

            Picker(
                "Hotkey",
                selection: Binding<Int?>(
                    get: { model.quickHotkey },
                    set: { hotkey in model = model.withQuickHotkey(hotkey) },
                ),
            ) {
                Text("None").tag(Int?.none)
                ForEach(0...9, id: \.self) { digit in
                    Text("\(digit)").tag(Int?.some(digit))
                }
            }
            .frame(width: 110)
        }
    }
}

public struct DesktopCaptureEditorView<WindowID: Hashable & Sendable>: View {
    @Binding public var model: DesktopCaptureEditorModel<WindowID>

    public init(model: Binding<DesktopCaptureEditorModel<WindowID>>) {
        self._model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(
                "Workspace Snapshot Name",
                text: Binding(
                    get: { model.name },
                    set: { updated in model = model.withName(updated) },
                ),
            )
            .textFieldStyle(.roundedBorder)

            if let primaryDisplay = model.displays.first {
                WindowArrangementPreview(
                    displayFrame: primaryDisplay.visibleBounds,
                    windows: model.arrangementItems(on: primaryDisplay),
                    selectedID: Binding(
                        get: { model.selectedID },
                        set: { selected in
                            model = DesktopCaptureEditorModel(
                                name: model.name,
                                displays: model.displays,
                                candidates: model.candidates,
                                snapshotID: model.snapshotID,
                                selectedID: selected,
                            )
                        },
                    ),
                )
                .frame(height: 180)
            }

            List(model.candidates) { candidate in
                HStack {
                    Toggle(
                        candidate.title,
                        isOn: Binding(
                            get: { candidate.isIncluded },
                            set: { _ in model = model.togglingInclusion(id: candidate.id) },
                        ),
                    )
                    Spacer()
                    Text(candidate.bundleID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if let zone = candidate.matchedZoneIndex {
                        Text("Zone \(zone + 1)")
                            .font(.caption2.monospacedDigit())
                    }
                }
            }
            .frame(minHeight: 140)
        }
        .padding(16)
    }
}
