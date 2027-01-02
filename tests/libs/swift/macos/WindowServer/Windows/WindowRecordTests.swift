internal import AccessibilityControl
internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import IdentifiedCollections
internal import MacOSSPI
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

private let listed: [WindowRecord] = [
    WindowRecord(id: 1, ownerPID: 10, bounds: bounds, tags: [.document], spaceIDs: [1]), WindowRecord(id: 2, ownerPID: 10, bounds: bounds, parentID: 1, tags: [.document], spaceIDs: [1]),
    WindowRecord(id: 3, ownerPID: 20, bounds: bounds, tags: [.floating], spaceIDs: [1]), WindowRecord(id: 4, ownerPID: 30, bounds: bounds, spaceIDs: [1]),
    WindowRecord(id: 5, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 12, height: 12), tags: [.document], spaceIDs: [1]),
    WindowRecord(id: 6, ownerPID: 10, bounds: bounds, tags: [.document, .minimized], spaceIDs: [1]),
    WindowRecord(id: 7, ownerPID: 10, bounds: bounds, level: CGWindowLevelForKey(.mainMenuWindow), tags: [.document], spaceIDs: [1]),
    WindowRecord(id: 8, ownerPID: 10, bounds: bounds, tags: [.document], spaceIDs: [2])
]

private let menus: [(item: AttributeValue<Element>, positioned: [Int: AccessibilityError], unpositioned: [AccessibilityError], failures: [WindowServerError]?)] = [
    (.element(id: AccessibilityClient().systemWide), [:], [], nil), (.unresolved, [1: .noSuchProcess], [], [.noSuchProcess]),
    (.malformed, [:], [.noSuchProcess], [.accessibilityResponse(.malformed), .noSuchProcess])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowRecordTests {
    private static let documents = WindowFilterPolicy(
        minSize: CGSize(width: 48, height: 48), allowedLevels: [CGWindowLevelForKey(.normalWindow)...(CGWindowLevelForKey(.mainMenuWindow) - 1)], excludedProcessNames: ["PIPAgent"],
        anyOfTags: [.document, .floating], excludeChildren: true)

    @Test(arguments: [(Self.documents, [1]), (.standard, [1, 2, 3, 4, 5])] as [(WindowFilterPolicy, [CGWindowID])]) func aPolicyAdmitsTheWindowsOfOneSpace(
        policy: WindowFilterPolicy, admitted: [CGWindowID]
    ) throws {
        let connection = try ServerConnection(transport: ServerTransport(processDisplayName: { pid, _ in pid == 20 ? "PIPAgent" : "Editor" }, windows: { _, _, _, _ in listed }))
        expectNoDifference(try connection.windows(matching: policy, in: [1]).map(\.id), admitted)
    }

    @Test func onlyTitleAndSpaceReadsRequestNativeOptions() throws(any Error) {
        let fields: [WindowRecord.Fields] = [[], .title, .spaces, [.title, .spaces], .cornerRadii]
        let options: [SLSWindowQueryFlags] = [[], .title, .spaces, [.title, .spaces], []]
        expectNoDifference(fields.map(\.queryOptions), options)
        let connection = try ServerConnection(
            transport: ServerTransport(windows: { _, _, _, _ in [WindowRecord(id: 1, ownerPID: 10, bounds: bounds, title: "Document"), WindowRecord(id: 2, ownerPID: 10, bounds: bounds)] }))
        expectNoDifference(try connection.windows(reading: [.title, .metadata]).map(\.title), ["Document", nil])
    }

    @Test func aServerThatGaveNoAnswerIsNoDesktopWithoutWindows() async throws {
        let silent = try ServerConnection(transport: ServerTransport(windowAt: { _, _ throws(WindowServerError) in throw .unanswered }))
        #expect(throws: WindowServerError.unanswered) { try silent.windows() }
        #expect(throws: WindowServerError.unanswered) { try silent.window(id: 1) }
        #expect(throws: WindowServerError.unanswered) { try silent.window(at: .zero) }
        await #expect(throws: WindowServerError.unanswered) { try await silent.statusItems() }
        expectNoDifference(try silent.windows(.ids([])), [])
        expectNoDifference(try silent.window(id: kCGNullWindowID), nil)
    }

    @Test func asksForTheSpacesOfOnlyTheWindowsListedWithoutThem() throws {
        let (requested, looked) = (Recorded<WindowRecord.Fields>(), Recorded<CGWindowID>())
        let rows: [(id: CGWindowID, spaces: [SpaceRecord.ID]?)] = [(1, [2]), (3, nil), (5, [])]
        let connection = try ServerConnection(
            transport: ServerTransport(
                windows: { _, _, _, fields in
                    requested.append(fields)
                    return rows.map { id, spaces in WindowRecord(id: id, ownerPID: 10, bounds: bounds, spaceIDs: spaces) }
                },
                windowSpaces: { _, id, _ in
                    looked.append(id)
                    return [1]
                }))
        expectNoDifference(try connection.windows(in: [1], reading: [.title]).map(\.id), [3])
        expectNoDifference(requested.elements, [[.title, .spaces]])
        expectNoDifference(looked.elements, [3])
    }

    @Test(arguments: [(8, [], 1), (0, [], nil), (9, [], nil), (8, [.ignoreEvents], nil)] as [(Int32, WindowTags, CGWindowID?)]) func aHitCountsOnlyWhileItsOwnerShowsAWindowThatTakesInput(
        owner: Int32, tags: WindowTags, struck: CGWindowID?
    ) throws {
        let record = WindowRecord(id: 1, ownerPID: 10, bounds: bounds, ownerConnection: 8, isOrderedIn: true, tags: tags)
        let connection = try ServerConnection(transport: ServerTransport(windows: { _, _, _, _ in [record] }, windowAt: { point, _ in WindowHit(id: 1, ownerConnection: owner, localPoint: point) }))
        expectNoDifference(try connection.window(at: CGPoint(x: 100, y: 100))?.id, struck)
    }

    @Test(arguments: menus) func statusItemsKeepTheReferencesThatResolved(
        item: AttributeValue<Element>, positioned: [Int: AccessibilityError], unpositioned: [AccessibilityError], failures: [WindowServerError]?
    ) throws {
        let first = AccessibilityClient().systemWide
        let field = ElementSnapshot<Element>.Field(name: .windows, observation: .value(.list(values: [.element(id: first), item])), referenceErrors: positioned)
        let sample = try ElementSnapshot(id: first, observations: [field], referenceFailures: [0: unpositioned]).menuElements
        expectNoDifference(sample.elements, [first] + (failures == nil ? [item].compactMap(\.element) : []))
        expectNoDifference(sample.failure?.errors, failures)
    }
}
