internal import CoreGraphics
internal import CustomDump
internal import SwiftUI
internal import Synchronization
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.timeLimit(.minutes(1))) struct RadialMenuSessionTests {
    private let session = RadialMenuSession<Int>(pointer: PointerLock(driver: PointerLockDriver(events: .owner, associateCursor: { _ in .success }, hideCursor: {}, unhideCursor: {})), host: .headless)

    private func open(_ items: [RadialItem<Int>?] = (0..<4).map { slot in RadialItem(slot) }, invocation: RadialMenu<Int>.Invocation? = nil) -> Task<RadialMenuSession<Int>.Ending, any Error> {
        Task.immediate { @MainActor [session] in
            try await session.present(items, at: .point(.zero), within: CGRect(x: -400, y: -400, width: 800, height: 800), centerRadius: 24, invocation: invocation) { id in
                RadialMenuLabel(Text(id, format: .number))
            }
        }
    }

    // --- [CHOICE]

    @Test(arguments: [(CGVector(dx: 80, dy: 0), 1), (CGVector(dx: 0, dy: 80), 2)]) func releasingOverASlotChoosesItAndClosesTheMenu(movement: CGVector, slot: Int) async throws {
        let menu = open()
        #expect(session.isPresented)
        session.send(.move(by: movement))
        session.send(.release)
        #expect(try await menu.value == .chosen(slot))
        #expect(!session.isPresented)
    }

    @Test func aDisplayCenterFollowsTheSuppliedScreenInGlobalCoordinates() {
        let frame = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        let anchor = RadialMenuSession<Int>.Anchor.display(frame)
        expectNoDifference(anchor.point, CGPoint(x: -960, y: 640))
    }

    @Test func aMenuReleasedBeforeAnyMovementWaitsForAClick() async throws {
        let menu = open()
        session.send(.release)
        session.send(.move(by: CGVector(dx: 80, dy: 0)))
        session.send(.button(isPressed: true))
        #expect(try await menu.value == .chosen(1))
    }

    @Test func aMenuOpenedOverAnotherEndsTheFirst() async throws {
        let first = open()
        let second = open()
        #expect(try await first.value == .cancelled)
        #expect(session.isPresented)
        session.send(.activate(3))
        #expect(try await second.value == .chosen(3))
    }

    // --- [ADJUSTMENT]

    @Test(arguments: [(RadialMenuSession<Int>.Input.release, .adjusted(1), 6.0), (.cancel, .cancelled, 4)] as [(RadialMenuSession<Int>.Input, RadialMenuSession<Int>.Ending, Double)])
    func aValueScrolledOnItsSlotIsKeptOrPutBack(end: RadialMenuSession<Int>.Input, ending: RadialMenuSession<Int>.Ending, stored: Double) async throws {
        let value = Binding(storing: 4.0)
        let level = EditSession(value)
        let axis = AdjustableAxis("Level", on: NumericScale(in: 0...10, step: 1))
        let menu = open(invocation: RadialMenu<Int>.Invocation { slot in slot == 1 ? (slot, level, axis) : nil })
        session.send(.move(by: CGVector(dx: 80, dy: 0)))
        session.send(.scroll(by: 1))
        session.send(.scroll(by: 1))
        session.send(end)
        #expect(try await menu.value == ending)
        expectNoDifference(value.wrappedValue, stored)
    }

    @Test func aValueDraggedFromItsSlotReturnsWithTheHand() async throws {
        let value = Binding(storing: 50.0)
        let level = EditSession(value)
        let axis = AdjustableAxis("Level", on: NumericScale(in: 0...100, step: 1))
        let menu = open(invocation: RadialMenu<Int>.Invocation { slot in slot == 1 ? (slot, level, axis) : nil })
        session.send(.move(by: CGVector(dx: 80, dy: 0)))
        session.send(.button(isPressed: true))
        session.send(.move(by: CGVector(dx: 60, dy: 0)))
        session.send(.move(by: CGVector(dx: -60, dy: 0)))
        session.send(.release)
        #expect(try await menu.value == .adjusted(1))
        expectNoDifference(value.wrappedValue, 50)
    }

    @Test func aCancelledPresentationCannotTakeTheNextReleases() async throws {
        let dismissed = open()
        dismissed.cancel()
        #expect(try await dismissed.value == .cancelled)
        let next = open()
        session.send(.move(by: CGVector(dx: 0, dy: -75)))
        session.send(.release)
        #expect(try await next.value == .chosen(0))
    }

    @Test(arguments: [true, false]) func adjustmentsOpenOnlyEditedTargetsAndSettleTheirOriginalHandle(accept: Bool) async throws {
        let finished = Mutex<[String]>([])
        let result = try await session.adjusting(
            Set(["First", "Second"]), read: { key async throws(InterfaceError) in (key, 0.0) }, begin: { key async throws(InterfaceError) in key }, write: { _, _ async throws(InterfaceError) in },
            finish: { key, commit async throws(InterfaceError) in finished.withLock { $0.append(commit ? key : "Restored") } }, failure: { $0 }, report: { error in Issue.record(error) },
            present: { values async throws(InterfaceError) in
                let axis = AdjustableAxis("Level", on: NumericScale(in: 0...10, step: 1))
                let invocation = RadialMenu<Int>.Invocation { _ in values["First"].map { ("First", $0, axis) } }
                let menu = open([RadialItem(3)], invocation: invocation)
                session.send(.step(1))
                session.send(.scroll(by: 1))
                session.send(accept ? .confirm : .cancel)
                do { return try await menu.value } catch { throw InterfaceError.cancelled }
            })
        expectNoDifference(result, accept ? .adjusted(3) : .cancelled)
        expectNoDifference(finished.withLock { $0 }, accept ? ["First"] : ["Restored"])
    }

    @Test func aSubmenuCanBeEnteredAndChosenFromTheKeyboard() async throws {
        let menu = open([RadialItem(7, children: [RadialItem(8), RadialItem(9)])])
        session.send(.step(1))
        session.send(.activate(7))
        session.send(.step(1))
        session.send(.confirm)
        #expect(try await menu.value == .chosen(8))
    }
}
