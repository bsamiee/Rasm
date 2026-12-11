internal import Appearance
public import CoreGraphics
public import Foundation
public import Interaction
internal import OrderedCollections
public import SwiftUI
public import WindowLayout
internal import Windowing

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
    public private(set) var name: String
    public private(set) var mode: ZoneEditorMode
    public private(set) var showSpacing: Bool
    public private(set) var spacing: Double
    public private(set) var sensitivityRadius: Double
    public private(set) var quickHotkey: Int?
    public private(set) var overlappingAlgorithm: OverlappingZonesAlgorithm
    public private(set) var selectedZoneIndices: Set<Int>

    public var isCanvasMode: Bool {
        switch mode {
            case .canvas: true
            case .grid: false
        }
    }

    public var zoneCount: Int {
        switch mode {
            case .grid(let model):
                Set(
                    (0..<min(model.rows, model.cellChildMap.count)).flatMap { row in
                        (0..<min(model.columns, model.cellChildMap[row].count)).compactMap { col in
                            let value = model.cellChildMap[row][col]
                            return value >= 0 ? value : nil
                        }
                    }
                ).count
            case .canvas(let model):
                model.referenceSize.width > 0 && model.referenceSize.height > 0 ? model.zones.count : 0
        }
    }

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
                        )
                    )
                case .focus:
                    .canvas(
                        CanvasZoneModel(
                            referenceSize: safeRef,
                            zones: layout.resolvedZoneRects(in: CGRect(origin: .zero, size: safeRef)),
                            showSpacing: layout.showSpacing,
                            spacing: layout.spacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        )
                    )
                case .columns(let count, let localSpacing):
                    .grid(
                        ZoneGridOperations.uniformGrid(
                            rows: 1,
                            columns: max(1, count),
                            showSpacing: layout.showSpacing,
                            spacing: localSpacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        )
                    )
                case .rows(let count, let localSpacing):
                    .grid(
                        ZoneGridOperations.uniformGrid(
                            rows: max(1, count),
                            columns: 1,
                            showSpacing: layout.showSpacing,
                            spacing: localSpacing,
                            sensitivityRadius: layout.sensitivityRadius,
                        )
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
                        )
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
                        )
                    )
                case .canvas(let model):
                    .canvas(
                        CanvasZoneModel(
                            referenceSize: model.referenceSize,
                            zones: model.zones,
                            showSpacing: showSpacing,
                            spacing: spacing,
                            sensitivityRadius: sensitivityRadius,
                        )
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
        updating { copy in copy.name = updatedName }
    }

    public func withQuickHotkey(_ key: Int?) -> Self {
        updating { copy in copy.quickHotkey = key.map { value in min(max(value, 0), 9) } }
    }

    public func withSpacing(_ updatedSpacing: Double, showSpacing updatedShow: Bool) -> Self {
        updating { copy in
            copy.showSpacing = updatedShow
            copy.spacing = max(0, updatedSpacing)
        }
    }

    public func withSensitivityRadius(_ radius: Double) -> Self {
        updating { copy in copy.sensitivityRadius = max(0, radius) }
    }

    public func withOverlappingAlgorithm(_ algorithm: OverlappingZonesAlgorithm) -> Self {
        updating { copy in copy.overlappingAlgorithm = algorithm }
    }

    public func togglingZoneSelection(_ index: Int) -> Self {
        updating { copy in
            copy.selectedZoneIndices.formSymmetricDifference([index])
        }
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
        return updating { copy in
            copy.mode = .grid(updated)
            copy.selectedZoneIndices = []
        }
    }

    public func mergingSelectedGridZones() -> Self {
        mergingGridZones(selectedZoneIndices)
    }

    public func mergingGridZones(_ indices: Set<Int>) -> Self {
        guard case .grid(let grid) = mode, indices.count > 1 else { return self }
        let merged = ZoneGridOperations.mergeZones(in: grid, zoneIndices: indices)
        return updating { copy in
            copy.mode = .grid(merged)
            copy.selectedZoneIndices = []
        }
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
        return updating { copy in copy.mode = .grid(updated) }
    }

    public func addingCanvasZone(_ rect: CGRect) -> Self {
        guard case .canvas(let canvas) = mode else { return self }
        let clamped = ZoneGridOperations.clampedCanvasRect(rect, referenceSize: canvas.referenceSize)
        return updatingCanvas(referenceSize: canvas.referenceSize, zones: canvas.zones + [clamped])
    }

    public func updatingCanvasZone(at index: Int, rect: CGRect) -> Self {
        guard case .canvas(let canvas) = mode, canvas.zones.indices.contains(index) else { return self }
        let clamped = ZoneGridOperations.clampedCanvasRect(rect, referenceSize: canvas.referenceSize)
        let updatedZones = canvas.zones.enumerated().map { offset, existing in
            offset == index ? clamped : existing
        }
        return updatingCanvas(referenceSize: canvas.referenceSize, zones: updatedZones)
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
        let updatedZones = canvas.zones.enumerated().compactMap { offset, existing in
            offset == index ? nil : existing
        }
        return updatingCanvas(referenceSize: canvas.referenceSize, zones: updatedZones, clearSelection: true)
    }

    public func switchingMode(
        toCanvas: Bool,
        referenceSize: CGSize = CGSize(width: 1920, height: 1080),
    ) -> Self {
        switch (mode, toCanvas) {
            case (.grid, true):
                let rects = resolvedRects(in: CGRect(origin: .zero, size: referenceSize))
                return updatingCanvas(referenceSize: referenceSize, zones: rects, clearSelection: true)
            case (.canvas, false):
                let uniform = ZoneGridOperations.uniformGrid(
                    rows: 1,
                    columns: 2,
                    showSpacing: showSpacing,
                    spacing: spacing,
                    sensitivityRadius: sensitivityRadius,
                )
                return updating { copy in
                    copy.mode = .grid(uniform)
                    copy.selectedZoneIndices = []
                }
            case (.grid, false), (.canvas, true):
                return self
        }
    }

    private func updatingCanvas(
        referenceSize: CGSize,
        zones: [CGRect],
        clearSelection: Bool = false,
    ) -> Self {
        let model = CanvasZoneModel(
            referenceSize: referenceSize,
            zones: zones,
            showSpacing: showSpacing,
            spacing: spacing,
            sensitivityRadius: sensitivityRadius,
        )
        return updating { copy in
            copy.mode = .canvas(model)
            if clearSelection {
                copy.selectedZoneIndices = []
            }
        }
    }

    private func updating(_ transform: (inout Self) -> Void) -> Self {
        var copy = self
        transform(&copy)
        return copy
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
    public private(set) var name: String
    public let displays: [DisplayFrame]
    public private(set) var candidates: [DesktopCaptureCandidate<WindowID>]
    public private(set) var selectedID: WindowID?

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
                in: item.displayFrame.usableBounds,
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
        updating { copy in copy.name = updatedName }
    }

    public func selecting(_ id: WindowID?) -> Self {
        updating { copy in copy.selectedID = id }
    }

    public func togglingInclusion(id: WindowID) -> Self {
        updatingCandidate(id: id) { item in
            DesktopCaptureCandidate(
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
    }

    public func updatingLaunchTarget(id: WindowID, target: WorkspaceLaunchTarget) -> Self {
        updatingCandidate(id: id) { item in
            DesktopCaptureCandidate(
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
    }

    private func updatingCandidate(
        id: WindowID,
        transform: (DesktopCaptureCandidate<WindowID>) -> DesktopCaptureCandidate<WindowID>,
    ) -> Self {
        updating { copy in
            copy.candidates = copy.candidates.map { item in
                item.id == id ? transform(item) : item
            }
        }
    }

    private func updating(_ transform: (inout Self) -> Void) -> Self {
        var copy = self
        transform(&copy)
        return copy
    }

    public func snapshot() -> WorkspaceLayoutSnapshot {
        let apps = candidates.filter(\.isIncluded).map { item in
            WorkspaceAppSnapshot(
                bundleID: item.bundleID,
                displayUUID: item.displayFrame.uuid,
                normalizedFrame: DisplayFrame.normalizedRect(item.frame, within: item.displayFrame.usableBounds),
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
    private static let edgeSnapFraction = 0.08
    private static let minimumCanvasZoneDimension = 48.0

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
        guard let bounds = cellBounds(matching: [zoneIndex], in: grid) else { return grid }
        let clampedFraction = min(max(fraction, minimumTrackFraction), 1 - minimumTrackFraction)
        let isHorizontal = axis == .horizontal
        let span = isHorizontal ? bounds.rows : bounds.cols
        let track = splitAxisTrack(
            percents: isHorizontal ? grid.rowsPercents : grid.columnsPercents,
            span: span,
            fraction: clampedFraction,
        )
        let expandedMap = expandCellMap(grid.cellChildMap, insertedAt: track.insertedAt, horizontal: isHorizontal)
        let nextZoneID = (expandedMap.lazy.flatMap(\.self).max() ?? -1) + 1
        let splitEnd = span.upperBound + (track.insertedAt == nil ? 0 : 1)
        let affectedRows = isHorizontal ? (track.splitIndex...splitEnd) : bounds.rows
        let affectedCols = isHorizontal ? bounds.cols : (track.splitIndex...splitEnd)
        let nextMap = assignZoneID(nextZoneID, in: expandedMap, rows: affectedRows, cols: affectedCols)

        return renumberGrid(
            GridZoneModel(
                rows: isHorizontal ? track.percents.count : grid.rows,
                columns: isHorizontal ? grid.columns : track.percents.count,
                rowsPercents: isHorizontal ? track.percents : grid.rowsPercents,
                columnsPercents: isHorizontal ? grid.columnsPercents : track.percents,
                cellChildMap: nextMap,
                showSpacing: grid.showSpacing,
                spacing: grid.spacing,
                sensitivityRadius: grid.sensitivityRadius,
            )
        )
    }

    static func mergeZones(in grid: GridZoneModel, zoneIndices: Set<Int>) -> GridZoneModel {
        guard let targetID = zoneIndices.min(), let bounds = cellBounds(matching: zoneIndices, in: grid) else {
            return grid
        }
        let nextMap = assignZoneID(targetID, in: grid.cellChildMap, rows: bounds.rows, cols: bounds.cols)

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
            )
        )
    }

    static func moveDivider(
        in grid: GridZoneModel,
        axis: ZoneSplitAxis,
        dividerIndex: Int,
        normalizedPosition: Double,
    ) -> GridZoneModel {
        let percents = axis == .horizontal ? grid.rowsPercents : grid.columnsPercents
        guard dividerIndex >= 0, dividerIndex + 1 < percents.count else { return grid }

        let prefix = percents.prefix(dividerIndex).reduce(0, +)
        let pairTotal = percents[dividerIndex] + percents[dividerIndex + 1]
        let minLeading = minimumTrackFraction
        let maxLeading = max(minLeading, pairTotal - minimumTrackFraction)
        let updatedLeading = min(max(normalizedPosition - prefix, minLeading), maxLeading)
        let updatedPercents = percents.enumerated().map { offset, value in
            switch offset {
                case dividerIndex: updatedLeading
                case dividerIndex + 1: pairTotal - updatedLeading
                default: value
            }
        }

        return GridZoneModel(
            rows: grid.rows,
            columns: grid.columns,
            rowsPercents: axis == .horizontal ? updatedPercents : grid.rowsPercents,
            columnsPercents: axis == .vertical ? updatedPercents : grid.columnsPercents,
            cellChildMap: grid.cellChildMap,
            showSpacing: grid.showSpacing,
            spacing: grid.spacing,
            sensitivityRadius: grid.sensitivityRadius,
        )
    }

    static func clampedCanvasRect(_ rect: CGRect, referenceSize: CGSize) -> CGRect {
        let width = min(max(rect.width, minimumCanvasZoneDimension), referenceSize.width)
        let height = min(max(rect.height, minimumCanvasZoneDimension), referenceSize.height)
        let x = min(max(rect.minX, 0), max(0, referenceSize.width - width))
        let y = min(max(rect.minY, 0), max(0, referenceSize.height - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func expandCellMap(
        _ cellChildMap: [[Int]],
        insertedAt: Int?,
        horizontal: Bool,
    ) -> [[Int]] {
        if horizontal {
            return cellChildMap.enumerated().flatMap { rowIndex, row in
                insertedAt == rowIndex ? [row, row] : [row]
            }
        }
        return cellChildMap.map { row in
            row.enumerated().flatMap { colIndex, value in
                insertedAt == colIndex ? [value, value] : [value]
            }
        }
    }

    private static func assignZoneID(
        _ zoneID: Int,
        in cellChildMap: [[Int]],
        rows: ClosedRange<Int>,
        cols: ClosedRange<Int>,
    ) -> [[Int]] {
        cellChildMap.enumerated().map { rowIndex, row in
            guard rows.contains(rowIndex) else { return row }
            return row.enumerated().map { colIndex, value in
                cols.contains(colIndex) ? zoneID : value
            }
        }
    }

    private static func cellBounds(
        matching zoneIndices: Set<Int>,
        in grid: GridZoneModel,
    ) -> (rows: ClosedRange<Int>, cols: ClosedRange<Int>)? {
        let matching = grid.cellChildMap.enumerated().flatMap { rowIndex, row in
            row.enumerated().compactMap { colIndex, value in
                zoneIndices.contains(value) ? (row: rowIndex, col: colIndex) : nil
            }
        }
        guard let first = matching.first else { return nil }
        let extents = matching.dropFirst().reduce(
            (minRow: first.row, maxRow: first.row, minCol: first.col, maxCol: first.col)
        ) { current, cell in
            (
                min(current.minRow, cell.row),
                max(current.maxRow, cell.row),
                min(current.minCol, cell.col),
                max(current.maxCol, cell.col),
            )
        }
        return (extents.minRow...extents.maxRow, extents.minCol...extents.maxCol)
    }

    private static func splitAxisTrack(
        percents: [Double],
        span: ClosedRange<Int>,
        fraction: Double,
    ) -> (percents: [Double], insertedAt: Int?, splitIndex: Int) {
        let spanTracks = span.map { index in (index: index, size: percents[index]) }
        let totalSpan = spanTracks.reduce(0) { partial, entry in partial + entry.size }
        let targetOffset = totalSpan * fraction
        let scannedTracks = Array(
            sequence(state: (position: 0, offset: 0.0)) { state -> (index: Int, start: Double, size: Double)? in
                guard state.position < spanTracks.count else { return nil }
                let entry = spanTracks[state.position]
                let start = state.offset
                state.offset += entry.size
                state.position += 1
                return (entry.index, start, entry.size)
            }
        )
        guard
            let target = scannedTracks.first(where: { item in
                targetOffset <= item.start + item.size || item.index == span.upperBound
            })
        else {
            return (percents, nil, span.upperBound)
        }
        let localFraction = target.size > 0 ? (targetOffset - target.start) / target.size : 0.5
        if localFraction < edgeSnapFraction, target.index > span.lowerBound {
            return (percents, nil, target.index)
        }
        if localFraction > 1 - edgeSnapFraction, target.index < span.upperBound {
            return (percents, nil, target.index + 1)
        }
        let clampedLocal = min(max(localFraction, minimumTrackFraction), 1 - minimumTrackFraction)
        let firstHalf = target.size * clampedLocal
        let secondHalf = target.size - firstHalf
        let nextPercents = percents.enumerated().flatMap { (offset: Int, size: Double) -> [Double] in
            offset == target.index ? [firstHalf, secondHalf] : [size]
        }
        return (nextPercents, target.index, target.index + 1)
    }

    private static func renumberGrid(_ grid: GridZoneModel) -> GridZoneModel {
        let orderedIDs = OrderedSet(grid.cellChildMap.lazy.flatMap(\.self))
        let normalizedMap = grid.cellChildMap.map { row in
            row.map { value in orderedIDs.firstIndex(of: value) ?? 0 }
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

private struct ZoneCanvasLayout: Layout {
    private static let defaultSize = CGSize(width: 480, height: 260)
    private static let minimumTileDimension: CGFloat = 24

    let model: ZoneEditorModel

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        CGSize(
            width: proposal.width ?? Self.defaultSize.width,
            height: proposal.height ?? Self.defaultSize.height,
        )
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let rects = model.resolvedRects(in: CGRect(origin: .zero, size: bounds.size))
        for (subview, rect) in zip(subviews, rects) {
            let tileSize = CGSize(
                width: max(rect.width, Self.minimumTileDimension),
                height: max(rect.height, Self.minimumTileDimension),
            )
            subview.place(
                at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(tileSize),
            )
        }
    }
}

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
            .textFieldStyle(.bordered)

            Picker(
                "Mode",
                selection: Binding(
                    get: { model.isCanvasMode },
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
        let count = model.zoneCount
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(theme.colors.panel)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(theme.colors.border, lineWidth: 1)
                }

            ZoneCanvasLayout(model: model) {
                ForEach(0..<count, id: \.self) { index in
                    zoneTile(index: index)
                }
            }
        }
    }

    private func zoneTile(index: Int) -> some View {
        let isSelected = model.selectedZoneIndices.contains(index)
        let haloRadius = min(max(model.sensitivityRadius, 0), 40)
        let haloStyle = isSelected ? theme.colors.accent : theme.colors.borderSubtle
        let tileFill = isSelected ? theme.colors[.selected] : theme.colors.surface
        let tileStroke = isSelected ? theme.colors.accent : theme.colors.border
        let titleLabel = "Zone \(index + 1)"
        let splitSubtitle = shiftHeld ? "Split Horizontal" : "Split Vertical"

        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(haloStyle, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .padding(-haloRadius * 0.35)

            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tileFill)
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(tileStroke, lineWidth: isSelected ? 2 : 1)
                }

            VStack(spacing: 4) {
                Text(titleLabel)
                    .font(.headline.monospacedDigit())
                Text(splitSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture(count: 2) {
            model =
                switch model.mode {
                    case .grid:
                        model.splittingGridZone(index, fraction: 0.5, axis: .vertical, shiftPressed: shiftHeld)
                    case .canvas:
                        model.duplicatingCanvasZone(at: index)
                }
        }
        .onTapGesture {
            model = model.togglingZoneSelection(index)
        }
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            zoneContextMenu(index: index)
        }
    }

    @ViewBuilder
    private func zoneContextMenu(index: Int) -> some View {
        switch model.mode {
            case .grid:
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
            case .canvas:
                Button("Duplicate") {
                    model = model.duplicatingCanvasZone(at: index)
                }
                Button("Remove", role: .destructive) {
                    model = model.removingCanvasZone(at: index)
                }
        }
        Button("Toggle Selection") {
            model = model.togglingZoneSelection(index)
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
            .textFieldStyle(.bordered)

            if let primaryDisplay = model.displays.first {
                WindowArrangementPreview(
                    displayFrame: primaryDisplay.usableBounds,
                    windows: model.arrangementItems(on: primaryDisplay),
                    selectedID: Binding(
                        get: { model.selectedID },
                        set: { selected in model = model.selecting(selected) },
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
