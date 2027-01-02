internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct TextTransitionTests {
    @Test func overlappingGlyphsAreEachRevealedOnce() {
        let kept = [9..<19, 0..<10, 12..<14, 19..<25, 30..<30, 26..<(.infinity)].enumerated().map { index, span in (index, span as Range<Float>) }.separated { $0.1 }
        #expect(kept.map(\.span) == [0..<10, 10..<19, 19..<25])
        #expect(kept.map(\.element.0) == [1, 0, 3])
    }

    @Test func clippedGlyphsKeepTheOriginalRanksInConsecutiveShaderSlots() throws {
        let line = TextTransition.Line(span: 0..<20, slots: [.init(span: 0..<5, rank: 16_777_216), .init(span: 2..<8, rank: 16_777_217), .init(span: 8..<10, rank: -1)])
        let record = effect_text_transition(elapsed: 16_777_218, stagger: 1, duration: 4, rise: 0, blur: 0, grain: 0, softness: 0, vertical: 0, leaving: 0, lines: 1)
        let bytes = record.rows([line], side: nil).bytes
        let start = MemoryLayout<effect_text_transition>.stride + MemoryLayout<effect_text_line>.stride
        let stride = MemoryLayout<effect_text_slot>.stride
        try #require(bytes.count == start + 3 * stride)
        let slots = unsafe bytes.withUnsafeBytes { buffer in (0..<3).map { index in unsafe buffer.loadUnaligned(fromByteOffset: start + index * stride, as: effect_text_slot.self) } }
        expectNoDifference(slots.map(\.start), [0, 5, 8])
        expectNoDifference(slots.map(\.end), [5, 8, 10])
        expectNoDifference(slots.map(\.time), [0.5, 0.25, 1])
        expectNoDifference(slots.map(\.seed), [16_777_216, 16_777_217, .max])
    }

    @Test func aTextLeavesRoomForTheWayItsLettersCome() {
        let profile = TextTransition.Profile(rise: 6, blur: 2)
        let padding = [Axis.horizontal, .vertical].map { axis in TextTransition(elapsed: 0, stagger: 0, duration: 1, axis: axis, profile: profile).displayPadding }
        expectNoDifference(padding, [EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0), EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)])
    }
}
