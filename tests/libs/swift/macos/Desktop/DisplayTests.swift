internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import PropertyBased
internal import Tagged
internal import Testing

// --- [DOUBLES] -------------------------------------------------------------------------

private final class StoredDefaults: UserDefaults {
    private let stored: [String: Bool]

    init?(_ stored: [String: Bool] = [:]) {
        self.stored = stored
        super.init(suiteName: nil)
    }

    override func object(forKey name: String) -> Any? { stored[name] }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplayTests {
    private static let pair = ([(2, 1920), (1, 0)] as [(CGDirectDisplayID, Int)]).map { id, x in
        Display(unobstructed: .init(id: Display.ID(rawValue: id), bounds: CGRect(x: x, y: 0, width: 1920, height: 1080)))
    }
    private static let menuBarDisplay = Display(configuration: .init(id: 3, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 30, width: 1440, height: 870))

    // --- [SYSTEM_TILING]

    @Test func settingsNobodyChangedMeanMacOSAnswersEveryEdgeItself() throws {
        let untouched = try #require(StoredDefaults())
        let tiling = Display.SystemTiling(windowManager: untouched, dock: untouched, spaces: untouched)
        expectNoDifference(tiling, [.edges, .top, .optionKey, .missionControlAtTop])
    }

    @Test func displaysSharingOneSpaceTurnTilingOffAndLeaveMissionControl() throws {
        let (untouched, shared) = (try #require(StoredDefaults()), try #require(StoredDefaults(["spans-displays": true])))
        let tiling = Display.SystemTiling(windowManager: untouched, dock: untouched, spaces: shared)
        expectNoDifference(tiling, .missionControlAtTop)
    }

    @Test(arguments: [
        ("EnableTilingByEdgeDrag", Display.SystemTiling.edges), ("EnableTopTilingByEdgeDrag", .top), ("EnableTilingOptionAccelerator", .optionKey),
        ("enterMissionControlByTopWindowDrag", .missionControlAtTop)
    ]) func eachSettingTurnedOffTakesItsOwnAnswerAlone(key: String, option: Display.SystemTiling) throws {
        let (changed, untouched) = (try #require(StoredDefaults([key: false])), try #require(StoredDefaults()))
        let tiling = Display.SystemTiling(windowManager: changed, dock: changed, spaces: untouched)
        expectNoDifference(tiling, Display.SystemTiling([.edges, .top, .optionKey, .missionControlAtTop]).subtracting(option))
    }

    // --- [STEPS]

    @Test func clockwiseDisplayOrderCrossesAnExteriorGapBeforeEnteringTheCenter() throws {
        let size = CGSize(width: 1920, height: 1080)
        let displays = (0..<9).map { index in
            let column = index % 3
            let row = index / 3
            let x = column == 2 && row < 2 ? 4600 : column * 1920
            return Display(unobstructed: .init(id: Display.ID(rawValue: CGDirectDisplayID(index + 1)), bounds: CGRect(origin: CGPoint(x: x, y: row * 1080), size: size), isMain: index == 0))
        }
        let first = try #require(displays.first { display in display.id == 1 })
        let ordered = sequence(first: first) { current in displays.reversed().display(.next, from: current.id) }.prefix(displays.count).map(\.id)
        expectNoDifference(ordered, [1, 2, 3, 6, 9, 8, 7, 4, 5])
    }

    @Test(arguments: [DisplaySelector.Order.rows, .clockwise]) func stepsReachEveryDisplayAndTheOppositeStepReturns(order: DisplaySelector.Order) async {
        await propertyCheck(
            input: Gen.int(in: 0...999).array(of: 1...9),
            perform: { codes in
                let displays = codes.enumerated().map { index, code in
                    let (column, row, taller) = (code % 4, code / 4 % 4, code % 3)
                    return Display(unobstructed: .init(id: Display.ID(rawValue: UInt32(index + 1)), bounds: CGRect(x: column * 800, y: row * 600, width: 800, height: 300 + taller * 150)))
                }
                let visited = sequence(first: displays[0]) { current in displays.display(.next, from: current.id, order: order) }.prefix(displays.count)
                expectNoDifference(Set(visited.map(\.id)), Set(displays.map(\.id)))
                let returned = displays.compactMap { display in displays.display(.next, from: display.id, order: order) }.compactMap { next in displays.display(.previous, from: next.id, order: order)
                }
                expectNoDifference(returned.map(\.id), displays.map(\.id))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            (.next, 1, true, 2), (.next, 2, false, nil), (.next, 2, true, 1), (.previous, 2, true, 1), (.previous, 1, false, nil), (.previous, 1, true, 2), (.direction(direction: .right), 1, true, 2),
            (.direction(direction: .right), 2, false, nil), (.direction(direction: .right), 2, true, 1), (.next, 9, true, nil), (.direction(direction: .right), 9, true, nil)
        ] as [(DisplaySelector, Display.ID, Bool, Display.ID?)]) func aStepPastTheLastDisplayComesRoundOnlyWhereItMayWrap(
            selector: DisplaySelector, origin: Display.ID, wraps: Bool, expected: Display.ID?
        )
    { expectNoDifference(Self.pair.display(selector, from: origin, wraps: wraps)?.id, expected) }

    @Test(arguments: [
        Display.Configuration(id: 1, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080), isAsleep: true), .init(id: 1, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080), isOnline: false),
        .init(id: 1, bounds: CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 1080))
    ]) func aDisplayNobodyCanLookAtIsNeverChosen(unusable: Display.Configuration) {
        let displays = [Display(unobstructed: unusable), Display(unobstructed: .init(id: 2, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080)))]
        let selectors: [DisplaySelector] = [.next, .direction(direction: .right), .index(slot: 2)]
        expectNoDifference(selectors.compactMap { selector in displays.display(selector, from: 2, wraps: false)?.id }, [])
        expectNoDifference(displays.display(holding: unusable.bounds), nil)
    }

