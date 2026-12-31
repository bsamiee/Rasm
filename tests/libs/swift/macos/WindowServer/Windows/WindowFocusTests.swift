internal import AccessibilityControl
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

enum FocusStep: Equatable, Sendable {
    case keyFocus(ProcessSerial, CGWindowID, isGained: Bool)
    case wait(Duration)
    case front(ProcessSerial, CGWindowID)
    case send(WindowAccess.Action, CGWindowID, pid_t)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowFocusTests {
    private static let applications: [(path: String?, name: String?, isWine: Bool)] = [
        ("/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine64-preloader", nil, true), ("/private/tmp/winetemp-41/Game.exe", nil, true),
        ("/Applications/Safari.app/Contents/MacOS/Safari", "Wine Cellar", false), (nil, "Wine", true), (nil, "Safari", false), (nil, nil, false)
    ]

    @Test(arguments: Self.applications) func anAppRunningThroughWineIsToldByItsFileAndByItsNameOnlyWithoutOne(path: String?, name: String?, isWine: Bool) {
        let wine = ApplicationSigns(executables: ["wine"], folders: ["winetemp-"], names: ["wine"])
        expectNoDifference(wine.match(executable: path.map { URL(filePath: $0) }, name: name), isWine)
    }

    private static let owner = ProcessSerial(number: 153)
    private static let handoffs: [(handoff: Duration?, raises: Bool, steps: [FocusStep])] = [
        (.milliseconds(12), true, [.keyFocus(owner, 7, isGained: false), .wait(.milliseconds(12)), .keyFocus(owner, 11, isGained: true), .front(owner, 11), .send(.raise, 11, .max)]),
        (nil, true, [.front(owner, 11), .send(.raise, 11, .max)]), (nil, false, [.front(owner, 11)])
    ]

    @Test(arguments: Self.handoffs) func theKeyboardIsHandedOverBeforeTheWindowComesForward(handoff: Duration?, raises: Bool, steps: [FocusStep]) async throws {
        let taken = Recorded<FocusStep>()
        let driver = FocusDriver(
            serial: { pid in pid == .max ? Self.owner : nil }, postKeyFocus: { serial, windowID, isGained in taken.append(.keyFocus(serial, windowID, isGained: isGained)) },
            focusKeyWindow: { serial, windowID, _, _ in taken.append(.front(serial, windowID)) })
        let access = WindowAccess(
            frame: { _, _ in nil }, isSettable: { _, _, _ in false }, send: { action, id, pid in taken.append(.send(action, id, pid)) }, enhancedUserInterface: { _ in false },
            setEnhancedUserInterface: { _, _ in })
        try await driver.focus(11, of: .max, through: access, raises: raises, replacing: 7, handoff: handoff, clock: HeldClock { delay in taken.append(.wait(delay)) })
        expectNoDifference(taken.elements, steps)
    }

    // --- [VERIFICATION]

    @Test func aZeroLimitLooksOnceAndALongerOneGivesEachLookWhatIsLeft() async throws {
        let looks = Recorded<Duration?>()
        try await FocusVerification(timeout: .zero).confirm(clock: HeldClock.stopped) { remaining in
            looks.append(remaining)
            return true
        }
        let clock = HeldClock { rest in
            switch rest {
            case .milliseconds(11)...: try await Task.waitForCancellation()
            default: ()
            }
        }
        try await FocusVerification(timeout: .milliseconds(30), interval: .milliseconds(10)).confirm(clock: clock) { remaining in
            looks.append(remaining)
            return looks.elements.count == 3
        }
        expectNoDifference(looks.elements, [nil, .milliseconds(30), .milliseconds(20)])
    }

    @Test func aFocusSeenOnlyAtTheLimitIsRefused() async {
        let clock = HeldClock()
        await #expect(throws: WindowServerError.refused) {
            try await FocusVerification(timeout: .milliseconds(20), interval: .milliseconds(10)).confirm(clock: clock) { _ in
                clock.advance(by: .milliseconds(20))
                return true
            }
        }
    }
}
