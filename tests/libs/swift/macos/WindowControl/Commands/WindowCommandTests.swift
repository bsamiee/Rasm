internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowCommandTests {
    private static let requests: [(String, WindowControlRequest)] = [
        ("left-half", .execute(command: .place(.frame(by: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 1)))))),
        ("left-half?modifiers=Shift,control", .execute(command: .place(.frame(by: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 1)))), modifiers: [.shift, .control])),
        ("fill?target=cursor:120,340", .execute(command: .place(.frame(by: .fill(avoiding: []))), target: .underCursor(point: CGPoint(x: 120, y: 340)))),
        ("left-half?target=cursor", .execute(command: .place(.half(.left)), target: .underCursor())),
        ("place/frame/move?delta=[40,-20]&target=frontmost", .execute(command: .place(.frame(by: .move(delta: CGVector(dx: 40, dy: -20)))), target: .frontmost)),
        (#"place/frame/resize?edges=["right"]&delta=[80,0]&pinThreshold=10"#, .execute(command: .place(.frame(by: .resize(edges: [.right], delta: CGVector(dx: 80, dy: 0), pinThreshold: 10))))),
        ("place/grid?columns=3&column=1", .execute(command: .place(.grid(GridCell(columns: 3, rows: 1, column: 1))))),
        ("place/grid?columns=3&rows=2&column=1&columnSpan=2", .execute(command: .place(.grid(GridCell(columns: 3, rows: 2, column: 1, columnSpan: 2))))),
        ("place/grid?columns=0&rows=4&row=2&rowSpan=9", .execute(command: .place(.grid(GridCell(columns: 1, rows: 4, row: 2, rowSpan: 2))))),
        ("system?command=tile&layout=halves&first=down", .execute(command: .system(.tile(.halves(first: .down))))),
        ("system?command=tile&layout=quarter&corner=topRight", .execute(command: .system(.tile(.quarter(corner: .topRight))))),
        ("arrange-right-and-quarters", .execute(command: .system(.tile(.halfAndQuarters(first: .right))))), ("display/index?slot=12", .execute(command: .display(.index(slot: 12)))),
        ("space/next", .execute(command: .space(.next))), ("arrange/tile?lineLength=3&direction=down", .execute(command: .arrange(.tile(lineLength: 3, direction: .down)))),
        ("tile/focus?direction=left", .execute(command: .tile(.focus(direction: .left)))),
        ("space/direction?direction=up&columns=3", .execute(command: .space(.direction(direction: .up, columns: 3)))),
        ("window-space-down", .execute(command: .moveToSpace(.direction(direction: .down)))),
        ("tile-left?target=windows:77,78", .execute(command: .system(.tile(.half(edge: .left))), target: .windows(ids: [77, 78]))), ("arrange/cascade", .execute(command: .arrange(.cascade(.init())))),
        ("arrange/cascade?offset=[4,8]", .execute(command: .arrange(.cascade(.init(offset: CGVector(dx: 4, dy: 8)))))),
        (#"strip/resizeColumn?size={"_tag":"fillRemaining"}"#, .execute(command: .strip(.resizeColumn(size: .fillRemaining)))),
        ("workspace/switchTo?slot=2", .execute(command: .workspace(.switchTo(slot: 2)))), ("workspace/applyNamed?name=Studio", .execute(command: .workspace(.applyNamed(name: "Studio")))),
        ("workspace/applyNamed?name=2024", .execute(command: .workspace(.applyNamed(name: "2024")))), ("system?command=close", .execute(command: .system(.close))),
        ("execute/place/zoneSpan?start=0&end=2&target=window:42", .execute(command: .place(.zoneSpan(start: 0, end: 2)), target: .window(id: 42))),
        ("command/hideAtEdge?edge=left&target=app:com.example.Notes", .execute(command: .hideAtEdge(edge: .left), target: .application(bundleID: "com.example.Notes"))),
        ("hide-at-top-edge", .execute(command: .hideAtEdge(edge: .up))), ("restore-from-bottom-edge", .execute(command: .restoreFromEdge(edge: .down))),
        ("restoreFromEdge", .execute(command: .restoreFromEdge())), ("query/edgeHidden", .query(kind: .edgeHidden)), ("query", .query()), ("query/windows", .query(kind: .windows)),
        ("focus", .execute(command: .focus())), ("focus?raises=false", .execute(command: .focus(raises: false))),
        ("moveToSpace/next?target=window:42", .execute(command: .moveToSpace(.next), target: .window(id: 42)))
    ]

    private static let namedPresetCases: [(String, CGRect)] = [
        ("center-two-thirds", CGRect(x: 120, y: 0, width: 480, height: 600)), ("top-right-third", CGRect(x: 240, y: 0, width: 480, height: 300)),
        ("bottom-center-left-eighth", CGRect(x: 180, y: 300, width: 180, height: 300)), ("middle-center-right-twelfth", CGRect(x: 360, y: 200, width: 180, height: 200)),
        ("lower-middle-left-sixteenth", CGRect(x: 0, y: 300, width: 180, height: 150))
    ]

    // --- [REQUESTS]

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
            primary: .place(.frame(by: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 1)))), opposite: .place(.frame(by: .region(rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 1)))))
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

    @Test func selectingNamedCommandsKeepsRequestOrderIncludingRepeatedActions() {
        let selected = WindowCommandEntityQuery().entities(for: ["right-half", "missing", "left-half", "right-half"])
        expectNoDifference(selected.map(\.command), [.place(.half(.right)), .place(.half(.left)), .place(.half(.right))])
    }

    @Test(arguments: [("fill empty", ["fill"]), ("MACOS CENTER", ["macos-center"]), ("warp", [])] as [(String, [String])]) func aSearchFindsCommandsByWordsOfTheirTitle(text: String, found: [String]) {
        expectNoDifference(WindowCommandEntityQuery().entities(matching: text).map(\.id), found)
    }

    @Test(arguments: Self.namedPresetCases) func aNamedPresetIsTheCellItsNameSays(id: String, expected: CGRect) throws {
        let entry = try #require(WindowAction.presets.first { $0.id == id })
        let placement = try #require(WindowPlacement(entry.action, in: CGRect(x: 0, y: 0, width: 720, height: 600)))
        expectNoDifference(placement.frame, expected)
    }

    @Test func thePresetCatalogUsesTheRequestedInsetAndSidebarWidth() throws {
        let catalog = WindowAction.catalog(inset: .uniform(0.46875), sidebar: 0.375)
        let inset = try #require(catalog.first { $0.id == "almost-maximize" })
        let sidebar = try #require(catalog.first { $0.id == "right-sidebar" })
        expectNoDifference(inset.action, .region(rect: CGRect(x: 0.46875, y: 0.46875, width: 0.0625, height: 0.0625)))
        expectNoDifference(sidebar.action, .region(rect: CGRect(x: 0.625, y: 0, width: 0.375, height: 1)))
    }

    @Test(arguments: [("top-right", "Top Right Quarter"), ("center-two-thirds", "Center Two Thirds"), ("macos-center", "macOS Center"), ("fill", "Fill Empty Space")]) func aPresetPresentsItsOwnName(
        id: String, title: String
    ) { expectNoDifference(WindowCommandEntity.catalog[id: id]?.title, title) }

    @Test(
        arguments: [
            (.place(.frame(by: .grid(cell: GridCell(columns: 3)))), .place(.frame(by: .grid(cell: GridCell(columns: 3, column: 2))))),
            (.place(.frame(by: .grid(cell: GridCell(columns: 2, rows: 2)))), .place(.frame(by: .grid(cell: GridCell(columns: 2, rows: 2, column: 1, row: 1))))),
            (.place(.frame(by: .scale(factors: CGSize(width: 2, height: 1)))), .place(.frame(by: .scale(factors: CGSize(width: 0.5, height: 1))))),
            (.place(.grid(GridCell(columns: 3, rows: 2, columnSpan: 2))), .place(.grid(GridCell(columns: 3, rows: 2, column: 1, row: 1, columnSpan: 2)))),
            (.tile(.focus(direction: .up)), .tile(.focus(direction: .down))), (.strip(.moveColumn(offset: 3)), .strip(.moveColumn(offset: -3))), (.space(.next), .space(.previous)),
            (.hideAtEdge(edge: .left), .restoreFromEdge(edge: .left)), (.system(.minimize), .system(.unminimize)), (.system(.fullscreen), .system(.fullscreen))
        ] as [(WindowCommand, WindowCommand)]) func theOppositeOfAnOppositeIsTheCommandItself(command: WindowCommand, opposite: WindowCommand)
    { expectNoDifference([command.descriptor.opposite, opposite.descriptor.opposite], [opposite, command]) }

    @Test func everyCommandOfTheCatalogHasANameOfItsOwnAndASymbolTheSystemDraws() {
        let offered = WindowCommandEntity.catalog
        expectNoDifference([Set(offered.map(\.id)).count, Set(offered.map(\.title)).count], [offered.count, offered.count])
        expectNoDifference(offered.filter { entity in NSImage(systemSymbolName: entity.command.descriptor.symbol, accessibilityDescription: nil) == nil }.map(\.id), [])
    }

    @Test(
        arguments: [
            (.place(.half(.left)), "left-half"), (.display(.direction(direction: .up)), "display-up"), (.system(.minimizeOthers), "minimize-others"), (.display(.index(slot: 3)), nil),
            (.place(.grid(GridCell(columns: 2, rows: 1))), nil)
        ] as [(WindowCommand, String?)]) func aCommandIsInTheCatalogUnderOneName(command: WindowCommand, id: String?)
    { expectNoDifference(command.descriptor.entity?.id, id) }

    @Test(arguments: [(.left, "rectangle.lefthalf.filled"), (.right, "rectangle.righthalf.filled"), (.up, "rectangle.tophalf.filled"), (.down, "rectangle.bottomhalf.filled")] as [(Direction, String)])
    func aHalfIsDrawnAsTheSideItFills(side: Direction, symbol: String) { expectNoDifference(WindowCommand.place(.half(side)).descriptor.symbol, symbol) }

    @Test func numberedDestinationsRemainEditableOutsideTheNamedCatalog() throws {
        let display = WindowCommand.display(.direction(direction: .right)).descriptor
        let numbered = try #require(display.choices.last)
        expectNoDifference(numbered.command, .display(.index(slot: 1)))
        expectNoDifference(String(localized: numbered.title), "By number")
        let choices: [WindowCommand] = [.display(.next), .display(.previous)] + Direction.allCases.map { .display(.direction(direction: $0)) }
        expectNoDifference(numbered.command.descriptor.choices.map(\.command), choices + [numbered.command])
        let space = WindowCommand.moveToSpace(.index(slot: 17)).descriptor
        let directions = Direction.allCases.map { WindowCommand.moveToSpace(.direction(direction: $0)) }
        expectNoDifference(space.choices.map(\.command), [.moveToSpace(.next), .moveToSpace(.previous)] + directions + [.moveToSpace(.index(slot: 17))])
        expectNoDifference(space.choices.last.map { String(localized: $0.title) }, "By number")
        #expect(space.entity == nil)
        let navigation = WindowCommand.space(.next).descriptor
        let destinations = Direction.allCases.map { WindowCommand.space(.direction(direction: $0)) }
        expectNoDifference(navigation.choices.map(\.command), [.space(.next), .space(.previous)] + destinations + [.space(.index(slot: 1))])
        let named = try #require(WindowCommand.switcher(.open()).descriptor.choices.first { $0.command == .switcher(.open()) })
        expectNoDifference(String(localized: named.title), "Open Window Switcher")
    }

    @Test func aNumberMeansColumnsForALayoutAndASlotForADestination() {
        let columns = WindowCommand.space(.direction(direction: .down, columns: 3)).descriptor
        expectNoDifference(String(localized: columns.indexTitle), "Columns")
        expectNoDifference([Direction.right, .down].map { direction in String(localized: WindowCommand.arrange(.tile(direction: direction)).descriptor.indexTitle) }, ["Columns", "Rows"])
        expectNoDifference(String(localized: WindowCommand.display(.index(slot: 3)).descriptor.indexTitle), "Number")
    }

    @Test func targetChoicesFollowTheCommandThatConsumesTheInput() {
        let lead = WindowCommand.system(.tile(.quarters))
        let layout = WindowCommand.arrange(.reverse)
        let pair = WindowCommand.paired(primary: lead, opposite: layout)
        let group = WindowTarget.windows(ids: [42, 17])
        expectNoDifference(pair.descriptor.targeting, .lead)
        #expect(pair.requiresTargetWindow())
        #expect(!pair.requiresTargetWindow(shiftHeld: true))
        #expect(lead.descriptor.targeting?.retaining(group) == nil)
        expectNoDifference(lead.descriptor.targeting?.retaining(.windows(ids: [42])), .window(id: 42))
        expectNoDifference(layout.descriptor.targeting?.retaining(group), group)
        #expect(layout.descriptor.targeting?.retaining(.focused) == nil)
        expectNoDifference(WindowCommand.system(.minimize).descriptor.targeting?.retaining(group), group)
        #expect(WindowCommand.space(.next).descriptor.targeting == nil)
    }

    @Test func applicationPlacementKeepsTheSavedGridInsteadOfOfferingAnotherGrid() {
        let saved = WindowCommand.Placement.grid(GridCell(columns: 5, rows: 3, column: 2, rowSpan: 2))
        let grid = GridCell(columns: 2, rows: 2)
        expectNoDifference(saved.choices(in: grid), WindowCommand.Placement.presets + [saved])
        expectNoDifference(WindowCommand.Placement.zone(index: 2).choices(in: grid), WindowCommand.Placement.presets + [.grid(grid), .zone(index: 2)])
    }

    @Test(arguments: [(.left, 4), (.right, 6), (.up, 2), (.down, 8)] as [(Direction, SpaceRecord.ID)]) func aSpaceGridMovesFromTheSourceOnItsDisplay(direction: Direction, expected: SpaceRecord.ID) {
        let display = UUID()
        let records = (1...8).map { ZoneSurfaceKey(displayUUID: display, spaceID: .init(rawValue: UInt64($0))) }
        let choice = SpaceSelector.direction(direction: direction, columns: 3)
        expectNoDifference(choice.nativeTarget(from: records[4], among: records), .spaceID(expected))
        expectNoDifference(WindowCommand.space(choice).descriptor.opposite, .space(.direction(direction: direction.opposite, columns: 3)))
        #expect(SpaceSelector.direction(direction: .right, columns: 3).nativeTarget(from: records[2], among: records) == nil)
    }

    @Test func editingAGridKeepsItsDisplaySelectionsAndEdgeSpacing() throws {
        let display = UUID()
        let margins = PaddingInsets(top: 11, bottom: 17, left: 5, right: 19)
        let gaps = PaddingInsets(top: 2, bottom: 6, left: 4, right: 8)
        let override = GridCell(columns: 6, rows: 4, column: 1, row: 1, columnSpan: 4, rowSpan: 2)
        var command = WindowCommand.place(.grid(GridCell(), displays: [display: override], margins: margins, gaps: gaps))
        let changed = GridCell(columns: 5, rows: 7, column: 2, row: 3)
        command.grid = changed
        expectNoDifference(command, .place(.grid(changed, displays: [display: override], margins: margins, gaps: gaps)))
        expectNoDifference(command.descriptor.opposite, .place(.grid(changed.opposite, displays: [display: override.opposite], margins: margins, gaps: gaps)))
        expectNoDifference(try JSONDecoder().decode(WindowCommand.self, from: JSONEncoder().encode(command)), command)
        let target = CGRect(x: 0, y: 0, width: 600, height: 400)
        let proposed = WindowPlacement(region: override.region, in: target, gaps: gaps)
        expectNoDifference(proposed.frame, CGRect(x: 102, y: 101, width: 394, height: 196))
    }

    @Test func aPairKeepsItsOwnIdentityAndDirectionOfExecution() {
        let command = WindowCommand.paired(primary: .place(.half(.left)), opposite: .system(.tile(.quarters)))
        let descriptor = command.descriptor
        expectNoDifference(descriptor.symbol, "rectangle.lefthalf.filled")
        expectNoDifference(descriptor.opposite, .system(.tile(.quarters)))
        #expect(descriptor.entity == nil)
        #expect(descriptor.side == nil)
    }

    @Test(arguments: [WindowCommand.place(.frame(by: .fill(avoiding: []))), .place(.frame(by: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 1)), name: "Review"))])
    func changingTheSideOfAnUnrelatedPlacementKeepsItsFrame(command: WindowCommand) {
        var edited = command
        edited.side = .right
        expectNoDifference(edited, command)
    }

    @Test(arguments: [WindowCommand.arrange(.tile(lineLength: 4)), .switcher(.open(slot: 6)), .moveToSpace(.index(slot: 4)), .place(.zone(index: 2))])
    func anEditorCanReselectTheCurrentValueExactlyOnce(command: WindowCommand) { expectNoDifference(command.descriptor.choices.map(\.command).filter { $0 == command }, [command]) }

    @Test(
        arguments: [
            ("left-and-right", .halves(first: .left)), ("right-and-left", .halves(first: .right)), ("top-and-bottom", .halves(first: .up)), ("bottom-and-top", .halves(first: .down)),
            ("left-and-quarters", .halfAndQuarters(first: .left)), ("right-and-quarters", .halfAndQuarters(first: .right)), ("top-and-quarters", .halfAndQuarters(first: .up)),
            ("bottom-and-quarters", .halfAndQuarters(first: .down)), ("quarters", .quarters)
        ] as [(String, SystemWindowAction.Tiling)]) func theWindowMenuArrangesTheFrontWindowFirst(name: String, layout: SystemWindowAction.Tiling) throws
    {
        let entry = try #require(WindowCommandEntityQuery().entities(for: ["arrange-\(name)"]).first)
        expectNoDifference(entry.command, .system(.tile(layout)))
        expectNoDifference(try WindowCommand(path: [entry.id]), entry.command)
    }

    @Test func aThreeWindowArrangementChangesWhichHalfTheFrontWindowOccupies() {
        var command = WindowCommand.system(.tile(.halfAndQuarters(first: .left)))
        command.side = .down
        expectNoDifference(command, .system(.tile(.halfAndQuarters(first: .down))))
        expectNoDifference(command.descriptor.symbol, "inset.filled.topleft.topright.bottomhalf.rectangle")
        expectNoDifference(command.descriptor.opposite, .system(.tile(.halfAndQuarters(first: .up))))
    }

    // --- [GRID]

    @Test func aSavedGridFitsItsDisplayBeforeItBecomesACommand() throws {
        let data = Data(#"{"columns":-1,"rows":4,"column":6,"row":1,"columnSpan":0,"rowSpan":99}"#.utf8)
        var cell = try JSONDecoder().decode(GridCell.self, from: data)
        expectNoDifference(cell.dimensions, SIMD2(1, 4))
        expectNoDifference(cell.origin, SIMD2(0, 1))
        expectNoDifference(cell.span, SIMD2(1, 3))
        expectNoDifference(cell.region, CGRect(x: 0, y: 0.25, width: 1, height: 0.75))
        cell.dimensions = SIMD2(4, 1)
        cell.span = SIMD2(.max, .min)
        expectNoDifference(cell.region, CGRect(x: 0, y: 0, width: 1, height: 1))
        expectNoDifference(try JSONDecoder().decode(GridCell.self, from: JSONEncoder().encode(cell)), cell)
    }

    @Test func movingKeepsTheWholeSpanAndAdjacencyRequiresASharedEdge() throws {
        let cell = GridCell(columns: 6, rows: 4, column: 1, row: 1, columnSpan: 2, rowSpan: 2)
        let neighbor = try #require(cell.adjacent(.right))
        expectNoDifference(neighbor.origin, SIMD2(3, 1))
        expectNoDifference(neighbor.span, SIMD2(2, 2))
        #expect(cell.contains(SIMD2(2, 2)))
        #expect(!cell.contains(neighbor.origin))
        #expect(cell.isAdjacent(to: neighbor))
        #expect(cell.isAdjacent(to: GridCell(columns: 6, rows: 4, column: 3, row: 2)))
        #expect(!cell.isAdjacent(to: GridCell(columns: 6, rows: 4, column: 3, row: 3)))
        #expect(!cell.isAdjacent(to: GridCell(columns: 7, rows: 4, column: 3, row: 2)))
        #expect(cell.adjacent(.up) == nil)
        expectNoDifference(cell.moved(.up)?.origin, SIMD2(1, 0))
        #expect(cell.moved(.left, by: .min) == nil)
        #expect(cell.moved(.right, by: .max) == nil)
    }

    @Test func theLastGridCellReflectsWithoutOverflow() {
        let last = GridCell(columns: .max, rows: .max, column: .max, row: .max, columnSpan: .max, rowSpan: .max)
        expectNoDifference(last.origin, SIMD2(repeating: Int.max - 1))
        expectNoDifference(last.span, SIMD2(repeating: 1))
        expectNoDifference(last.opposite.origin, .zero)
        expectNoDifference(last.opposite.opposite, last)
        #expect(last.moved(.down) == nil)
    }

    @Test func aCellSelectsEachOccupiedZoneOnceInReadingOrder() {
        let grid = GridZoneModel(rowWeights: [1, 2], columnWeights: [1, 2, 1], cellZones: [[0, 1, 1], [2, 3, -1]])
        let cell = GridCell(columns: 3, rows: 2, column: 1, columnSpan: 2, rowSpan: 2)
        expectNoDifference(cell.zones(in: grid), [1, 3])
        #expect(GridCell(columns: 2, rows: 2).zones(in: grid) == nil)
    }

    @Test func gridTitlesDistinguishTheSameCoordinatesOnDifferentDisplays() {
        let half = WindowCommand.place(.grid(GridCell(columns: 2))).descriptor
        let third = WindowCommand.place(.grid(GridCell(columns: 3))).descriptor
        #expect(String(localized: half.title) != String(localized: third.title))
        expectNoDifference(half.symbol, "rectangle.lefthalf.filled")
        expectNoDifference(half.opposite?.descriptor.symbol, "rectangle.righthalf.filled")
        expectNoDifference(third.symbol, "inset.filled.leftthird.rectangle")
    }

    @Test func aNamedGridUsesItsExactOppositeEvenWhenThirdsRound() {
        let right = WindowAction.grid(cell: GridCell(columns: 3, column: 2))
        expectNoDifference(right.catalogEntry?.id, "right-third")
        expectNoDifference(right.opposite?.catalogEntry?.id, "left-third")
        expectNoDifference(right.opposite?.opposite, right)
    }

    @Test func aligningACellWithACornerPreservesItsSpan() {
        let cell = GridCell(columns: 5, rows: 3, columnSpan: 2, rowSpan: 2)
        expectNoDifference(cell.aligned(to: .bottomRight).origin, SIMD2(3, 1))
        expectNoDifference(cell.aligned(to: .topRight).opposite, cell.aligned(to: .bottomLeft))
        expectNoDifference(cell.aligned(to: .bottomLeft).span, SIMD2(2, 2))
    }

    // --- [EDITS]

    @Test(
        arguments: [
            (.display(.next), 3, .display(.index(slot: 3))), (.space(.index(slot: 2)), 5, .space(.index(slot: 5))), (.moveToSpace(.index(slot: 2)), nil, .moveToSpace(.next)),
            (.space(.previous), nil, .space(.previous)), (.tile(.balance), 3, .tile(.balance))
        ] as [(WindowCommand, Int?, WindowCommand)]) func aCommandGoesToTheNumberItIsGiven(command: WindowCommand, index: Int?, edited: WindowCommand)
    {
        var next = command
        next.index = index
        expectNoDifference(next, edited)
    }

    @Test(
        arguments: [
            (.place(.half(.left)), .down, .place(.half(.down))), (.tile(.swap(direction: .left)), .up, .tile(.swap(direction: .up))), (.hideAtEdge(edge: .left), .right, .hideAtEdge(edge: .right)),
            (.display(.next), .right, .display(.direction(direction: .right))), (.place(.half(.left)), nil, .place(.half(.left))), (.arrange(.cascade(.init())), .up, .arrange(.cascade(.init())))
        ] as [(WindowCommand, Direction?, WindowCommand)]) func aCommandTurnsToTheSideItIsGiven(command: WindowCommand, side: Direction?, edited: WindowCommand)
    {
        var next = command
        next.side = side
        expectNoDifference(next, edited)
    }

    @Test(arguments: [
        (GridCell(columns: 3, rows: 2, columnSpan: 3, rowSpan: 2), SIMD2(1, 1), GridCell(columns: 3, rows: 2, column: 1, row: 1, columnSpan: 2, rowSpan: 1)),
        (GridCell(columns: 3, rows: 2), SIMD2(7, -1), GridCell(columns: 3, rows: 2, column: 2, row: 0)), (GridCell(columns: 0, rows: -4), SIMD2(0, 0), GridCell(columns: 1, rows: 1))
    ]) func aGridCellStaysInsideItsGrid(cell: GridCell, origin: SIMD2<Int>, moved: GridCell) {
        var command = WindowCommand.place(.grid(cell))
        command.grid?.origin = origin
        expectNoDifference(command, .place(.grid(moved)))
    }
}