    @Test(
        arguments: [
            (CGRect(x: 1800, y: 100, width: 1200, height: 500), 2), (CGRect(x: 800, y: 100, width: 1200, height: 500), 1), (CGRect(x: 3840, y: 0, width: 100, height: 100), nil), (.zero, nil),
            (.infinite, nil), (CGRect(x: Double.nan, y: 0, width: 100, height: 100), nil)
        ] as [(CGRect, Display.ID?)]) func aWindowIsHeldByTheDisplayShowingMostOfIt(frame: CGRect, expected: Display.ID?)
    { expectNoDifference(Self.pair.display(holding: frame)?.id, expected) }

    // --- [EDGES]

    @Test(
        arguments: [
            (CGPoint(x: 720, y: 10), CGRect(x: 0, y: 30, width: 1440, height: 870)), (CGPoint(x: 1439, y: 1), CGRect(x: 720, y: 30, width: 720, height: 435)),
            (CGPoint(x: 1439, y: 465), CGRect(x: 720, y: 30, width: 720, height: 870)), (CGPoint(x: 1439, y: 899), CGRect(x: 720, y: 465, width: 720, height: 435)),
            (CGPoint(x: 720, y: 899), CGRect(x: 0, y: 465, width: 1440, height: 435)), (CGPoint(x: 1, y: 870), CGRect(x: 0, y: 465, width: 720, height: 435)), (CGPoint(x: 720, y: 465), nil)
        ] as [(CGPoint, CGRect?)]) func aWindowDraggedToAnEdgeOrACornerFillsThatPartBelowTheMenuBar(cursor: CGPoint, frame: CGRect?)
    { expectNoDifference(EdgeSnap(at: cursor, on: Self.menuBarDisplay)?.frame, frame) }

    @Test func anEdgeLeftOutOfThePolicySnapsNothing() {
        let policy = EdgeSnap.Policy(edges: [.left, .right, .down])
        expectNoDifference([CGPoint(x: 720, y: 10), CGPoint(x: 1, y: 465)].map { cursor in EdgeSnap(at: cursor, on: Self.menuBarDisplay, policy: policy)?.edge }, [nil, .left])
    }

    // --- [SCREENS]

    @Test(arguments: [
        (CGRect(x: 1512, y: -458, width: 2560, height: 1440), CGRect(x: 1512, y: -458, width: 2560, height: 1409)),
        (CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: 0, y: 0, width: 2560, height: 1409)), (CGRect(x: 0, y: 0, width: 1920, height: 1080), CGRect(x: 0, y: 0, width: 1920, height: 1049))
    ]) func theFreeAreaKeepsItsMarginsWhileAppKitStillReportsTheOldPlaceOrSize(frame: CGRect, visibleFrame: CGRect) {
        let main = Display.Configuration(id: 2, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), isMain: true)
        expectNoDifference(main.display(frame: frame, visibleFrame: visibleFrame)?.usableBounds, CGRect(x: 0, y: 31, width: 2560, height: 1409))
    }

    @Test func theNotchAndTheFreeAreaMoveFromTheScreenOfAppKitIntoTheBoundsOfTheDisplay() throws {
        let configuration = Display.Configuration(id: 1, bounds: CGRect(x: 100, y: 50, width: 1512, height: 982))
        let frame = CGRect(x: -1512, y: 200, width: 1512, height: 982)
        let areas = (left: CGRect(x: -1512, y: 1150, width: 663, height: 32), right: CGRect(x: -663, y: 1150, width: 663, height: 32))
        let display = try #require(configuration.display(frame: frame, visibleFrame: CGRect(x: -1512, y: 270, width: 1512, height: 880), safeAreaInsets: PaddingInsets(top: 32), besideNotch: areas))
        expectNoDifference(display.usableBounds, CGRect(x: 100, y: 82, width: 1512, height: 880))
        expectNoDifference(display.notch, CGRect(x: 763, y: 50, width: 186, height: 32))
    }

    // --- [MENU_BAR]

    @Test(
        arguments: [(500, 1300, 763..<949, [500..<763, 949..<1300]), (900, 1300, 763..<949, [949..<1300]), (500, 800, 763..<949, [500..<763]), (500, 1300, nil, [500..<1300]), (1400, 1300, nil, [])]
            as [(Double, Double, Range<Double>?, [Range<Double>])]) func theMenuBarIsFreeBetweenItsItemsExceptBehindTheNotch(
            left: Double, right: Double, notch: Range<Double>?, expected: [Range<Double>]
        )
    { expectNoDifference(MenuBarClearance(displayID: 1, menuBarHeight: 32, leftOccupiedMaxX: left, rightOccupiedMinX: right, notch: notch).clearSpans, expected) }

    @Test(arguments: [(300, 300..<763), (500, 949..<1300)] as [(Double, Range<Double>)]) func theWiderSideOfTheNotchIsOffered(left: Double, expected: Range<Double>) {
        expectNoDifference(MenuBarClearance(displayID: 1, menuBarHeight: 32, leftOccupiedMaxX: left, rightOccupiedMinX: 1300, notch: 763..<949).clearSpan, expected)
    }
}
