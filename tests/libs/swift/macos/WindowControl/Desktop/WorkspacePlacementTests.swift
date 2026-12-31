internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Files
internal import Foundation
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let leftHalf = CGRect(x: 0, y: 40, width: 960, height: 1_040)
private let rightHalf = CGRect(x: 960, y: 40, width: 960, height: 1_040)
private let topLeft = CGRect(x: 0, y: 40, width: 960, height: 520)

// --- [TESTS] ---------------------------------------------------------------------------

struct WorkspacePlacementTests {
    private static let layoutID = WorkspaceLayoutSnapshot.ID(DesktopFixtures.secondaryUUID)

    // --- [PLACEMENT]

    @Test func aCaptureStoresTheZonesAWindowFills() {
        var state = DesktopFixtures.zoned([DesktopFixtures.makeWindow(id: 50, frame: leftHalf)], columns: 4)
        let stored = state.run(.workspace(.capture(name: "Coding", id: Self.layoutID))).compactMap { effect in effect[case: \.persistWorkspaceLayout] }
        expectNoDifference(stored.map { layout in layout.apps.map(\.zoneIndices) }, [[[0, 1]]])
    }

    @Test(arguments: [([2, 3], rightHalf), ([], topLeft), ([3, 4], topLeft)] as [([Int], CGRect)]) func aLayoutPutsAWindowInItsZonesOrWhereTheyAreGoneAtItsShareOfTheDisplay(
        zones: [Int], expected: CGRect
    ) {
        let app = WorkspaceAppSnapshot(bundleID: "com.example.Editor", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), zoneIndices: zones)
        expectNoDifference(applying([app]).state.windows[50]?.frame, expected)
    }

    @Test(
        arguments: [(.file(url: URL(filePath: "/tmp/guide.pdf")), .file(url: URL(filePath: "/tmp/guide.pdf"))), (nil, .appBundle(bundleID: "com.example.Docs"))]
            as [(WorkspaceLaunchTarget?, WorkspaceLaunchTarget)]) func aLayoutOpensOnlyTheAppsWithoutAWindow(target: WorkspaceLaunchTarget?, expected: WorkspaceLaunchTarget)
    {
        let apps = ["com.example.Editor", "com.example.Docs"].map { bundleID in
            WorkspaceAppSnapshot(bundleID: bundleID, displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), launchTarget: target)
        }
        expectNoDifference(applying(apps).effects.filter { effect in effect.is(\.launchTarget) }, [.launchTarget(target: expected, bundleID: "com.example.Docs")])
    }

    @Test(arguments: [(false, [1, 0, 0]), (true, [0, 1, 0])] as [(Bool, [Int])]) func aWindowThatWentElsewhereIsGivenUpAtOnce(isOvertaken: Bool, counts: [Int]) throws {
        let app = WorkspaceAppSnapshot(bundleID: "com.example.Editor", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        let applied = applying([app])
        var state = applied.state
        let written = isOvertaken ? state.run(.place(.half(.right))) : applied.effects
        let request = try #require(written.flatMap(\.writes).first)
        _ = state.settle(request, with: .applied(request.targetFrame), from: applied.state)
        let progress = try #require(state.pendingWorkspacePlacement?.progress)
        expectNoDifference([progress.placed, progress.failed, progress.pending], counts)
    }

    private func applying(_ apps: [WorkspaceAppSnapshot]) -> (effects: [DesktopEffect], state: DesktopState) {
        var state = DesktopFixtures.zoned([DesktopFixtures.makeWindow(id: 50, frame: leftHalf)], columns: 4)
        state.run(.workspace(.save(layout: WorkspaceLayoutSnapshot(id: Self.layoutID, name: "Coding", displays: state.displays, apps: apps))))
        return (state.run(.workspace(.apply(id: Self.layoutID))), state)
    }

    // --- [FILES]

    @Test(.temporaryFolder) func aLayoutIsStoredUntilItIsDeleted() async throws {
        let store = LayoutPersistence.file(directory: try TemporaryFolder.current.path)
        let layout = Self.layout(
            WorkspaceAppSnapshot(bundleID: "com.example.Studio", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1), zoneIndices: [1]))
        try await store.save(layout)
        let stored = try await store.loadAll()
        try await store.delete(layout.id)
        let remaining = try await store.loadAll()
        expectNoDifference([stored, remaining], [[layout], []])
    }

    @Test(.temporaryFolder) func aSavedLayoutFollowsADocumentThatWasRenamed() async throws {
        let folder = try TemporaryFolder.current.url
        let (draft, final) = (folder.appending(component: "draft.txt"), folder.appending(component: "final.txt"))
        try Data("text".utf8).write(to: draft)
        let store = LayoutPersistence.file(directory: try TemporaryFolder.current.path.appending("layouts"))
        let layout = Self.layout(
            WorkspaceAppSnapshot(bundleID: "com.example.Editor", displayUUID: nil, normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), launchTarget: .file(url: draft), documentURL: draft))
        try await store.save(layout)
        let unmoved = await store.located(layout)
        expectNoDifference(unmoved, layout)
        try FileManager.default.moveItem(at: draft, to: final)
        let (located, loaded) = (await store.located(layout), try await store.loadAll())
        let apps = [located, loaded.first].compactMap { layout in layout?.apps.first }
        let documents = apps.flatMap { app in [app.documentURL, app.launchTarget?.file] }.map { url in url?.resolvingSymlinksInPath() }
        expectNoDifference(documents, Array(repeating: final.resolvingSymlinksInPath(), count: 4))
    }

    @Test func aReplacementThatOnlyMissedItsFlushIsReportedAndNotRefused() throws {
        let missed = FileError.replacementCommitted("/volume/layout.json", .ioError)
        let reported = try WindowControlError.replacing("/state/layout.json") { () throws(FileError) in throw missed }
        expectNoDifference(reported, .statePersistenceFailed(path: "/volume/layout.json", cause: missed as NSError))
        let refused = FileError.system(.noSpace, at: nil)
        #expect(throws: WindowControlError.statePersistenceFailed(path: "/state/layout.json", cause: refused as NSError)) {
            try WindowControlError.replacing("/state/layout.json") { () throws(FileError) in throw refused }
        }
    }

    private static func layout(_ app: WorkspaceAppSnapshot) -> WorkspaceLayoutSnapshot { WorkspaceLayoutSnapshot(id: layoutID, name: "Studio", displays: [], apps: [app]) }
}
