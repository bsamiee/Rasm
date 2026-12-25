internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct PolicyTests {
    @Test func aSettingsTextStatesOnlyWhatItChanges() throws {
        func read<Policy: Decodable & Equatable>(_ text: String, _ expected: Policy) throws { expectNoDifference(try JSONDecoder().decode(Policy.self, from: Data(text.utf8)), expected) }
        try read(#"{"response": 0.5}"#, StripDynamicsPolicy(response: 0.5))
        try read(#"{"minimumColumnWidth": 240}"#, StripLayoutPolicy(minimumColumnWidth: 240))
        try read(#"{"peekWidth": 40}"#, StashPolicy(peekWidth: 40))
        try read(#"{"snapThreshold": 6}"#, EdgeSnap.Policy(snapThreshold: 6))
        try read(#"{"width": {"_tag": "points", "value": 300}}"#, WindowArrangement.Cascade(width: .points(value: 300)))
        try read(#"{"outer": {"top": 8}, "windowGap": 4}"#, PaddingPolicy(outer: PaddingInsets(top: 8), windowGap: 4))
    }

    @Test(arguments: [0, -1, -Double.infinity, .nan]) func aSwipeTakesAnyVelocityWindow(window: Double) {
        let tracker = VelocityEstimator(.window(seconds: window)).recording(.zero, at: 0).recording(CGPoint(x: 30, y: 0), at: 0.1)
        expectNoDifference(tracker.velocity(releasedAt: CGPoint(x: 30, y: 0), time: 0.1), nil)
    }

    @Test(arguments: Direction.allCases, [StashPolicy(peekWidth: -40), StashPolicy(maxPeekFraction: -1), StashPolicy(maxPeekFraction: 0, peekWidth: 0)])
    func aStashedWindowAlwaysLeavesThePointerSomethingToReach(edge: Direction, policy: StashPolicy) {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let window = StashedWindow(id: 1, edge: edge, restoredFrame: CGRect(x: 100, y: 100, width: 300, height: 200), displayID: 1)
        let visible = window.frame(in: bounds, policy: policy).intersection(bounds)
        let reachable: CGFloat = min(visible.width, visible.height)
        expectNoDifference(reachable, 1)
    }
}
