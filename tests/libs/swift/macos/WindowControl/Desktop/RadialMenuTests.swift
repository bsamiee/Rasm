internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import PropertyBased
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let left = CGRect(x: 0, y: 40, width: 960, height: 1_040)
private let right = CGRect(x: 960, y: 40, width: 960, height: 1_040)
private let screen = DesktopFixtures.primaryDisplay.usableBounds
private let standing = CGRect(x: 200, y: 180, width: 700, height: 500)

// --- [FIXTURES] ------------------------------------------------------------------------

private func cursor(_ offset: CGVector) -> CGPoint { CGPoint(x: 600 + offset.dx, y: 500 + offset.dy) }
private func pointing(_ offset: CGVector) -> DesktopEvent { .input(.pointerMoved(location: cursor(offset), timestamp: .zero)) }

private func radial(_ action: RadialInput.Action, at offset: CGVector = .zero) -> DesktopEvent {
    .input(.radial(RadialInput(invocation: DesktopFixtures.primaryUUID, action: action, location: cursor(offset))))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialMenuTests {
    private static let widths: DesktopPolicy = {
        var policy = DesktopPolicy.standard
        policy.radialSlotCommands[2] = .cycle(
            id: "widths", steps: [.place(.half(.right)), .place(.grid(GridCell(columns: 3, rows: 1, column: 2))), .place(.grid(GridCell(columns: 3, rows: 1, column: 1, columnSpan: 2)))],
            reverseOnShift: true)
        return policy
    }()

    @Test(
        arguments: [
            (.zero, screen), (CGVector(dx: 0, dy: -60), CGRect(x: 0, y: 40, width: 1_920, height: 520)), (CGVector(dx: 45, dy: -45), CGRect(x: 960, y: 40, width: 960, height: 520)),
            (CGVector(dx: 60, dy: 0), right), (CGVector(dx: 0, dy: 60), CGRect(x: 0, y: 560, width: 1_920, height: 520)), (CGVector(dx: -60, dy: 0), left)
        ] as [(CGVector, CGRect)]) func theMenuPutsTheWindowOnTheSidePointedTo(offset: CGVector, frame: CGRect)
    {
        let window = DesktopFixtures.makeWindow(id: 11)
        var state = DesktopFixtures.makeState(windows: [window])
        [radial(.open(target: window)), pointing(offset), radial(.release, at: offset)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.windows[11]?.frame, frame)
    }

    @Test(
        arguments: [
            (50, 0, right), (50, 1, CGRect(x: 1_280, y: 40, width: 640, height: 1_040)), (50, 2, CGRect(x: 640, y: 40, width: 1_280, height: 1_040)), (50, 3, right),
            (90, 0, CGRect(x: 1_280, y: 40, width: 640, height: 1_040)), (90, 1, CGRect(x: 640, y: 40, width: 1_280, height: 1_040))
        ] as [(CGFloat, Int, CGRect)]) func aClickOrARingOutTakesTheNextStepOfACycle(reach: CGFloat, clicks: Int, frame: CGRect)
    {
        let window = DesktopFixtures.makeWindow(id: 11)
        var state = DesktopFixtures.makeState(windows: [window], policy: Self.widths)
        let offset = CGVector(dx: reach, dy: 0)
        ([radial(.open(target: window)), pointing(offset)] + Array(repeating: radial(.advance, at: offset), count: clicks) + [radial(.release, at: offset)]).forEach { event in _ = state.reduce(event)
        }
        expectNoDifference(state.windows[11]?.frame, frame)
    }

    @Test func theMenuClosesAndTheWindowStandsWhereItsPreviewStood() async {
        await propertyCheck(
            input: Gen.int(in: 0...59).array(of: 0...10),
            perform: { steps in
                let window = DesktopFixtures.makeWindow(id: 11, frame: standing)
                var state = DesktopFixtures.makeState(windows: [window], policy: Self.widths)
                _ = state.reduce(radial(.open(target: window)))
                let path = steps.map { step in step < 49 ? CGVector(dx: 40 * (step % 7 - 3), dy: 40 * (step / 7 - 3)) : nil }
                path.forEach { offset in _ = state.reduce(offset.map(pointing) ?? radial(.advance)) }
                let previewed = state.overlays.preview?.target
                _ = state.reduce(radial(.release, at: path.compactMap(\.self).last ?? .zero))
                expectNoDifference(state.windows[11]?.frame, previewed ?? standing)
                expectNoDifference(state.overlays.panel, nil)
            }, sourceLocation: #Testing::sourceLocation)
    }
}
