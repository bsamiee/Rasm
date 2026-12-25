internal import Color
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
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

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try validate()
            try destination.requireExtent(of: [source])
            let (width, height) = (source.width, source.height)
            let pixels = width * height
            try RenderingError.require(dotCount <= pixels, .capacity(dotCount, limit: pixels))
            let mostRounds = max(1, (1 << 27) / max(1, pixels))
            try RenderingError.require(Int(rounds) <= mostRounds, .capacity(Int(rounds), limit: mostRounds))
            let columns = min(width, max(1 + (dotCount - 1) / height, Int((Double(dotCount) * Double(width) / Double(height)).squareRoot().rounded(.up))))
            let rows = 1 + (dotCount - 1) / columns
            let storage = try session.resources(of: Self.self, for: (width, height, dotCount, seed, jitter), in: graph) { allocator throws(RenderingError) in
                (
                    hasDots: OSAllocatedUnfairLock(initialState: false),
                    seeds: try (0..<2).map { index throws(RenderingError) in
                        try allocator.texture(width: columns, height: rows, pixelFormat: .rg32Float, label: "Finishing.StippleSeeds.\(index)")
                    }, state: try allocator.buffer(of: UInt32.self, count: pixels + Int(stipple_sum_words) * dotCount, label: "Finishing.StippleState")
                )
            }
            let (labels, neighbors, field) = try EffectLibrary.jumpFlood(width: width, height: height, session: session, in: graph)
            let maximum = Float(max(width, height))
            let weights = Gamut.sRGB.luminanceWeights
            let space = context.destination.stored(in: source.pixelFormat).linear
            let light = { (color: Color) in
                let light = EffectContext.convertLinearDisplayP3(context.resolveRGBA(color), to: space)
                return light * SIMD4(light.w, light.w, light.w, 1)
            }
            let record = Pass.Argument.value(
                StipplingParameters(
                    ink: light(ink), paper: light(paper), luminance: .init(x: weights.x, y: weights.y, z: weights.z), leastRadius: min(radius.lowerBound, maximum),
                    greatestRadius: min(radius.upperBound, maximum), jitter: jitter, relaxation: relaxation, power: densityPower, faint: faintDotThreshold, width: UInt32(width), height: UInt32(height),
                    columns: UInt32(columns), rows: UInt32(rows), dots: UInt32(dotCount), seed: seed))
            let state = Pass.Argument.buffer(storage.state)
            func stage(_ kernel: String, _ textures: [(any MTLTexture)?], width: Int? = nil, height: Int? = nil) -> Pass {
                Pass(
                    kernel, bindings: Pass.bindings(textures, buffers: [record]).merging([.buffer(2): state]) { _, held in held }, library: .rendering,
                    grid: width.flatMap { width in height.map { height in .threads(MTLSize(width: width, height: height, depth: 1)) } })
            }
            func flood(_ seeds: any MTLTexture) -> [Pass] {
                [
                    Pass.fill(storage.state, range: 0..<storage.state.length, value: 0), stage("stipple_stamp", [seeds], width: columns, height: rows),
                    stage("stipple_labels", [labels], width: width, height: height)
                ] + neighbors
            }
            func round(_ picture: any MTLTexture, from seeds: any MTLTexture, into moved: any MTLTexture) -> [Pass] {
                flood(seeds) + [stage("stipple_measure", [picture, field], width: width, height: height), stage("stipple_centroid", [moved, seeds])]
            }
            try EffectLibrary.filter(Self.self, source: source, image: nil, destination: destination, context: context, session: session, into: &graph) { input, output, graph throws(RenderingError) in
                let settled = max(0, Int(rounds) - 1)
                let first = settled.isMultiple(of: 2) ? storage.seeds[0] : storage.seeds[1]
                let settling = [Pass("stipple_seeds", bindings: Pass.bindings([first], buffers: [record]), library: .rendering)]
                    + (0..<settled).flatMap { index in
                        let here = (settled - index) % 2
                        return round(input, from: storage.seeds[here], into: storage.seeds[1 - here])
                    }
                switch (context.frameTiming, storage.hasDots.withLock { $0 }) {
                case (nil, _): try EffectLibrary.encode(settling, into: &graph)
                case (.some, true): ()
                case (.some, false):
                    try graph.prepare(storage.seeds[0], onSubmission: { storage.hasDots.withLock { $0 = true } }, { graph throws(RenderingError) in try EffectLibrary.encode(settling, into: &graph) })
                }
                let relaxed = rounds > 0 ? round(input, from: storage.seeds[0], into: storage.seeds[1]) + [Pass.copy(from: storage.seeds[1], to: storage.seeds[0])] : []
                return relaxed + flood(storage.seeds[0]) + [stage("stipple_dots", [output, input, field, storage.seeds[0]])]
            }
        }
    }
}
