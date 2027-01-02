internal import AppKit
internal import CustomDump
internal import Observation
internal import Synchronization
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let covered = WindowState(windowNumber: 1, isVisible: true, isOccluded: true)
private let miniaturized = WindowState(windowNumber: 1, isMiniaturized: true, isOccluded: false)
private let visible = WindowState(windowNumber: 1, isVisible: true, isOccluded: false)

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct ObservationTests {
    private let observer = WindowObserver(state: visible)

    // --- [CHROME]

    @Test static func visibleScreenHeightExcludesWindowChrome() {
        let state = WindowState(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600), contentLayoutRect: CGRect(x: 0, y: 0, width: 800, height: 562), screenFrame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
            screenVisibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 876))
        expectNoDifference(state.chromeHeight, 38)
        expectNoDifference(state.availableScreenHeight, 838)
        expectNoDifference(WindowState(frame: state.frame, contentLayoutRect: state.contentLayoutRect).availableScreenHeight, 0)
    }

    // --- [EVENTS]

    @Test(
        arguments: [
            (.changedOcclusion, covered, [.changedOcclusion, .stateChanged(covered)]), (.changedOcclusion, visible, [.changedOcclusion]), (nil, covered, [.stateChanged(covered)]), (nil, visible, []),
            (.willClose, covered, [.willClose])
        ] as [(WindowEvent?, WindowState, [WindowEvent])]) func aWindowTellsWhatHappenedAndThenWhatChanged(event: WindowEvent?, state: WindowState, told: [WindowEvent])
    {
        var events: [WindowEvent] = []
        withExtendedLifetime(WindowObservation(observer) { event, _ in events.append(event) }) { observer.receive(event, state: state) }
        expectNoDifference(events, told)
    }

    @Test func anObservationThatIsLetGoHearsNothingMore() {
        var events: [WindowEvent] = []
        withExtendedLifetime(WindowObservation(observer) { event, _ in events.append(event) }) { observer.receive(.moved, state: visible) }
        observer.receive(.resized, state: visible)
        expectNoDifference(events, [.moved])
    }

    @Test static func aReaderOfOneFactIsNotToldOfAnother() {
        let state = WindowState(windowNumber: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600), isVisible: true, isOccluded: false)
        let observer = WindowObserver(state: state)
        let told = Atomic(0)
        withObservationTracking {
            _ = observer.isOccluded
        } onChange: {
            told.add(1, ordering: .relaxed)
        }
        var moved = state
        moved.frame.origin.x = 40
        observer.receive(.moved, state: moved)
        let afterMove = told.load(ordering: .relaxed)
        moved.isOccluded = true
        observer.receive(.changedOcclusion, state: moved)
        let afterCover = told.load(ordering: .relaxed)
        expectNoDifference([afterMove, afterCover], [0, 1])
        expectNoDifference(observer.frame, moved.frame)
    }

    @Test func reopeningDuringCloseKeepsTheNewWindowState() {
        let listener = WindowObservation(observer) { event, _ in
            switch event {
            case .willClose: observer.receive(.becameKey, state: visible)
            default: return
            }
        }
        withExtendedLifetime(listener) { observer.receive(.willClose, state: covered) }
        expectNoDifference(observer.state, visible)
    }

    // --- [INTERRUPTIONS]

    @Test(
        arguments: [
            (.changedOcclusion, covered, .visibility), (.changedOcclusion, visible, nil), (.willMiniaturize, visible, .visibility), (.activeSpaceChanged, visible, .visibility), (.moved, visible, nil)
        ] as [(WindowEvent, WindowState, WindowInputInterruption?)]) static func aPressEndsOnceItsWindowIsOutOfSight(event: WindowEvent, state: WindowState, interruption: WindowInputInterruption?)
    { expectNoDifference(WindowInputInterruption.classify(event, state: state, window: nil), interruption) }

    @Test(arguments: [(.titled, false, .application), (.nonactivatingPanel, false, nil), (.nonactivatingPanel, true, .application)] as [(NSWindow.StyleMask, Bool, WindowInputInterruption?)])
    static func aPressInAPanelThatStaysOutlastsItsApp(style: NSWindow.StyleMask, hidesWithApp: Bool, interruption: WindowInputInterruption?) {
        let panel = NSPanel(contentRect: .zero, styleMask: style, backing: .buffered, defer: true)
        panel.hidesOnDeactivate = hidesWithApp
        expectNoDifference(WindowInputInterruption.classify(.willResignActive, state: visible, window: panel), interruption)
    }

    // --- [ACTIVITY]

    @Test(arguments: [(covered, .paused), (miniaturized, .paused), (visible, .active)] as [(WindowState, RenderActivity)]) func drawingRestsWhileItsWindowIsOutOfSight(
        state: WindowState, activity: RenderActivity
    ) {
        let gate = RenderActivityMonitor()
        gate.attach(to: observer)
        observer.receive(nil, state: state)
        expectNoDifference(gate.activity, activity)
    }

    @Test func aWindowShownAgainAfterItsCloseIsStillObserved() {
        let gate = RenderActivityMonitor()
        gate.attach(to: observer)
        observer.receive(.willClose, state: visible)
        expectNoDifference(observer.state, .detached)
        expectNoDifference(gate.activity, .paused)
        observer.receive(.changedOcclusion, state: visible)
        expectNoDifference(observer.state, visible)
        expectNoDifference(gate.activity, .active)
    }
}
