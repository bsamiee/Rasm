internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Vector
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let glyphStyles: KeyValuePairs<String, GlyphFieldStyle> = [
    "extrude": .extrude(face: SIMD4(0.95, 0.92, 0.88, 1), wall: SIMD4(0.28, 0.32, 0.45, 1), displacement: SIMD2(12, 16), bevel: 2, light: SIMD2(0.6, -0.8), steps: 32),
    "neon": .neon(
        core: SIMD4(1, 0.95, 0.9, 1), gas: SIMD4(1, 0.25, 0.55, 1), bloom: SIMD4(0.95, 0.15, 0.45, 0.8), wall: SIMD4(0.1, 0.1, 0.14, 1), radius: 2.5, bloomRadius: 12, wallRadius: 4,
        wallOffset: SIMD2(4, 4), power: 1.8), "ink": .ink(tint: SIMD4(0.1, 0.1, 0.14, 1), spread: 1.5, strokeWidth: 2, fiberScale: 4)
]

private let atlasGlyphs = 32

private func sampleGlyphOutlines(_ count: Int) -> [GlyphOutline] {
    (0..<count).map { index in
        let angle = Float(index) * 0.4
        let center = SIMD2<Float>(0.5, 0.5)
        let radius: Float = 0.34
        let first = center + radius * SIMD2(cos(angle), sin(angle))
        let second = center + radius * SIMD2(cos(angle + 2.094), sin(angle + 2.094))
        let third = center + radius * SIMD2(cos(angle + 4.188), sin(angle + 4.188))
        let contour: [VectorSegment] = [
            .quadratic(first, (first + second) * 0.5 + SIMD2(0.08, -0.06), second), .quadratic(second, (second + third) * 0.5 + SIMD2(-0.06, 0.08), third),
            .quadratic(third, (third + first) * 0.5 + SIMD2(0.05, 0.05), first)
        ]
        return GlyphOutline(contours: [contour])
    }
}

