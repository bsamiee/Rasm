internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowStateTests {
    private static let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    private static let edgeGapCases: [(Direction, CGRect, CGRect, CGRect)] = [
        (.left, CGRect(x: 0, y: 30, width: 200, height: 300), CGRect(x: 0, y: 429, width: 200, height: 100), CGRect(x: 0, y: 430, width: 200, height: 100)),
        (.right, CGRect(x: 0, y: 30, width: 200, height: 300), CGRect(x: 0, y: 429, width: 200, height: 100), CGRect(x: 0, y: 430, width: 200, height: 100)),
        (.up, CGRect(x: 50, y: 0, width: 200, height: 200), CGRect(x: 349, y: 0, width: 300, height: 100), CGRect(x: 350, y: 0, width: 300, height: 100)),
        (.down, CGRect(x: 50, y: 0, width: 200, height: 200), CGRect(x: 349, y: 0, width: 300, height: 100), CGRect(x: 350, y: 0, width: 300, height: 100))
    ]

    private func stash(_ windows: EdgeHiddenWindow<Int>..., policy: EdgeHidePolicy = EdgeHidePolicy()) -> IdentifiedArrayOf<EdgeHiddenWindow<Int>> {
        windows.reduce(into: []) { stash, window in stash.hide(window, in: Self.bounds, policy: policy) }
    }

    // --- [HISTORY]

    @Test func preservesInitialFrameAcrossDisplayRetargetingAndUndoRedo() {
        let (before, after) = (CGRect(x: 100, y: 100, width: 400, height: 500), CGRect(x: 0, y: 0, width: 500, height: 1000))
        var history = WindowHistory(from: before, in: Self.bounds)
        history.record(after)
        expectNoDifference(history.initialFrame(in: CGRect(x: 1000, y: 0, width: 2000, height: 1000)), CGRect(x: 1200, y: 100, width: 800, height: 500))
        expectNoDifference(history.undo(), before)
        expectNoDifference(history.redo(), after)
        expectNoDifference(history.redo(), nil)
    }

    @Test func historyDiscardsOldestUndoWhenPolicyCapacityIsReached() {
        let frames = [10, 100, 200, 300].map { x in CGRect(x: x, y: 20, width: 300, height: 400) }
        var history = WindowHistory(from: frames[0], in: Self.bounds, depth: 2)
        frames.dropFirst().forEach { frame in history.record(frame) }
        expectNoDifference([history.undo(), history.undo(), history.undo()], [frames[2], frames[1], nil])
        expectNoDifference(history.initialFrame(in: Self.bounds), frames[0])
    }

    @Test func recordingAnUnmovedFrameKeepsTheRedoStack() {
        let (before, after) = (CGRect(x: 100, y: 100, width: 400, height: 500), CGRect(x: 0, y: 0, width: 500, height: 1000))
        var history = WindowHistory(from: before, in: Self.bounds)
        history.record(after)
        _ = history.undo()
        history.record(before)
        expectNoDifference(history.redo(), after)
    }

    @Test func decodingWindowHistoryTrimsOversizedStacksAndRefusesNegativeDepth() throws {
        let frames = (0..<7).map { index in CGRect(x: index * 40, y: 10, width: 200, height: 150) }
        var original = WindowHistory(from: frames[0], in: Self.bounds, depth: 5)
        [frames[1], frames[2], frames[3], frames[4], frames[5], frames[6]].forEach { frame in original.record(frame) }
        _ = [original.undo(), original.undo(), original.undo()]
        let encoded = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
        var decoded = try JSONDecoder().decode(WindowHistory.self, from: Data(encoded.replacing("\"depth\":5", with: "\"depth\":2").utf8))
        expectNoDifference(decoded.undoStack, [frames[1], frames[2]])
        expectNoDifference(decoded.redoStack, [frames[5], frames[4]])
        expectNoDifference(decoded.undo(), frames[2])
        expectNoDifference(decoded.undoStack, [frames[1]])
        expectNoDifference(decoded.redoStack, [frames[4], frames[3]])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(WindowHistory.self, from: Data(encoded.replacing("\"depth\":5", with: "\"depth\":-1").utf8)) }

        var zeroDepth = WindowHistory(from: frames[0], in: Self.bounds, depth: 0)
        zeroDepth.record(frames[1])
        expectNoDifference(zeroDepth.undo(), nil)
    }

    // --- [STASHING]

    @Test(arguments: Self.edgeGapCases) func stashesOnOneEdgeRequireActualEdgeGap(edge: Direction, existing: CGRect, tooClose: CGRect, enough: CGRect) {
        let first = EdgeHiddenWindow(id: 1, edge: edge, restoredFrame: existing, displayID: 1)
        var (evicting, coexisting) = (stash(first), stash(first))
        expectNoDifference(evicting.hide(EdgeHiddenWindow(id: 2, edge: edge, restoredFrame: tooClose, displayID: 1), in: Self.bounds), [first])
        expectNoDifference(coexisting.hide(EdgeHiddenWindow(id: 2, edge: edge, restoredFrame: enough, displayID: 1), in: Self.bounds), [])
        expectNoDifference(evicting.map(\.id), [2])
        expectNoDifference(coexisting.map(\.id), [1, 2])
    }

    @Test func zeroCoexistenceGapAllowsTouchingEdgesButRejectsOverlap() {
        let policy = EdgeHidePolicy(coexistenceGap: 0)
        let first = EdgeHiddenWindow(id: 1, edge: .left, restoredFrame: CGRect(x: 0, y: 50, width: 200, height: 250), displayID: 1)
        let second = { (y: Double) in EdgeHiddenWindow(id: 2, edge: .left, restoredFrame: CGRect(x: 0, y: y, width: 150, height: 200), displayID: 1) }
        expectNoDifference(stash(first, second(299), policy: policy).map(\.id), [2])
        expectNoDifference(stash(first, second(300), policy: policy).map(\.id), [1, 2])
    }

    @Test func restashingDoesNotEvictSameWindowOrStashesOnOtherDisplaysAndEdges() {
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let first = EdgeHiddenWindow(id: 1, edge: .left, restoredFrame: frame, displayID: 1)
        var stash = stash(first, EdgeHiddenWindow(id: 2, edge: .right, restoredFrame: frame, displayID: 1), EdgeHiddenWindow(id: 3, edge: .left, restoredFrame: frame, displayID: 2))
        expectNoDifference(stash.hide(first, in: Self.bounds), [])
        expectNoDifference(stash.map(\.id), [1, 2, 3])
    }

    @Test func stashClampsPerpendicularOriginAfterDisplayShrinksAndUsesPolicyPeek() {
        let resized = CGRect(x: 100, y: 50, width: 500, height: 400)
        let policy = EdgeHidePolicy(exposedExtent: 30)
        let frame = CGRect(x: 0, y: 500, width: 200, height: 150)
        let vertical = EdgeHiddenWindow(id: 1, edge: .left, restoredFrame: frame, displayID: 1)
        expectNoDifference(vertical.frame(in: resized, policy: policy), CGRect(x: -70, y: 300, width: 200, height: 150))
        expectNoDifference(EdgeHiddenWindow(id: 2, edge: .down, restoredFrame: frame, displayID: 1).frame(in: resized, policy: policy), CGRect(x: 100, y: 420, width: 200, height: 150))
        var stash = stash(vertical, policy: policy)
        expectNoDifference(stash.hide(EdgeHiddenWindow(id: 3, edge: .left, restoredFrame: CGRect(x: 100, y: 140, width: 200, height: 150), displayID: 1), in: resized, policy: policy), [vertical])
    }

    @Test func stashPeekCannotExceedWindowExtent() {
        let narrow = EdgeHiddenWindow(id: 1, edge: .left, restoredFrame: CGRect(x: 100, y: 100, width: 12, height: 50), displayID: 1)
        expectNoDifference(narrow.frame(in: Self.bounds), CGRect(x: 0, y: 100, width: 12, height: 50))
    }

    @Test func aRevealedWindowStaysHoveredWithinTheHysteresis() {
        let policy = EdgeHidePolicy(revealHysteresis: .uniform(10))
        var window = EdgeHiddenWindow(id: 1, edge: .right, restoredFrame: CGRect(x: 100, y: 100, width: 100, height: 200), displayID: 1)
        #expect(window.isHovered(at: CGPoint(x: 980, y: 200), in: Self.bounds, policy: policy))
        #expect(!window.isHovered(at: CGPoint(x: 970, y: 200), in: Self.bounds, policy: policy))
        window.isRevealed = true
        expectNoDifference(window.frame(in: Self.bounds, policy: policy), CGRect(x: 900, y: 100, width: 100, height: 200))
        #expect(window.isHovered(at: CGPoint(x: 891, y: 200), in: Self.bounds, policy: policy))
        #expect(!window.isHovered(at: CGPoint(x: 889, y: 200), in: Self.bounds, policy: policy))
    }

    // --- [CYCLES]

    @Test func cycleContinuesLongerChordProgressButRestartsAfterDifferentOrigin() {
        let actions = ["left", "right", "center"]
        let first = CycleProgress<String, String, String>().stepping("longer", through: actions, origin: "session-A")
        let intermediate = first.progress.stepping("prefix", through: ["top", "bottom"], origin: "session-A")
        let second = intermediate.progress.stepping("longer", through: actions, origin: "session-A")
        let interrupted = second.progress.stepping("unrelated", through: ["fill"], origin: "session-B")
        let restarted = interrupted.progress.stepping("longer", through: actions, origin: "session-A")
        let nextOrigin = restarted.progress.stepping("longer", through: actions, origin: "session-C")
        expectNoDifference([first.step, second.step, restarted.step, nextOrigin.step], ["left", "right", "left", "left"])
        expectNoDifference(nextOrigin.progress.cursors["longer"]?.origin, "session-C")
    }

    @Test func screenChangeDoesNotAdvanceCycleOrDiscardDuplicateOccurrence() {
        let actions = ["a", "b", "a", "c"]
        let selected = CycleProgress<String, String, String>(cursors: ["sequence": .init(step: "a", index: 2, origin: "origin")])
        let screenChange = selected.stepping("sequence", through: actions, transition: .resumeCurrent)
        expectNoDifference(screenChange.step, "a")
        expectNoDifference(screenChange.progress, selected)
        expectNoDifference(screenChange.progress.stepping("sequence", through: actions).step, "c")
    }

    @Test(arguments: [(CycleTransition.advance, "a"), (.reverse, "c"), (.restart, "a")]) func anUnstartedCycleOpensAtTheEndItsTransitionLeavesFrom(transition: CycleTransition, expected: String) {
        let progress = CycleProgress<String, String, Never>()
        expectNoDifference(progress.stepping("sequence", through: ["a", "b", "c"], transition: transition).step, expected)
        expectNoDifference(progress.stepping("sequence", through: [], transition: transition).step, nil)
    }
}
