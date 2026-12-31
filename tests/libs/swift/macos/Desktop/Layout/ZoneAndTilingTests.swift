internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import PropertyBased
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneAndTilingTests {
    private static let nested = TilingWorkspace<Int>().inserting(1).inserting(2, beside: 1, axis: .horizontal, ratio: 0.25).inserting(3, beside: 2, axis: .vertical)

    // --- [ZONES]

    @Test func computesGridMultiZoneSpanAndOverlappingZoneSelectionAlgorithms() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let grid = ZoneLayout(
            name: "SixGrid", kind: .grid(GridZoneModel(rowWeights: [0.5, 0.5], columnWeights: [0.25, 0.5, 0.25], cellZones: [[0, 1, 2], [3, 4, 5]])), sensitivityRadius: 10, spacing: 0)
        let resolved = grid.resolved(in: bounds)
        let spanned = resolved.combinedZoneRange(from: 0, to: 4)
        expectNoDifference(spanned, [0, 1, 3, 4])
        expectNoDifference(resolved.combinedZonesRect(spanned), CGRect(x: 0, y: 0, width: 900, height: 900))

        let second = grid.resolved(in: CGRect(x: 1200, y: 0, width: 1200, height: 900))
        let crossMonitor = ZoneLayout.Resolved.combinedZonesRect(across: [(zones: resolved, indices: [2]), (zones: second, indices: [0])])
        expectNoDifference(crossMonitor, CGRect(x: 900, y: 0, width: 600, height: 450))

        let model = CanvasZoneModel(
            referenceSize: CGSize(width: 1000, height: 1000),
            zones: [CGRect(x: 0, y: 0, width: 800, height: 800), CGRect(x: 100, y: 100, width: 300, height: 300), CGRect(x: 100, y: 100, width: 300.001, height: 300)])
        let canvas = { (algorithm: OverlappingZonesAlgorithm) in
            ZoneLayout(name: "Overlap", kind: .canvas(model), sensitivityRadius: 0, overlappingAlgorithm: algorithm).resolved(in: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        }
        let point = CGPoint(x: 200, y: 200)
        expectNoDifference(canvas(.smallest).selectZone(at: point), 1)
        expectNoDifference(canvas(.largest).selectZone(at: point), 0)
        expectNoDifference([0, 1, 2, 3].map { cycle in canvas(.positional).selectZone(at: point, cursorCycle: cycle) }, [0, 1, 2, 0])
        expectNoDifference(canvas(.closestCenter).selectZone(at: point), 1)
    }

    // --- [STORE]

    @Test func aHotkeyBelongsToTheLayoutThatTookItLast() throws {
        let first = ZoneLayout(name: "First", kind: .columns(count: 2), quickHotkey: 3)
        let second = ZoneLayout(name: "Second", kind: .rows(count: 2), quickHotkey: 3)
        let store = ZoneStore().registering(first).registering(second).registering(ZoneLayout(name: "Second", kind: .rows(count: 2), id: second.id, quickHotkey: 4))
        expectNoDifference(try JSONDecoder().decode(ZoneStore.self, from: JSONEncoder().encode(store)).quickHotkeys, [4: second.id])
    }

    @Test func aRemovedLayoutTakesItsSurfaceAndWhatWasRememberedThere() {
        let surface = ZoneSurfaceKey(displayUUID: UUID(), spaceID: Tagged(rawValue: 2))
        let app = AppZoneKey(bundleID: "com.example.app", surface: surface)
        let layout = ZoneLayout(name: "First", kind: .columns(count: 2))
        let store = ZoneStore().registering(layout).assigning(layout.id, to: surface).assigning(UUID(), to: surface).remembering([2, -1, 2, 0], for: app)
        expectNoDifference(store.layout(for: surface), layout)
        expectNoDifference(store.appMemory, [app: [2, 0]])
        let removed = store.removing(layout.id)
        expectNoDifference(removed.layout(for: surface), nil)
        expectNoDifference(removed.appMemory, [:])
    }

    @Test func aStoreSharingAHotkeyOrMisnamingALayoutIsRefused() throws {
        let (first, peer) = (ZoneLayout(name: "First", kind: .columns(count: 2), quickHotkey: 3), ZoneLayout(name: "Peer", kind: .columns(count: 3), quickHotkey: 4))
        let stored = String(decoding: try JSONEncoder().encode(ZoneStore().registering(first).registering(peer)), as: UTF8.self)
        let damaged = [stored.replacing("\"quickHotkey\":4", with: "\"quickHotkey\":3"), stored.replacing("\"id\":\"\(first.id.uuidString)\"", with: "\"id\":\"\(UUID().uuidString)\"")]
        try damaged.forEach { text in
            try #require(text != stored)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(ZoneStore.self, from: Data(text.utf8)) }
        }
    }

    // --- [PLACES]

    @Test(arguments: [
        (CGPoint(x: 200, y: 200), DropZone.centerSwap), (CGPoint(x: 200, y: 101), .centerSwap), (CGPoint(x: 200, y: 99), .split(edge: .up)), (CGPoint(x: 301, y: 200), .split(edge: .right)),
        (CGPoint(x: 200, y: 301), .split(edge: .down)), (CGPoint(x: 99, y: 200), .split(edge: .left))
    ]) func dropZonesMeetAtTheEdgeOfTheCenter(point: CGPoint, expected: DropZone) { expectNoDifference(DropZone(at: point, in: CGRect(x: 0, y: 0, width: 400, height: 400)), expected) }

    @Test func balancingNestedSplitsGivesEveryWindowTheSameWidth() {
        let leaf = { (id: Int) in TilingNode.stack(TileStack([id])) }
        let workspace = TilingWorkspace(root: .split(axis: .horizontal, first: .split(axis: .horizontal, first: leaf(1), second: leaf(2)), second: leaf(3)))
        let widths = workspace.balancing().root?.layout(in: CGRect(x: 0, y: 0, width: 900, height: 600)).frames.mapValues { frame in frame.width.rounded() }
        expectNoDifference(widths, [1: 300, 2: 300, 3: 300])
    }

    @Test func aWindowSwappedIntoASplitTradesPlacesWithTheWindowInUseThere() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let (places, swapped) = (Self.nested.root?.layout(in: bounds).frames, Self.nested.swapping(1, toward: .right).root?.layout(in: bounds).frames)
        expectNoDifference([1, 2, 3].map { id in swapped?[id] }, [3, 2, 1].map { id in places?[id] })
    }

    @Test func flatteningSharesOneRowAmongAllWindowsAndKeepsTheFocus() {
        let flat = Self.nested.focusing(2).flattening()
        expectNoDifference(
            flat.root?.layout(in: CGRect(x: 0, y: 0, width: 1200, height: 800)).frames,
            [1: CGRect(x: 0, y: 0, width: 400, height: 800), 2: CGRect(x: 400, y: 0, width: 400, height: 800), 3: CGRect(x: 800, y: 0, width: 400, height: 800)])
        expectNoDifference(flat.root?.activeWindow, 2)
    }

    @Test func treeNormalizationIsIdempotentAndCapsStacksAtTheirLimit() async {
        await propertyCheck(
            input: Gen.int(in: 1...40),
            perform: { count in
                let workspace = TilingWorkspace(root: .container(.init(.styled(.tiles), children: [.init(.stack(TileStack(1...count)))], activeIndex: count + 5)))
                expectNoDifference(workspace.root?.retaining(), workspace.root)
                expectNoDifference(workspace.root?.windowIDs, Array((1...count).prefix(workspace.stackLimit)))
            }, sourceLocation: #Testing::sourceLocation)
    }
}
