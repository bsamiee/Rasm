internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowCommandTests {

    // --- [REQUESTS]

    private static let requests: [(String, WindowControlRequest)] = [
        ("left-half", .execute(command: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))))),
        ("left-half?modifiers=Shift,control", .execute(command: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))), modifiers: [.shift, .control])),
        ("fill?target=cursor:120,340", .execute(command: .place(.frame(by: .fill(avoiding: []))), target: .underCursor(point: CGPoint(x: 120, y: 340)))),
        ("place/frame/move?delta=[40,-20]&target=frontmost", .execute(command: .place(.frame(by: .move(delta: CGVector(dx: 40, dy: -20)))), target: .frontmost)),
        (#"place/frame/resize?edges=["right"]&delta=[80,0]&pinThreshold=10"#, .execute(command: .place(.frame(by: .resize(edges: [.right], delta: CGVector(dx: 80, dy: 0), pinThreshold: 10))))),
        ("place/grid?columns=3&rows=2&column=1&columnSpan=2", .execute(command: .place(.grid(GridCell(columns: 3, rows: 2, column: 1, columnSpan: 2))))),
        ("display/index?slot=12", .execute(command: .display(.index(slot: 12)))), ("space/next", .execute(command: .space(.next))),
        ("arrange/tile?columns=3", .execute(command: .arrange(.tile(columns: 3)))), ("tile/focus?direction=left", .execute(command: .tile(.focus(direction: .left)))),
        (#"strip/resizeColumn?size={"_tag":"fillRemaining"}"#, .execute(command: .strip(.resizeColumn(size: .fillRemaining)))),
        ("workspace/switchTo?slot=2", .execute(command: .workspace(.switchTo(slot: 2)))), ("workspace/applyNamed?name=Studio", .execute(command: .workspace(.applyNamed(name: "Studio")))),
        ("workspace/applyNamed?name=2024", .execute(command: .workspace(.applyNamed(name: "2024")))), ("system?command=close", .execute(command: .system(command: .close))),
        ("execute/place/zoneSpan?start=0&end=2&target=window:42", .execute(command: .place(.zoneSpan(start: 0, end: 2)), target: .window(id: 42))),
        ("command/stash?edge=left&target=app:com.example.Notes", .execute(command: .stash(edge: .left), target: .application(bundleID: "com.example.Notes"))), ("query", .query()),
        ("query/windows", .query(kind: .windows)), ("focus", .execute(command: .focus())), ("focus?raises=false", .execute(command: .focus(raises: false))),
        ("moveToSpace/next?target=window:42", .execute(command: .moveToSpace(.next), target: .window(id: 42)))
    ]

    @Test(arguments: Self.requests) func aLinkNamesItsCommandTargetAndValues(path: String, expected: WindowControlRequest) throws {
        expectNoDifference(try WindowControlRequest(#require(URL(string: "myapp-wm://\(path)")), scheme: "myapp-wm"), expected)
    }

    @Test(
        arguments: [
            ("other://maximize", .unsupportedScheme(expected: "myapp-wm", actual: "other")), ("myapp-wm://", .invalidURL("myapp-wm://")),
            ("myapp-wm://maximize?target=window:abc", .unknownTarget("window:abc")), ("myapp-wm://maximize?target=cursor:1,nan", .unknownTarget("cursor:1,nan"))
        ] as [(String, WindowControlError)]) func aLinkIsRefusedWithThePartThatLeadsNowhere(link: String, refusal: WindowControlError)
    { #expect(throws: refusal) { try WindowControlRequest(#require(URL(string: link)), scheme: "myapp-wm") } }

    @Test(arguments: [("place/zone", "index"), ("tile/focus?direction=inward", "direction"), ("place/grid?columns=many&rows=1", "columns"), ("focus?raises=null", "raises"), ("warp-drive", "_tag")])
    func aRefusedLinkNamesTheFieldAtFault(path: String, field: String) {
        let refusal = #expect(throws: WindowControlError.self) { try WindowControlRequest(#require(URL(string: "myapp-wm://\(path)")), scheme: "myapp-wm") }
        expectNoDifference(refusal?[case: \.malformedRequest]?.field, field)
    }

    @Test func aLinkCarriesAWholeCommandAsItsValue() throws {
        let command = WindowCommand.paired(
            primary: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))), opposite: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1)))))
        let payload = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
        let url = try #require(URL(string: "desktop://command")).appending(queryItems: [URLQueryItem(name: "command", value: payload)])
        expectNoDifference(try WindowControlRequest(url, scheme: "desktop"), .execute(command: command))
    }

    @Test(arguments: [
        (#"{"execute":{"command":{"_tag":"tile","action":"balance"}}}"#, WindowControlRequest.execute(command: .tile(.balance))), (#"{"query":{"kind":"windows"}}"#, .query(kind: .windows)),
        (#"{"query":{}}"#, .query()), (#"{"query":{"kind":null}}"#, .query()), (#"{"observe":{}}"#, .observe()),
        (#"{"execute":{"command":{"_tag":"tile","action":"balance"},"target":null,"modifiers":null}}"#, .execute(command: .tile(.balance))),
        (#"{"execute":{"command":{"_tag":"focus"}}}"#, .execute(command: .focus())), (#"{"execute":{"command":{"_tag":"focus","raises":false}}}"#, .execute(command: .focus(raises: false)))
    ]) func aMessageThatLeavesAFieldOutTakesItsDefault(payload: String, expected: WindowControlRequest) throws {
        expectNoDifference(try JSONDecoder().decode(WindowControlRequest.self, from: Data(payload.utf8)), expected)
    }

    // --- [COMMANDS]

    @Test func aLinkReachesEachCommandOfTheCatalogByItsName() throws {
        let offered = WindowCommandEntityQuery().allEntities()
        let reached = try offered.map { entity in try WindowControlRequest(#require(URL(string: "myapp-wm://\(entity.id)")), scheme: "myapp-wm") }
        expectNoDifference(reached, offered.map { entity in WindowControlRequest.execute(command: entity.command) })
    }

    @Test(arguments: [("fill empty", ["fill"]), ("MACOS CENTER", ["macos-center"]), ("warp", [])] as [(String, [String])]) func aSearchFindsCommandsByWordsOfTheirTitle(text: String, found: [String]) {
        expectNoDifference(WindowCommandEntityQuery().entities(matching: text).map(\.id), found)
    }

    private static let namedPresetCases: [(String, CGRect)] = [
        ("center-two-thirds", CGRect(x: 120, y: 0, width: 480, height: 600)), ("top-right-third", CGRect(x: 240, y: 0, width: 480, height: 300)),
        ("bottom-center-left-eighth", CGRect(x: 180, y: 300, width: 180, height: 300)), ("middle-center-right-twelfth", CGRect(x: 360, y: 200, width: 180, height: 200)),
        ("lower-middle-left-sixteenth", CGRect(x: 0, y: 300, width: 180, height: 150))
    ]

    @Test(arguments: Self.namedPresetCases) func aNamedPresetIsTheCellItsNameSays(id: String, expected: CGRect) throws {
        let entry = try #require(PlacementPreset.catalog.first { $0.id == id })
        let placement = try #require(WindowPlacement(entry.preset.action, in: CGRect(x: 0, y: 0, width: 720, height: 600)))
        expectNoDifference(placement.frame, expected)
    }

    @Test(
        arguments: [
            (PlacementPreset.grid(cell: GridCell(columns: 3, rows: 1)).command, PlacementPreset.grid(cell: GridCell(columns: 3, rows: 1, column: 2)).command),
            (PlacementPreset.grid(cell: GridCell(columns: 2, rows: 2)).command, PlacementPreset.grid(cell: GridCell(columns: 2, rows: 2, column: 1, row: 1)).command),
            (PlacementPreset.scale(axis: .horizontal, factor: 2).command, PlacementPreset.scale(axis: .horizontal, factor: 0.5).command),
            (.place(.grid(GridCell(columns: 3, rows: 2, columnSpan: 2))), .place(.grid(GridCell(columns: 3, rows: 2, column: 1, row: 1, columnSpan: 2)))),
            (.tile(.focus(direction: .up)), .tile(.focus(direction: .down))), (.strip(.moveColumn(offset: 3)), .strip(.moveColumn(offset: -3))), (.space(.next), .space(.previous)),
            (.stash(edge: .left), .unstash(edge: .left))
        ] as [(WindowCommand, WindowCommand)]) func theOppositeOfAnOppositeIsTheCommandItself(command: WindowCommand, opposite: WindowCommand)
    { expectNoDifference([command.opposite, opposite.opposite], [opposite, command]) }
}
