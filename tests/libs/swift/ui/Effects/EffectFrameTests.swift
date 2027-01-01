internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Rendering
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

extension EffectDraw {
    func placed<Record: BitwiseCopyable>(as type: Record.Type, in frame: EffectFrame, _ location: SourceLocation = #Testing::sourceLocation) throws -> (head: Record, payload: Data) {
        try #require(authored.name == String(describing: type), "\(refusals)", sourceLocation: location)
        let bytes = try placed(in: frame, passes: 1).record
        let stride = MemoryLayout<Record>.stride
        try #require(bytes.count >= stride, sourceLocation: location)
        let head = unsafe bytes.withUnsafeBytes { buffer in unsafe buffer.loadUnaligned(as: type) }
        return (head, bytes.dropFirst(RecordArena.aligned(stride)))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectFrameTests {
    private static let tall = EffectFrame(bounds: CGRect(x: 0, y: 0, width: 3, height: 101), context: .idle, raster: SIMD2(2, 51))

    @Test func eachAxisKeepsItsOwnPitchAtAReducedResolution() {
        let wide = EffectFrame(bounds: CGRect(x: 0, y: 0, width: 101, height: 3), context: .idle, raster: SIMD2(51, 2))
        expectNoDifference(Self.tall.pixelSize, CGSize(width: 1.5, height: 101.0 / 51))
        expectNoDifference(wide.pixelSize, CGSize(width: 101.0 / 51, height: 1.5))
    }

    @Test func anInactiveLimitSkipsBothTheDrawingAndItsMask() throws {
        let hidden = Blur(radius: -1).limited(to: .clouds(drift: CGVector(dx: 1, dy: 0)), mix: 0)
        let unmeasured = EffectFrame(size: .zero)
        #expect(hidden.drivers.isEmpty)
        #expect(hidden.refusals(in: Self.tall).isEmpty)
        #expect(hidden.passes(in: Self.tall).isEmpty)
        #expect(try hidden.sweeps(in: unmeasured).isEmpty)
        #expect(try hidden.reach(in: unmeasured) == .zero)
    }

    @Test func aReversedLayerOrAnInvalidPitchHasNoPixelRectangle() {
        let reversed = EffectFrame(size: CGSize(width: -10, height: 10))
        let empty = EffectFrame(bounds: Self.tall.bounds, context: .idle, raster: SIMD2(0, 50))
        let infinite = EffectFrame(bounds: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10), context: .idle, raster: SIMD2(10, 10))
        [reversed, empty, infinite].forEach { frame in
            #expect(frame.pixels == .zero)
            #expect(frame.part == nil)
            #expect(frame.layer == nil)
        }
    }

    @Test(arguments: [CGFloat.nan, .infinity, -.infinity, -1]) func aViewCannotHideAnInvalidSampleDistance(distance: CGFloat) throws {
        let extent = CGSize(width: distance, height: 2)
        let shader = EffectDraw.plain
        let passes: [InlinePass] = [.layer(shader, maxSampleOffset: extent, spread: .zero), .distortion(shader, maxSampleOffset: .zero, spread: extent), .gaussianBlur(radius: distance)]
        let window = Self.tall.bounds.size
        let failure: RenderingError = distance.isFinite ? .unmet(.parameters) : .samplingExtent
        passes.forEach { pass in #expect(pass.checked(within: window).refusal == failure) }
        let draw = EffectDraw(Float.zero, reach: extent, spread: .zero)
        #expect(try draw.reach(in: Self.tall) == .whole)
    }

    @Test func aFieldAddsToTheReadWindowWithoutGrowingThePaintedArea() {
        let layer = InlinePass.layer(EffectDraw.plain, maxSampleOffset: CGSize(width: 2, height: 5), spread: CGSize(width: 4, height: 3))
        let shown = layer.checked(within: CGSize(width: 5, height: 10), fieldReach: 2)
        #expect(shown.configuration?.reach == CGSize(width: 5, height: 7))
        #expect(shown.spread == CGSize(width: 4, height: 3))
    }

    @Test func partsOfAFrameMeetAtOneEdgeAndCoverEveryRow() throws {
        let parts = try PictureWindows(over: SIMD2(2, 51), reading: .zero, side: 29).windows().map(Self.tall.part)
        let starts = parts.map { part in -part.bounds.minY }
        expectNoDifference(parts.map(\.raster), [SIMD2(2, 29), SIMD2(2, 22)])
        expectNoDifference(starts, [0, 29 * (101.0 / 51)])
        let last = try #require(parts.last)
        let height = try #require(last.canvas?.height)
        #expect(abs(height - last.bounds.minY - 101) < 1e-9)
    }

    @Test(arguments: [(nil, 7.5, true), (Following(.value(0.25)), 1.875, true), (Following(.ramp(from: .zero, to: SIMD3(1, 0, 0))), 7.5, false)] as [(Following?, Float, Bool)])
    func inlineAndTextureDrawsPlaceTheRecordBeforeItsPayload(following: Following?, radius: Float, fixed: Bool) throws {
        struct Ring: BitwiseCopyable {
            let radius: Float
            let color: SIMD4<Float>
        }
        let storage = try RecordStorage<Ring>(fields: [.init("radius", \.radius), .init("color", \.color)])
        let ring = Ring(radius: 7.5, color: SIMD4(0.125, 0.5, 0.75, 1))
        let members = Varying(Double(ring.radius), follows: following).members(at: \Ring.radius, storage: storage)
        let tail = Data([0xE1, 0x36])
        let draw = EffectDraw(ring, storage: storage, members: members, payload: RecordRows(bytes: tail))
        try [false, true].forEach { texture in
            let placed = try draw.placed(in: Self.tall, passes: 1, on: texture)
            let stride = MemoryLayout<SIMD8<Float>>.stride
            try #require(placed.record.count == stride + tail.count)
            let prefix = placed.record.bytes.load(fromByteOffset: 0, as: SIMD8<Float>.self)
            #expect(prefix == SIMD8(radius, 0, 0, 0, 0.125, 0.5, 0.75, 1))
            #expect(placed.record.dropFirst(stride) == tail)
            #expect(placed.chain.isEmpty == fixed)
        }
    }
}
