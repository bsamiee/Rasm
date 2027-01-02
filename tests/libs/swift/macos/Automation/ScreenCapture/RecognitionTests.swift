internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import TestSupport
internal import Testing
internal import Vision

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Candidate: Sendable {
    let string: String
    let boxes: [String: NormalizedRect]
}

private func box(_ x: Double, _ y: Double, _ width: Double = 0.1, _ height: Double = 0.1) -> NormalizedRect { NormalizedRect(x: x, y: y, width: width, height: height) }

private func matches(_ text: String, labels: Set<String>, reach: Int, among candidates: [Candidate]) -> [(text: String, box: NormalizedRect)] {
    Recognition.matches(
        (text: text, box: box(0.1, 0.2, 0.3)), labels: labels, reach: reach, candidates: candidates, text: \.string,
        boundingBox: { candidate, range in candidate.boxes[String(candidate.string[range])] })
}

private func placed(
    _ lines: [(text: String, box: NormalizedRect, trailing: Bool)], over patches: [(x: Double, gray: Double)] = [], in frame: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600),
    delivered: CGSize = CGSize(width: 800, height: 600), policy: Recognition.Policy = .standard
) async throws -> [Automation::RecognizedText] {
    let image = try CGImage.drawn(width: 800, height: 600, fill: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)) { context in
        patches.forEach { patch in
            context.setFillColor(CGColor(srgbRed: patch.gray, green: patch.gray, blue: patch.gray, alpha: 1))
            context.fill(CGRect(x: patch.x, y: 220, width: 20, height: 20))
        }
    }
    return try await Recognition.place(lines, documents: [], in: image, frame: frame, delivered: delivered, policy: policy, using: CIContext(options: [.useSoftwareRenderer: true])).text
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RecognitionTests {

    // --- [PLACEMENT]

    @Test func aLineIsPlacedOnTheDesktopAndInTheImageDelivered() async throws {
        let desktop = CGRect(x: -800, y: 100, width: 800, height: 600)
        let text = try await placed([("Save", box(0.3, 0.35, 0.1, 0.2), true)], over: [(250, 1)], in: desktop, delivered: CGSize(width: 320, height: 240))
        expectNoDifference(text, [.init(text: "Save", frame: CGRect(x: -560, y: 370, width: 80, height: 120), imageFrame: CGRect(x: 96, y: 108, width: 32, height: 48), enabled: true, trailing: true)])
    }

    @Test(
        arguments: [
            (.standard, [128, 255, 192], [false, true, true]), (.standard, [0, 0, 0], [false, false, false]), (.init(enabledContrastRatio: 0, minimumEnabledContrast: 0), [0, 0, 0], [true, true, true])
        ] as [(Recognition.Policy, [Double], [Bool])]) func aLineIsEnabledByItsContrastAgainstTheStrongest(policy: Recognition.Policy, grays: [Double], enabled: [Bool]) async throws
    {
        let columns = [0.05, 0.3, 0.55]
        let lines: [(text: String, box: NormalizedRect, trailing: Bool)] = columns.map { x in ("Line", box(x, 0.35, 0.1, 0.2), false) }
        let patches: [(x: Double, gray: Double)] = zip(columns, grays).map { (x: Double, gray: Double) in (800 * x + 10, gray / 255) }
        let text = try await placed(lines, over: patches, policy: policy)
        expectNoDifference(text.map(\.enabled), enabled)
    }

    @Test func aPlaceNoImageCanHoldIsRefused() async {
        await #expect(throws: AutomationError.refused) { try await placed([("Wide", box(2, 0, 0.5, 0.5), false)], delivered: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 100)) }
    }

    // --- [LABELS]

    @Test func theFirstReadingThatHoldsALabelGivesItsLongestOne() {
        let readings = [
            Candidate(string: "Save As now", boxes: ["Save As": box(0, 0, 0, 0)]), Candidate(string: "File   Save As", boxes: ["Save As": box(0.2, 0.2, 0.15)]),
            Candidate(string: "Save As", boxes: ["Save As": box(0.1, 0.2, 0.3)])
        ]
        let matched = matches("Save A5 now", labels: ["Save As", "Save"], reach: 2, among: readings)
        expectNoDifference(matched.map(\.text), ["Save As"])
        expectNoDifference(matched.map(\.box), [box(0.2, 0.2, 0.15)])
    }

    @Test func aLabelKeepsItsWhitespaceAfterAnEmojiAndADecomposedAccent() {
        let label = "Save   As"
        let target = box(0.25, 0.4, 0.3)
        let reading = Candidate(string: "👩🏽‍💻 cafe\u{301} Save   As now", boxes: [label: target])
        let hits = matches("Save A5", labels: ["Save", label], reach: 2, among: [reading])
        expectNoDifference(hits.map(\.text), [label])
        expectNoDifference(hits.map(\.box), [target])
    }

    @Test(arguments: [("other", ["A B C D", "D E", "A B C D"]), ("   ", []), ("B", ["B"])]) func aLabelInsideALongerOneIsNotNamedAgain(text: String, named: [String]) {
        let reading = Candidate(string: "A B C D E A B C D", boxes: ["A B C D": box(0.1, 0.1, 0.2), "B": box(0.15, 0.1, 0.05), "C D": box(0.2, 0.1), "D E": box(0.25, 0.1)])
        expectNoDifference(matches(text, labels: ["A B C D", "B", "C D", "D E"], reach: 4, among: [reading]).map(\.text), named)
    }
}
