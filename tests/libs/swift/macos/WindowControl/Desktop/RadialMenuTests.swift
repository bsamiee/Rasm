internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import PropertyBased
internal import Synchronization
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private func cursor(_ offset: CGVector) -> CGPoint { CGPoint(x: 600 + offset.dx, y: 500 + offset.dy) }
private func pointing(_ offset: CGVector) -> DesktopEvent { .input(.pointerMoved(location: cursor(offset), timestamp: .zero)) }

private func radial(_ action: RadialInput.Action, at offset: CGVector = .zero) -> DesktopEvent {
    .input(.radial(RadialInput(invocation: primaryDisplay.uuid, action: action, location: cursor(offset))))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialMenuTests {
    private static let third = usableScreen.divided(atDistance: usableScreen.width / 3, from: .maxXEdge).slice
    private static let twoThirds = usableScreen.divided(atDistance: usableScreen.width / 3, from: .minXEdge).remainder
    private static let widths: DesktopPolicy = {
        var policy = DesktopPolicy.standard
        policy.radialSlotCommands[2] = .cycle(
            id: "widths", steps: [.place(.half(.right)), .place(.grid(GridCell(columns: 3, rows: 1, column: 2))), .place(.grid(GridCell(columns: 3, rows: 1, column: 1, columnSpan: 2)))],
            reverseOnShift: true)
        return policy
    }()

    @Test(
        arguments: [
            (.zero, usableScreen), (CGVector(dx: 0, dy: -60), topHalf), (CGVector(dx: 45, dy: -45), topRight), (CGVector(dx: 60, dy: 0), rightHalf), (CGVector(dx: 0, dy: 60), bottomHalf),
            (CGVector(dx: -60, dy: 0), leftHalf)
        ] as [(CGVector, CGRect)]) func theMenuPutsTheWindowOnTheSidePointedTo(offset: CGVector, frame: CGRect)
    {
        let window = WindowSnapshot(11)
        var state = DesktopState([window])
        [radial(.open(target: window)), pointing(offset), radial(.release, at: offset)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.windows[11]?.frame, frame)
    }

    @Test(arguments: [(50, 0, rightHalf), (50, 1, Self.third), (50, 2, Self.twoThirds), (50, 3, rightHalf), (90, 0, Self.third), (90, 1, Self.twoThirds)] as [(CGFloat, Int, CGRect)])
    func aClickOrARingOutTakesTheNextStepOfACycle(reach: CGFloat, clicks: Int, frame: CGRect) {
        let window = WindowSnapshot(11)
        var state = DesktopState([window], policy: Self.widths)
        let offset = CGVector(dx: reach, dy: 0)
        ([radial(.open(target: window)), pointing(offset)] + Array(repeating: radial(.advance, at: offset), count: clicks) + [radial(.release, at: offset)]).forEach { event in _ = state.reduce(event)
        }
        expectNoDifference(state.windows[11]?.frame, frame)
    }

    @MainActor @Test func theTapSkipsMappingWhileTheMenuIsClosed() {
        let mapped = Mutex<[PhysicalEvent.Edge]>([])
        let menu = RadialMenuSession<Int>(events: .owner, host: .headless)
        let input = RadialMenuInput(menu) { event in
            mapped.withLock { $0.append(event.edge) }
            return .confirm
        }
        let press = PhysicalEvent(trigger: .control(4), edge: .down, timestamp: .zero)
        #expect(!input.intercept(press))
        input.begin(trigger: nil, device: nil)
        #expect(input.intercept(press))
        input.end()
        #expect(input.intercept(.init(trigger: .control(4), edge: .up, timestamp: .zero)))
        expectNoDifference(mapped.withLock { $0 }, [.down])
    }

    @MainActor @Test func aControllerCanSupplyItsOwnSelectAndCancelButtons() {
        let menu = RadialMenuSession<Int>(events: .owner, host: .headless)
        let input = RadialMenuInput(menu) { event in
            switch event.trigger {
            case .control(4): .confirm
            case .control(5): .cancel
            default: nil
            }
        }
        input.begin(trigger: .control(1), device: nil)
        #expect(input.intercept(.init(trigger: .control(4), edge: .down, timestamp: .zero)))
        #expect(!input.intercept(.init(trigger: .control(6), edge: .down, timestamp: .zero)))
        #expect(input.intercept(.init(trigger: .control(5), edge: .down, timestamp: .zero)))
        input.end()
        #expect(input.intercept(.init(trigger: .control(4), edge: .up, timestamp: .zero)))
        #expect(!input.intercept(.init(trigger: .control(5), edge: .down, timestamp: .zero)))
    }

    @Test func aSubmenuCommandStaysWithTheWindowThatOpenedIt() {
        let original = WindowSnapshot(11, frame: standing)
        let other = WindowSnapshot(12, frame: standing)
        var policy = DesktopPolicy.standard
        policy.radialPlacements = [nil, RadialItem(20, children: [RadialItem(23)]), nil, nil]
        policy.radialSlotCommands = [23: .place(.half(.left))]
        var state = DesktopState([original, other], policy: policy)
        _ = state.reduce(radial(.open(target: original)))
        _ = state.reduce(pointing(CGVector(dx: 72, dy: 0)))
        state.focusedWindowID = other.id
        _ = state.reduce(radial(.activate(23)))
        expectNoDifference(state.windows[original.id]?.frame, leftHalf)
        expectNoDifference(state.windows[other.id]?.frame, standing)
        expectNoDifference(state.overlays.panel, nil)
    }

    @Test func theMenuClosesAndTheWindowStandsWhereItsPreviewStood() async {
        let axis = stride(from: -120, through: 120, by: 40)
        let points: [CGVector?] = axis.flatMap { y in axis.map { x in CGVector(dx: x, dy: y) } }
        let steps = points + Array(repeating: nil, count: 11)
        await propertyCheck(
            input: Gen.int(in: 0...(steps.count - 1)).array(of: 0...10),
            perform: { indices in
                let path = indices.map { steps[$0] }
                let window = WindowSnapshot(11, frame: standing)
                var state = DesktopState([window], policy: Self.widths)
                _ = state.reduce(radial(.open(target: window)))
                path.forEach { offset in _ = state.reduce(offset.map(pointing) ?? radial(.advance)) }
                let previewed = state.overlays.preview?.target
                _ = state.reduce(radial(.release, at: path.compactMap(\.self).last ?? .zero))
                expectNoDifference(state.windows[11]?.frame, previewed ?? standing)
                expectNoDifference(state.overlays.panel, nil)
            }, sourceLocation: #Testing::sourceLocation)
    }
}
