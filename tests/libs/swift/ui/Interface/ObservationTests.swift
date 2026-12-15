internal import AppKit
internal import AsyncAlgorithms
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor struct ObservationTests {
    @Test func visibleScreenHeightExcludesWindowChrome() {
        let state = WindowState(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600), contentLayoutRect: CGRect(x: 0, y: 0, width: 800, height: 562), screenFrame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
            screenVisibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 876))
        expectNoDifference(state.chromeHeight, 38)
        expectNoDifference(state.availableScreenHeight, 838)
        expectNoDifference(WindowState(frame: state.frame, contentLayoutRect: state.contentLayoutRect).availableScreenHeight, 0)
    }

    @Test func windowEventsPreserveTransitionOrderAndDetachObserversOnClose() async {
        let visible = WindowState(windowNumber: 1, isVisible: true, isOccluded: false)
        let covered = WindowState(windowNumber: 1, isVisible: true, isOccluded: true)
        let observer = WindowObserver(state: visible)
        let stream = observer.events()
        let gate = SurfaceSleepGate()
        gate.attach(to: observer)
        var interruptions: [WindowInputInterruption] = []
        withExtendedLifetime(WindowObservation(observer) { event, state in WindowInputInterruption.classify(event, state: state, window: nil).map { interruptions.append($0) } }) {
            observer.receive(.changedOcclusion, state: visible)
            observer.receive(.willMiniaturize, state: visible)
            observer.receive(.changedOcclusion, state: covered)
            observer.receive(nil, state: covered)
            expectNoDifference(gate.activity, .paused)
            observer.receive(.activeSpaceChanged, state: visible)
            expectNoDifference(gate.activity, .active)
        }
        observer.receive(.willClose, state: WindowState(windowNumber: 1, frame: CGRect(x: 50, y: 40, width: 800, height: 600), isVisible: true, isOccluded: false))
        expectNoDifference(gate.activity, .paused)
        expectNoDifference(observer.state, .detached)
        expectNoDifference(interruptions, [.visibility, .visibility, .visibility])
        let recorded = await Array(stream)
        expectNoDifference(recorded, [.changedOcclusion, .willMiniaturize, .changedOcclusion, .stateChanged(covered), .activeSpaceChanged, .stateChanged(visible), .willClose])
    }
}
