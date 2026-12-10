internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Interaction
internal import Motion
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SelectionTests {
    @Test
    func interactionStateVisualPhaseExhaustivePrecedenceAndCasePaths() {
        let disabled = InteractionState<String>(
            isEnabled: false,
            pointer: .pressed,
            focus: .keyboard,
            selection: .selected,
            execution: .running(progress: 0.5),
        )
        expectNoDifference(disabled.visualPhase, .disabled)
        #expect(disabled.visualPhase.is(\.disabled))

        let loading = InteractionState<String>(
            isEnabled: true,
            pointer: .pressed,
            focus: .keyboard,
            selection: .selected,
            execution: .running(progress: 0.25),
        )
        expectNoDifference(loading.visualPhase, .loading)
        expectNoDifference(loading.execution[case: \.running], 0.25)

        let failed = InteractionState<String>(
            isEnabled: true,
            pointer: .hovered,
            execution: .failed("timeout"),
        )
        expectNoDifference(failed.visualPhase, .failed)
        expectNoDifference(failed.execution[case: \.failed], "timeout")

        let dragging = InteractionState<String>(isEnabled: true, pointer: .dragging, focus: .keyboard, selection: .selected)
        expectNoDifference(dragging.visualPhase, .dragging)
        expectNoDifference(dragging.surfacePhase, .dragging)

        let pressed = InteractionState<String>(isEnabled: true, pointer: .pressed, focus: .keyboard)
        expectNoDifference(pressed.visualPhase, .pressed)

        let hovered = InteractionState<String>(isEnabled: true, pointer: .hovered)
        expectNoDifference(hovered.visualPhase, .hovered)

        let keyboardFocused = InteractionState<String>(isEnabled: true, pointer: .idle, focus: .keyboard, selection: .unselected)
        expectNoDifference(keyboardFocused.visualPhase, .focused)

        let pointerSelected = InteractionState<String>(isEnabled: true, pointer: .idle, focus: .pointer, selection: .selected)
        expectNoDifference(pointerSelected.visualPhase, .selected)

        let idlePointerFocused = InteractionState<String>(isEnabled: true, pointer: .idle, focus: .pointer, selection: .unselected)
        expectNoDifference(idlePointerFocused.visualPhase, .idle)
    }

    @MainActor
    @Test
    func selectionModelHandlesRangeToggleLimitAndInactiveDoubleClickGuard() {
        expectNoDifference(SelectionModel<Int>.clickDisposition(isWindowActive: false, clickCount: 2), .ignore)
        expectNoDifference(SelectionModel<Int>.clickDisposition(isWindowActive: true, clickCount: 2), .activate)
        expectNoDifference(SelectionModel<Int>.clickDisposition(isWindowActive: false, clickCount: 1), .select)

        let ordered = ["a", "b", "c", "d", "e"]
        let model = SelectionModel<String>(selectionLimit: 3, allowsMultipleSelection: true, allowsEmptySelection: false)

        let ignored = model.handleClick(on: "b", in: ordered, isWindowActive: false, clickCount: 2)
        expectNoDifference(ignored, .ignore)
        expectNoDifference(model.selectedIDs, [])

        expectNoDifference(model.handleClick(on: "b", in: ordered), .select)
        expectNoDifference(model.selectedIDs, ["b"])

        model.handleClick(on: "e", in: ordered, modifiers: [.shift])
        expectNoDifference(model.selectedIDs, ["b", "c", "d"])
        #expect(!model.canSelect("e"))
        #expect(model.canSelect("b"))

        model.handleClick(on: "c", in: ordered, modifiers: [.command])
        expectNoDifference(model.selectedIDs, ["b", "d"])

        model.reconcile(validIDs: ["a", "b", "c"])
        expectNoDifference(model.selectedIDs, ["b"])

        model.handleClick(on: "b", in: ordered, modifiers: [.command])
        expectNoDifference(model.selectedIDs, ["b"])

        let reverseModel = SelectionModel<String>(selectionLimit: 2, allowsMultipleSelection: true)
        reverseModel.handleClick(on: "d", in: ordered)
        reverseModel.handleClick(on: "a", in: ordered, modifiers: [.shift])
        expectNoDifference(reverseModel.selectedIDs, ["c", "d"])

        let singleCapped = SelectionModel<String>(
            selectedIDs: ["a", "b", "c"],
            selectionLimit: 2,
            allowsMultipleSelection: false,
        )
        expectNoDifference(singleCapped.selectedIDs.count, 1)
    }

    @Test
    func marqueeStateComputesNormalizedRectAndSelectionModifiers() {
        let items: [(id: String, frame: CGRect)] = [
            ("one", CGRect(x: 10, y: 10, width: 20, height: 20)),
            ("two", CGRect(x: 40, y: 40, width: 20, height: 20)),
            ("three", CGRect(x: 90, y: 90, width: 20, height: 20)),
        ]

        let plain = MarqueeState<String>(
            origin: CGPoint(x: 50, y: 50),
            current: CGPoint(x: 5, y: 5),
            baselineSelection: ["three"],
            modifiers: [],
        )
        expectNoDifference(plain.rect, CGRect(x: 5, y: 5, width: 45, height: 45))
        expectNoDifference(plain.resolvedSelection(in: items), ["one", "two"])

        let unioned = MarqueeState<String>(
            origin: .zero,
            current: CGPoint(x: 25, y: 25),
            baselineSelection: ["three"],
            modifiers: [.shift],
        )
        expectNoDifference(unioned.resolvedSelection(in: items), ["one", "three"])

        let toggled = MarqueeState<String>(
            origin: .zero,
            current: CGPoint(x: 55, y: 55),
            baselineSelection: ["one", "three"],
            modifiers: [.command],
        )
        expectNoDifference(toggled.resolvedSelection(in: items), ["two", "three"])
    }
}
