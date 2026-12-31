internal import AppKit
internal import CustomDump
internal import PropertyBased
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Control: NSView {
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    convenience init(row: Int) { self.init(frame: CGRect(x: 10, y: 150 - 30 * row, width: 80, height: 24)) }
}

@MainActor private func window(holding views: [NSView]) -> NSWindow {
    let window = OffscreenWindow(size: CGSize(width: 200, height: 200))
    views.forEach { view in window.contentView?.addSubview(view) }
    window.orderBack(nil)
    return window
}

// --- [TESTS] ---------------------------------------------------------------------------

struct FocusTests {

    // --- [RING]

    @Test(
        arguments: [([], false), ([.keyDown], true), ([.accessibilityFocus], true), ([.keyDown, .pointerDown], false), ([.pointerDown, .keyDown], true), ([.keyDown, .reset], false)]
            as [([FocusInputEvent], Bool)]) func theRingShowsUntilThePointerIsUsedAgain(events: [FocusInputEvent], isShown: Bool)
    { expectNoDifference((events.last?.modality ?? .pointer).showsFocusRing(isFocused: true), isShown) }

    @Test(arguments: [true, false]) func aRingThatAlwaysShowsStillNeedsFocus(isFocused: Bool) {
        expectNoDifference(FocusModality.pointer.showsFocusRing(isFocused: isFocused, alwaysVisible: true), isFocused)
    }

    // --- [RESPONDERS]

    @MainActor @Test func typingInAFieldIsFocusOnTheField() {
        let views: [NSView] = [NSTextField(frame: CGRect(x: 0, y: 0, width: 80, height: 24)), NSTextView(frame: CGRect(x: 0, y: 40, width: 80, height: 24))]
        let window = window(holding: views)
        defer { window.close() }
        let owners = views.map { view in
            window.makeFirstResponder(view)
            return FocusRestoreStack.unwrapResponder(window.firstResponder)
        }
        expectNoDifference(owners, views)
    }

    @MainActor @Test(arguments: [([2, 1, 0], [2, 1, 0]), ([1, 2, 0], [nil, 2, 0]), ([0, 1, 2], [nil, nil, 2])] as [([Int], [Int?])]) func onlyWhatOpenedLastGivesFocusBack(
        closing: [Int], restored: [Int?]
    ) {
        let (controls, stack) = ((0..<3).map { row in Control(row: row) }, FocusRestoreStack())
        let window = window(holding: controls)
        defer { window.close() }
        let ids = controls.map { control in stack.push(view: control, in: window) }
        let focused = closing.map { index in stack.popAndRestore(id: ids[index], requireKeyWindow: false) ? controls.firstIndex { control in control === window.firstResponder } : nil }
        expectNoDifference(focused, restored)
    }

    // --- [TRAP]

