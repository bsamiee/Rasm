internal import Color
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

extension FinishingEffect {
    @MemberwiseInit(.public) public struct Stipple: ComputeEffect, Equatable {
        public var dotCount: Int
        public var radius: ClosedRange<Float>
        public var rounds: UInt8
        public var ink: Color
        public var paper: Color
        public var seed: UInt32 = 0
        public var jitter: Float = 0.7
        public var relaxation: Float = 0.85
        public var densityPower: Float = 1
        public var faintDotThreshold: Float = 0.12

        public var authoredColors: Set<Color> { [ink, paper] }

        internal func validate() throws(RenderingError) {
            try RenderingError.require(dotCount > 0 && radius.lowerBound >= 0 && radius.upperBound.isFinite, .parameters)
            try RenderingError.require(rounds <= 64, .capacity(Int(rounds), limit: 64))
            try RenderingError.require(densityPower.isFinite && densityPower > 0 && [jitter, relaxation, faintDotThreshold].allSatisfy { 0...1 ~= $0 }, .parameters)
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try validate()
            try textures.destination.requireExtent(of: [source])
            let (width, height) = (source.width, source.height)
            let pixels = width * height
            try RenderingError.require(dotCount <= pixels, .capacity(dotCount, limit: pixels))
            let mostRounds = max(1, (1 << 27) / max(1, pixels))
            try RenderingError.require(Int(rounds) <= mostRounds, .capacity(Int(rounds), limit: mostRounds))
            let columns = min(width, max(1 + (dotCount - 1) / height, Int((Double(dotCount) * Double(width) / Double(height)).squareRoot().rounded(.up))))
            let rows = 1 + (dotCount - 1) / columns
            let storage = try textures.session.resources(of: Self.self, for: (width, height, dotCount, seed, jitter), in: graph) { allocator throws(RenderingError) in
                (
                    hasDots: OSAllocatedUnfairLock(initialState: false),
                    seeds: try (0..<2).map { index throws(RenderingError) in try allocator.texture(width: columns, height: rows, pixelFormat: .rg32Float, label: "Finishing.StippleSeeds.\(index)") },
                    state: try allocator.buffer(of: UInt32.self, count: pixels + Int(stipple_sum_words) * dotCount, label: "Finishing.StippleState"),
                    sites: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Unorm, label: "Finishing.StippleSites")
                )
            }
            let nearest = [Pass.plan(imaging_distance_transform(first: 0b0001).plan(of: storage.sites, sites: storage.sites))]
            let maximum = Float(max(width, height))
            let space = frame.context.destination.stored(in: source.pixelFormat).linear
            let light = { (color: Color) in
                let light = EffectContext.convertLinearDisplayP3(frame.context.resolveRGBA(color), to: space)
                return light * SIMD4(light.w, light.w, light.w, 1)
            }
            let record = Pass.Argument.value(
                Stippling(
                    ink: light(ink), paper: light(paper), luminance: .init(space.gamut.luminanceWeights), least_radius: min(radius.lowerBound, maximum),
                    greatest_radius: min(radius.upperBound, maximum), jitter: jitter, relaxation: relaxation, power: densityPower, faint: faintDotThreshold, width: UInt32(width),
                    height: UInt32(height), columns: UInt32(columns), rows: UInt32(rows), dots: UInt32(dotCount), seed: seed))
            let buffers: [Pass.Argument?] = [record, nil, .buffer(storage.state)]
            let dots = Pass.Grid.threads(MTLSize(width: columns, height: rows, depth: 1))
            let placed = Pass.Grid.threads(MTLSize(width: width, height: height, depth: 1))
            func stage(_ kernel: String, _ textures: [(any MTLTexture)?], grid: Pass.Grid? = nil) -> Pass {
                Pass(kernel, bindings: Pass.bindings(textures, buffers: buffers), library: .imaging, grid: grid)
            }
            func cells(around seeds: any MTLTexture) -> [Pass] {
                [Pass.fill(storage.state, range: 0..<storage.state.length, value: 0), stage("stipple_stamp", [seeds], grid: dots), stage("stipple_labels", [storage.sites], grid: placed)] + nearest
            }
            func round(_ picture: any MTLTexture, from seeds: any MTLTexture, into moved: any MTLTexture) -> [Pass] {
                cells(around: seeds) + [stage("stipple_measure", [picture, storage.sites], grid: placed), stage("stipple_centroid", [moved, seeds])]
            }
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                func settle() -> [Pass] {
                    let count = max(0, Int(rounds) - 1)
                    let first = storage.seeds[count % 2]
                    return [Pass("stipple_seeds", bindings: Pass.bindings([first], buffers: [record]), library: .imaging)]
                        + (0..<count).reversed().flatMap { index in round(input, from: storage.seeds[(index + 1) % 2], into: storage.seeds[index % 2]) }
                }
                let settling: [Pass] =
                    switch (frame.context.frameTiming, storage.hasDots.withLock { $0 }) {
                    case (nil, _): settle()
                    case (.some, true): []
                    case (.some, false): try graph.prepare(storage.seeds[0], onSubmission: { storage.hasDots.withLock { $0 = true } }) { _ in settle() } ?? []
                    }
                let relaxed = rounds > 0 ? round(input, from: storage.seeds[0], into: storage.seeds[1]) + [Pass.copy(from: storage.seeds[1], to: storage.seeds[0])] : []
                return settling + relaxed + cells(around: storage.seeds[0]) + [stage("stipple_dots", [output, input, storage.sites, storage.seeds[0]])]
            }
        }
    }
}
