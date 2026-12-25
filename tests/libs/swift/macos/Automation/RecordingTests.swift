internal import CoreGraphics
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct RecordingTests {
    private static let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private static let beside = display.offsetBy(dx: display.width, dy: 0)

    private func framing(_ wanted: Set<CGWindowID>, among stack: [(number: CGWindowID, frame: CGRect, onScreen: Bool)], on displays: [CGRect] = [display, beside]) -> Recording.Framing {
        let area = stack.filter { row in wanted.contains(row.number) }.reduce(CGRect.null) { joint, row in joint.union(row.frame) }
        return Recording.Framing(
            wanted, over: area, on: displays,
            among: stack.map { row in InstanceState.Window(owner: 501, number: row.number, frame: row.frame, layer: 0, onScreen: row.onScreen, presented: row.onScreen) })
    }

    @Test(arguments: [([(1, true)], Recording.Framing.application), ([(1, true), (2, true)], .application), ([(2, true), (1, true)], .windows), ([(2, false), (1, true)], .application)])
    func recordsTheApplicationUnlessAnotherOfItsWindowsCoversTheOneAsked(stack: [(CGWindowID, Bool)], expected: Recording.Framing) {
        #expect(framing([1], among: stack.map { number, onScreen in (number, CGRect(x: 100, y: 100, width: 300, height: 200), onScreen) }) == expected)
    }

    @Test func leavesOutAWindowThatShowsBetweenTheOnesAsked() {
        let frames = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 300, y: 0, width: 100, height: 100), CGRect(x: 150, y: 0, width: 100, height: 100)]
        let stack = zip(1..., frames).map { number, frame in (CGWindowID(number), frame, true) }
        #expect(framing([1, 2], among: stack) == .windows)
        #expect(framing([1, 2], among: Array(stack.prefix(2))) == .application)
        #expect(framing([1, 2], among: stack.prefix(2) + [(3, Self.beside, true)]) == .application)
    }

    @Test(arguments: [(CGRect(x: 100, y: 100, width: 300, height: 200), false), (CGRect(x: 900, y: 0, width: 200, height: 100), true), (CGRect(x: 0, y: 2000, width: 200, height: 100), true)])
    func recordsAWindowByItselfWhereNoOneDisplayShowsIt(frame: CGRect, onScreen: Bool) { #expect(framing([1], among: [(1, frame, onScreen)]) == .window(1)) }
}
