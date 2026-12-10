internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Interaction
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct FocusTests {
    @Test
    func focusModalityStateTransitionsAndCasePaths() {
        var state = FocusModalityState(initial: .pointer)
        expectNoDifference(state.modality, .pointer)
        #expect(state.modality.is(\.pointer))
        #expect(!state.showsFocusRing(isFocused: true))
        #expect(state.showsFocusRing(isFocused: true, alwaysVisible: true))

        expectNoDifference(state.receive(.keyDown), .keyboard)
        #expect(state.modality.is(\.keyboard))
        #expect(state.showsFocusRing(isFocused: true))
        #expect(!state.showsFocusRing(isFocused: false))

        expectNoDifference(state.receive(.pointerDown), .pointer)
        expectNoDifference(state.receive(.keyDown), .keyboard)
        expectNoDifference(state.receive(.reset), .pointer)
    }

    @Test
    func focusRestoreHistoryPreservesLIFOAndHandlesOutOfOrderRemoval() {
        var history = FocusRestoreHistory<String>()
        let first = history.push("fieldA")
        let second = history.push("fieldB")
        let third = history.push("fieldC")

        expectNoDifference(history.count, 3)
        expectNoDifference(history.topTarget, "fieldC")

        let middleRemoval = history.pop(id: second)
        expectNoDifference(middleRemoval.restoredTop, false)
        expectNoDifference(middleRemoval.target, nil)
        expectNoDifference(history.count, 2)
        expectNoDifference(history.topTarget, "fieldC")

        let topRemoval = history.pop(id: third)
        expectNoDifference(topRemoval.restoredTop, true)
        expectNoDifference(topRemoval.target, "fieldC")

        let finalRemoval = history.pop(id: first)
        expectNoDifference(finalRemoval.restoredTop, true)
        expectNoDifference(finalRemoval.target, "fieldA")
        #expect(history.isEmpty)
    }

    @MainActor
    @Test
    func focusRestoreStackUnwrapsFieldEditorsToDelegateControl() {
        @MainActor
        final class DelegateView: NSView, NSTextViewDelegate {}

        let control = DelegateView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let fieldEditor = NSTextView(frame: .zero)
        fieldEditor.isFieldEditor = true
        fieldEditor.delegate = control

        let unwrapped = FocusRestoreStack.unwrapResponder(fieldEditor)
        #expect(unwrapped === control)

        let regular = NSTextView(frame: .zero)
        regular.isFieldEditor = false
        regular.delegate = control
        #expect(FocusRestoreStack.unwrapResponder(regular) === regular)
        let isNil = FocusRestoreStack.unwrapResponder(nil) == nil
        #expect(isNil)
    }

    @Test
    func focusTrapNextTargetWrapsAndHandlesEmptyOrMissingCurrent() {
        expectNoDifference(FocusTrap.nextTarget(in: [Int](), current: nil, backward: false), nil)
        expectNoDifference(FocusTrap.nextTarget(in: ["a", "b", "c"], current: nil, backward: false), "a")
        expectNoDifference(FocusTrap.nextTarget(in: ["a", "b", "c"], current: nil, backward: true), "c")
        expectNoDifference(FocusTrap.nextTarget(in: ["a", "b", "c"], current: "z", backward: false), "a")
        expectNoDifference(FocusTrap.nextTarget(in: ["a", "b", "c"], current: "c", backward: false), "a")
        expectNoDifference(FocusTrap.nextTarget(in: ["a", "b", "c"], current: "a", backward: true), "c")
        expectNoDifference(FocusTrap.nextTarget(in: ["a", "b", "c"], current: "b", backward: false), "c")
    }

    @Test
    func rovingFocus1DAnd2DRespectsBoundariesAndLayoutDirection() {
        expectNoDifference(RovingFocus.step(in: [1, 2, 3], current: 3, offset: 1, boundary: .clamp), 3)
        expectNoDifference(RovingFocus.step(in: [1, 2, 3], current: 3, offset: 1, boundary: .wrap), 1)
        expectNoDifference(RovingFocus.step(in: [1, 2, 3], current: 1, offset: -1, boundary: .wrap), 3)

        let rows = [
            ["a1", "a2", "a3"],
            ["b1", "b2"],
            ["c1", "c2", "c3"],
        ]
        expectNoDifference(RovingFocus.step2D(in: rows, current: "a3", delta: .down, boundary: .clamp), "b2")
        expectNoDifference(RovingFocus.step2D(in: rows, current: "b2", delta: .down, boundary: .clamp), "c2")
        expectNoDifference(RovingFocus.step2D(in: rows, current: "a1", delta: .up, boundary: .wrap), "c1")
        expectNoDifference(RovingFocus.step2D(in: rows, current: "a1", delta: .right, layoutDirection: .leftToRight), "a2")
        expectNoDifference(RovingFocus.step2D(in: rows, current: "a2", delta: .right, layoutDirection: .rightToLeft), "a1")
        expectNoDifference(RovingFocus.step2D(in: rows, current: "b1", delta: .home), "a1")
        expectNoDifference(RovingFocus.step2D(in: rows, current: "b1", delta: .end), "c3")
    }

    @Test
    func rovingFocusSpatialNearestSelectsAlignedNeighbor() {
        let items: [(id: String, frame: CGRect)] = [
            ("origin", CGRect(x: 0, y: 0, width: 40, height: 40)),
            ("alignedRight", CGRect(x: 60, y: 0, width: 40, height: 40)),
            ("diagonalFar", CGRect(x: 60, y: 80, width: 40, height: 40)),
            ("below", CGRect(x: 0, y: 60, width: 40, height: 40)),
        ]
        expectNoDifference(RovingFocus.nearest(from: "origin", direction: .right, in: items), "alignedRight")
        expectNoDifference(RovingFocus.nearest(from: "origin", direction: .down, in: items), "below")
        expectNoDifference(RovingFocus.nearest(from: "origin", direction: .left, in: items, layoutDirection: .rightToLeft), "alignedRight")
        expectNoDifference(RovingFocus.nearest(from: "origin", direction: .left, in: items, layoutDirection: .leftToRight), nil)
    }

    @MainActor
    @Test
    func focusTrapContainsResponderAndStepsWithinSubtree() {
        @MainActor
        final class KeyView: NSView {
            override var acceptsFirstResponder: Bool { true }
            override var canBecomeKeyView: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false,
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let first = KeyView(frame: NSRect(x: 10, y: 10, width: 80, height: 24))
        let second = KeyView(frame: NSRect(x: 10, y: 44, width: 80, height: 24))
        let hidden = KeyView(frame: NSRect(x: 10, y: 74, width: 80, height: 24))
        hidden.isHidden = true
        let outside = KeyView(frame: NSRect(x: 210, y: 10, width: 80, height: 24))
        root.addSubview(first)
        root.addSubview(second)
        root.addSubview(hidden)
        container.addSubview(root)
        container.addSubview(outside)
        window.contentView = container

        #expect(FocusTrap.containsResponder(first, inside: root))
        #expect(FocusTrap.containsResponder(root, inside: root))
        #expect(!FocusTrap.containsResponder(outside, inside: root))

        let views = FocusTrap.keyViews(inside: root)
        expectNoDifference(views.count, 2)
        #expect(views[0] === first)
        #expect(views[1] === second)

        #expect(FocusTrap.focusInitialTarget(inside: root, in: window))
        #expect(window.firstResponder === first)
        #expect(FocusTrap.step(inside: root, in: window, backward: false))
        #expect(window.firstResponder === second)
        #expect(FocusTrap.step(inside: root, in: window, backward: false))
        #expect(window.firstResponder === first)
        #expect(FocusTrap.step(inside: root, in: window, backward: true))
        #expect(window.firstResponder === second)
    }
}