private func samplePlotTracks(_ count: Int, resolution: Resolution, frame: Int) -> [PathVisualization.Track] {
    let medium = DryMedium(color: SIMD4(0.18, 0.14, 0.12, 0.9), grainSize: 3, pressureCurve: 1.2, tiltResponse: 0.4, opacity: 0.9, seed: 5)
    return (0..<count).map { index in
        let baseline = Float(resolution.height) * (Float(index) + 0.5) / Float(max(1, count))
        let points = (0..<12).map { step -> PlotStroke.Point in
            let progress = Float(step) / 11
            let xCoord = Float(resolution.width) * (0.05 + 0.9 * progress)
            let yCoord = baseline + sin(progress * 9 + Float(index + frame)) * 28
            return PlotStroke.Point(SIMD2(xCoord, yCoord), radius: 2 + 2.5 * sin(progress * .pi))
        }
        let stroke = PlotStroke(points)
        let treatment: PathVisualization.Treatment =
            switch index % 3 {
            case 0: .reveal(progress: frame == 0 ? 0.65 : 0.9, color: SIMD4(0.2, 0.75, 0.95, 1))
            case 1: .pigment(medium: medium, pressureRadius: 4, tilt: SIMD2(0.2, -0.15), progress: frame == 0 ? 0.75 : 1)
            default: .link(color: SIMD4(0.95, 0.6, 0.2, 0.9), highlight: SIMD4(1, 0.95, 0.6, 1), spacing: 32, pulseLength: 10, speed: 60, time: Float(frame) * 0.4, arrow: SIMD2(6, 4))
            }
        return PathVisualization.Track(stroke, treatment: treatment)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerVector() {
    registerScenes()
    registerGlyphs()
    registerStrokes()
}

private func registerScenes() {
    let resolution = Resolution.fullHD
    [8, 64, 1_024].forEach { count in
        let name = "VectorScene.init"
        Benchmark(name, configuration: Measurement.current.configuration(tags: ["paths": "\(count)"])) { (_: Benchmark, paths: [VectorPath]) in
            blackHole(resolution.vectorScene(paths))
        } setup: {
            vectorPaths(count, resolution: resolution)
        }?.afterMeasuring([VectorPath].self) { paths in
            let scene = resolution.vectorScene(paths)
            let placed = Claim("paths placed", Float(scene.pathIndices.count), in: Float(count)...Float(count))
            try hold([placed, Claim("curves stored", Float(scene.curves.count), in: 4...(.greatestFiniteMagnitude))], for: name, at: 0)
        }
    }

    [64, 1_024].forEach { count in
        [("held", false), ("changed", true)].forEach { regime, changes in
            registerMetalWorkload("Pass.vector", tags: ["paths": "\(count)", "scene": regime]) { resolution async throws(RenderingError) in
                let paths = [Float(0), 0.25].map { phase in vectorPaths(count, resolution: resolution, phase: phase) }
                let held = resolution.vectorScene(paths[0])
                let output = try resolution.output()
                return Workload(passes: { step in [.vector(changes ? resolution.vectorScene(paths[cycling: step]) : held, into: output)] }) { _, read in
                    let picture = try await read(output)
                    let overlap = Float(count) * vectorPathArea / Float(resolution.width * resolution.height)
                    return [Claim("mean coverage", picture.mean().w, in: (0.4 * (1 - exp(-overlap)))...1), Claim("light", picture.light, in: 0.02...1)]
                }
            }
        }
    }
}

private func registerGlyphs() {
    glyphStyles.forEach { name, style in
        registerMetalWorkload("GlyphAtlas.buildAndRender", tags: ["style": name, "glyphs": "\(atlasGlyphs)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let built = try GlyphAtlas.build(sampleGlyphOutlines(atlasGlyphs), tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: output.device)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode([built.pass, built.atlas.render(glyph: step % atlasGlyphs, into: output, style: style)])
            } answer: { _, picture in
                [picture.drawn(on: 0.005...1)]
            }
        }
    }

    [64, 512].forEach { glyphCount in
        registerMetalWorkload("GlyphVisualization.draw", tags: ["glyphs": "\(glyphCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let outlines = sampleGlyphOutlines(16)
            let instances = [Float(0), 0.04].map { shift in
                let cols = outlines.count
                let rows = max(1, (glyphCount + cols - 1) / cols)
                return (0..<glyphCount).map { index in
                    let col = Float(index % cols)
                    let row = Float(index / cols)
                    let scaleX = 1.6 / Float(cols)
                    let scaleY = 1.6 / Float(rows)
                    let offsetX = -0.85 + col * (1.7 / Float(cols)) + shift
                    let offsetY = -0.85 + row * (1.7 / Float(rows))
                    let matrix = simd_float4x4(columns: (SIMD4(scaleX, 0, 0, 0), SIMD4(0, scaleY, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(offsetX, offsetY, 0, 1)))
                    return GlyphVisualization.Instance(outlines[index % outlines.count], clipTransform: matrix, color: SIMD4(0.92, 0.94, 0.98, 1))
                }
            }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(GlyphVisualization.draw(instances[cycling: step], into: output, load: .clear))
            } answer: { _, picture in
                let ink = picture.mean()
                return [Claim("coverage", ink.w, in: 0.03...0.5), Claim("red over coverage", ink.x / ink.w, in: 0.9...0.94), Claim("blue over coverage", ink.z / ink.w, in: 0.96...1)]
            }
        }
    }
}

private func registerStrokes() {
    [32, 256].forEach { trackCount in
        registerMetalWorkload("PathVisualization.draw", tags: ["tracks": "\(trackCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let paper = try scalarR16Texture(device: output.device, width: 256, height: 256, frame: 0)
            let substrate = try DryMedium.Substrate(height: paper, heightRange: 0...1)
            let tracks = (0...1).map { frame in samplePlotTracks(trackCount, resolution: resolution, frame: frame) }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(PathVisualization.draw(tracks[cycling: step], into: output, substrate: substrate, load: .clear))
            } answer: { _, picture in
                [picture.drawn(on: 0.005...0.98)]
            }
        }
    }

    registerMetalWorkload("GlyphVisualization.dryMedia") { resolution async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution, of: .cutout)
        let paper = try scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0)
        let medium = DryMedium(color: SIMD4(0.16, 0.14, 0.12, 0.92), grainSize: 3, pressureCurve: 1.15, tiltResponse: 0.35, opacity: 0.9, seed: 3)
        let substrate = try DryMedium.Substrate(height: paper, heightRange: 0...1)
        return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
            try graph.encode(GlyphVisualization.dryMedia(surfaces.natural[cycling: step], into: surfaces.output, medium: medium, substrate: substrate))
        } answer: { _, picture in
            [picture.drawn(on: 0.005...0.98)]
        }
    }
}
