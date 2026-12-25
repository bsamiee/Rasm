internal import CustomDump
internal import Interface
internal import SwiftUI
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private func origins(of widths: [CGFloat], in width: CGFloat, height: CGFloat? = nil, direction: LayoutDirection = .leftToRight, _ layout: FlowLayout) -> [CGPoint] {
    var origins: [Int: CGPoint] = [:]
    let content = layout {
        ForEach(Array(widths.enumerated()), id: \.offset) { index, width in
            Color.clear.frame(width: width, height: 10).onGeometryChange(for: CGPoint.self) { geometry in
                geometry.frame(in: .named("flow")).origin
            } action: { origin in
                origins[index] = origin
            }
        }
    }.frame(width: width, height: height, alignment: .topLeading).coordinateSpace(.named("flow")).environment(\.layoutDirection, direction)
    let host = Offscreen().host(content)
    return withExtendedLifetime(host) { widths.indices.compactMap { origins[$0] } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct FlowLayoutTests {
    private let flow = FlowLayout(spacing: 4, lineSpacing: 2)

    @Test(arguments: [(CGFloat(128), [0, 0, 0]), (127, [0, 0, 12]), (83, [0, 12, 24])] as [(CGFloat, [CGFloat])]) func aLineBreaksWhereTheNextItemNoLongerFits(width: CGFloat, tops: [CGFloat]) {
        expectNoDifference(origins(of: [40, 40, 40], in: width, flow).map(\.y), tops)
    }

    @Test func balancedLinesCarryAnItemDownInPlaceOfLeavingItAlone() {
        let widths: [CGFloat] = [40, 40, 40, 40]
        var balanced = flow
        balanced.lineBreaking = .balanced
        expectNoDifference(origins(of: widths, in: 130, flow).map(\.y), [0, 0, 0, 12])
        expectNoDifference(origins(of: widths, in: 130, balanced).map(\.y), [0, 0, 12, 12])
    }

    @Test func itemsRunFromTheRightInARightToLeftLanguage() { expectNoDifference(origins(of: [40, 30], in: 100, direction: .rightToLeft, flow).map(\.x), [60, 26]) }

    @Test func aVerticalFlowFillsColumns() {
        var columns = flow
        columns.axis = .vertical
        expectNoDifference(origins(of: [40, 40, 40], in: 100, height: 30, columns), [.zero, CGPoint(x: 0, y: 14), CGPoint(x: 42, y: 0)])
    }
}
