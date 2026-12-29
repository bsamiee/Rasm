internal import Containers
internal import CoreGraphics
internal import Effects
internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    private init<Drawn: RenderedTransition>(_ transition: Drawn, _ regime: String, reading maps: @escaping @Sendable (Stage) async throws(any Error) -> TransitionMaps = { _ in TransitionMaps() }) {
        self = Self(Drawn.self, regime) { stage in
            let maps = try await maps(stage)
            return { step, graph throws(RenderingError) in
                try transition.encode(from: stage.photograph(at: 0), progress: step.isMultiple(of: 2) ? 0.4 : 0.6, into: stage.output, graph: &graph, to: stage.photograph(at: 1), reading: maps)
            }
        }.shows(light: 0.02...2.5, detail: 0.005...3, changed: 0.1...1)
    }

    // --- [WORKLOADS]

    @ListBuilder<Workload> static var transitions: [Self] {
        let flats: KeyValuePairs<String, PictureTransition<FlatGeometry>> = [
            "crossfade": .crossfade, "clock-wipe": .clockWipe, "meniscus": .meniscus, "wind": .wind, "squeeze": .squeeze, "closing-grid": .closingGrid, "rising-dust": .risingDust,
            "displacement": .displacement, "swirl": .swirl, "pixelate": .pixelate
        ]
        flats.map { name, transition in Self(transition, name) }
        Self(PictureTransition<FlatGeometry>.zoom.with { moving in moving.scene.frame.taps = 32 }, "zoom-32-taps")
        Self(PictureTransition<FlatGeometry>.whip.with { moving in moving.scene.frame.taps = 32 }, "whip-32-taps")
        let extent = SIMD2<Float>(Stage.fullHD)
        Self(PictureTransition<FlatGeometry>.defocus.with { lens in lens.scene.camera.defocus = 40 / extent.y }, "defocus-40-pixels")
        Self(PictureTransition<FlatGeometry>.depth.with { push in push.scene.camera.steps = 8 }, "depth-8-steps") { stage in
            let distances = try await stage.distances()
            return TransitionMaps(sourceDepth: distances, destinationDepth: distances)
        }
        Self(PictureTransition<effect_transition_prisms>.cards.with { cards in cards.geometry.count = SIMD2(24, 0) }, "24-cards")
        Self(PictureTransition<effect_transition_panels>.foldingScreen, "folding-screen")
        Self(PictureTransition<effect_transition_page>.pagePeel, "page-peel")
        Self(
            PictureTransition<FlatGeometry>.motionMorph.with { morph in
                let field = shading_motion_field(across: SIMD2(extent.x, 0), down: SIMD2(0, extent.y), span: 1, moment: 0, confident: 0, fit: .stretched)
                (morph.scene.motion, morph.scene.returning) = (field, field)
                morph.scene.returning.span = -1
            }, "morph-by-motion"
        ) { stage in
            let motion = try await stage.expansion()
            return TransitionMaps(motion: motion, returning: motion)
        }
        Self(PictureTransition<effect_transition_shatter>.breakingPane.with { pane in pane.geometry.cracks.radials = 16 }, "16-cracks")
        Self(PictureTransition<effect_transition_shatter>.blast, "blast")
        Self(PictureTransition<effect_transition_shatter>.crazedPane, "crazed-pane")
        Self(GenieTransition(target: CGRect(x: 883, y: 497, width: 154, height: 86)), "into-the-dock")
        Self(ContainerTransition(from: CGRect(x: 192, y: 108, width: 768, height: 432), to: CGRect(x: 672, y: 378, width: 1_056, height: 594)), "between-frames")
        pieces.map { workload in workload.shows(light: 0.02...2, detail: 0.02...3, changed: 0.05...1) }
    }

    @ListBuilder<Workload> private static var pieces: [Self] {
        let covered = PictureParticles(pairing: .covered(by: .light), turbulence: .share(1.0 / 1_280))
        Self(covered.with { pieces in pieces.pairing = .place }, "by-place")
        Self(covered, "covered-by-light")
        Self(
            covered.with { pieces in
                let side = 128
                pieces.pairing = .points(
                    (0..<(side * side)).map { index in
                        let (across, down) = (Double(index % side) / Double(side), Double(index / side) / Double(side))
                        return PictureParticles.Pair(from: UnitPoint(x: across, y: down), to: UnitPoint(x: 1 - down, y: across))
                    })
            }, "by-points")
        Self(PictureParticles.self, "sorted-by-light") { stage in
            let ring = try FrameRing(device: stage.device, label: "Sorting")
            let frame = EffectFrame(covering: stage.output)
            let sorted = try await covered.sorting(stage.photograph(at: 0), to: stage.photograph(at: 1), over: stage.size, in: frame, on: ring)
            return { step, graph throws(RenderingError) in
                try sorted.encode(from: stage.photograph(at: 0), progress: step.isMultiple(of: 2) ? 0.4 : 0.6, into: stage.output, graph: &graph, to: stage.photograph(at: 1), in: frame)
            }
        }
    }
}