    @MainActor @Test(arguments: [(false, [0, 1, 0]), (true, [1, 0, 1])]) func tabStaysOnTheVisibleControlsOfItsTrap(backward: Bool, visited: [Int]) {
        let (root, controls) = (NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 200)), (0..<4).map { row in Control(row: row) })
        controls[2].isHidden = true
        controls.prefix(3).forEach { control in root.addSubview(control) }
        let window = window(holding: [root, controls[3]])
        defer { window.close() }
        window.makeFirstResponder(controls[3])
        let focused = visited.map { _ in
            FocusTrap.step(inside: root, in: window, backward: backward)
            return controls.firstIndex { control in control === window.firstResponder }
        }
        expectNoDifference(focused, visited)
    }

    @MainActor @Test func aViewHoldsItsOwnFocusAndThatOfItsDescendants() {
        let (root, inside, outside) = (Control(row: 0), Control(row: 1), Control(row: 2))
        root.addSubview(inside)
        expectNoDifference([root, inside, outside, nil].map { view in FocusTrap.containsResponder(view, inside: root) }, [true, true, false, false])
    }

    @Test(
        arguments: [
            (["a", "b", "c"], "b", false, "c"), (["a", "b", "c"], "c", false, "a"), (["a", "b", "c"], "a", true, "c"), (["a", "b", "c"], nil, false, "a"), (["a", "b", "c"], nil, true, "c"),
            (["a", "b", "c"], "gone", false, "a"), ([], "gone", false, nil)
        ] as [([String], String?, Bool, String?)]) func theTargetAfterTheLastIsTheFirst(targets: [String], current: String?, backward: Bool, expected: String?)
    { expectNoDifference(FocusTrap.nextTarget(in: targets, current: current, backward: backward), expected) }

    // --- [ARROWS]

    @Test(arguments: [(3, 1, .clamp, 3), (3, 1, .wrap, 1), (1, -1, .clamp, 1), (1, -1, .wrap, 3), (2, 1, .wrap, 3)] as [(Int, Int, RovingBoundary, Int)]) func aListStopsAtItsEndsOrWraps(
        current: Int, offset: Int, boundary: RovingBoundary, expected: Int
    ) { expectNoDifference(RovingFocus.step(in: [1, 2, 3], current: current, offset: offset, boundary: boundary), expected) }

    @Test(
        arguments: [
            (.right, .horizontal, .clamp, 3), (.down, .vertical, .clamp, 3), (.up, .horizontal, .clamp, nil), (.left, .vertical, .clamp, nil), (.home, .horizontal, .clamp, 1),
            (.end, .vertical, .clamp, 4), (.pageDown(0), .vertical, .clamp, 3), (.pageUp(3), .vertical, .clamp, 1), (.pageUp(3), .vertical, .wrap, 3)
        ] as [(RovingDelta, Axis, RovingBoundary, Int?)]) func aListTakesTheArrowsOfItsOwnAxisAlone(delta: RovingDelta, axis: Axis, boundary: RovingBoundary, expected: Int?)
    { expectNoDifference(RovingFocus.step(in: [1, 2, 3, 4], current: 2, delta: delta, along: axis, boundary: boundary), expected) }

    @Test func aLongStepLandsWhereAsManySingleStepsDo() async {
        await propertyCheck(
            input: Gen.int(in: 1...7), Gen.int(in: 0...6), Gen.int(in: -20...20), Gen.bool,
            perform: { count, start, offset, wraps in
                let (items, boundary) = (Array(0..<count), wraps ? RovingBoundary.wrap : .clamp)
                let step = { (current: Int?, offset: Int) in RovingFocus.step(in: items, current: current, offset: offset, boundary: boundary) }
                expectNoDifference(step(start % count, offset), (0..<abs(offset)).reduce(start % count) { current, _ in step(current, offset.signum()) })
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(
        arguments: [
            ("a2", .down, .clamp, "b2"), ("a3", .down, .clamp, "b2"), ("b2", .down, .clamp, "c2"), ("c2", .pageUp(1), .clamp, "b2"), ("a3", .pageDown(2), .clamp, "c3"),
            ("a1", .pageDown(9), .clamp, "c1"), ("a1", .up, .clamp, "a1"), ("a1", .up, .wrap, "c1")
        ] as [(String, RovingDelta, RovingBoundary, String)]) func aMoveBetweenRowsKeepsItsColumnWhereTheRowIsLongEnough(from: String, delta: RovingDelta, boundary: RovingBoundary, expected: String)
    {
        let rows = [["a1", "a2", "a3"], [], ["b1", "b2"], ["c1", "c2", "c3"]]
        expectNoDifference(RovingFocus.step2D(in: rows, current: from, delta: delta, boundary: boundary), expected)
    }

    @Test(arguments: [(.right, .leftToRight, 3), (.left, .leftToRight, 1), (.right, .rightToLeft, 1), (.left, .rightToLeft, 3)] as [(RovingDelta, LayoutDirection, Int)])
    func leftAndRightMoveAsTheRowIsLaidOut(delta: RovingDelta, direction: LayoutDirection, expected: Int) {
        expectNoDifference(RovingFocus.step2D(in: [[1, 2, 3]], current: 2, delta: delta, layoutDirection: direction), expected)
    }

    @Test(arguments: [(3, .home, 1), (3, .end, 5), (nil, .end, 5), (nil, .down, 1)] as [(Int?, RovingDelta, Int)]) func homeAndEndReachTheFirstAndLastOfAllRows(
        current: Int?, delta: RovingDelta, expected: Int
    ) { expectNoDifference(RovingFocus.step2D(in: [[1, 2], [3], [4, 5]], current: current, delta: delta), expected) }

    @Test(
        arguments: [(.right, .leftToRight, "right"), (.down, .leftToRight, "below"), (.left, .leftToRight, nil), (.left, .rightToLeft, "right")] as [(MoveCommandDirection, LayoutDirection, String?)])
    func anItemInLineIsNearerThanACloserOneOffTheLine(direction: MoveCommandDirection, layout: LayoutDirection, expected: String?) {
        let items = [("origin", 0, 0), ("diagonal", 50, 60), ("right", 100, 0), ("below", 0, 100)].map { id, x, y in (id: id, frame: CGRect(x: x, y: y, width: 40, height: 40)) }
        expectNoDifference(RovingFocus.nearest(from: "origin", direction: direction, in: items, layoutDirection: layout), expected)
    }
}
