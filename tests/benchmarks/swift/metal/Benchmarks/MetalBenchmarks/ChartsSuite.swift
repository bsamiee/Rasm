internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let waveformForms: KeyValuePairs<String, ChartVisualization.WaveformStyle> = ["bars": .bars(width: 3, gap: 1), "envelope": .envelope]

private let comparisons: KeyValuePairs<String, RasterVisualization.Comparison> = [
    "split": .split(location: 0.5, along: .vertical), "blink": .blink(showSecond: true), "perceptual": .perceptual(tolerance: 0.02, gain: 2, alignmentRadius: 2),
    "signedLightness": .signedLightness(tolerance: 0.02, gain: 2, alignmentRadius: 2)
]

private let spectrogramBins = 512

private func sampleTreemapNodes(_ leaves: Int) throws(RenderingError) -> [ChartVisualization.TreemapNode] {
    let side = max(1, Int(Double(leaves).squareRoot().rounded(.up)))
    let step = 1 / Float(side)
    let children = try (0..<leaves).map { index throws(RenderingError) -> ChartVisualization.TreemapNode in
        let col = Float(index % side)
        let row = Float(index / side)
        let hue = Float(index % 17) / 17
        return ChartVisualization.TreemapNode(
            normalizedRegion: try PlotRegion(minimum: SIMD2(col * step, row * step), extent: SIMD2(step, step)), color: SIMD4(0.2 + 0.7 * hue, 0.4 + 0.5 * (1 - hue), 0.75 - 0.5 * hue, 1))
    }
    return [ChartVisualization.TreemapNode(normalizedRegion: try PlotRegion(minimum: .zero, extent: SIMD2(1, 1)), color: SIMD4(0.15, 0.2, 0.28, 1), children: children)]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerCharts() {
    registerSeries()
    registerMarks()
    registerRasters()
}

private func registerSeries() {
    [16_384, 131_072].forEach { sampleCount in
        registerMetalWorkload("ChartVisualization.line", tags: ["samples": "\(sampleCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let values: [[Float]] = [
                (0..<sampleCount).map { index in sin(Float(index) * 0.01) * 0.7 + cos(Float(index) * 0.037) * 0.3 },
                (0..<sampleCount).map { index in cos(Float(index) * 0.012) * 0.7 + sin(Float(index) * 0.041) * 0.3 }
            ]
            let series = try values.map { values throws(RenderingError) in try SeriesSamples(values, on: output.device) }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(ChartVisualization.line(series[cycling: step], into: output, values: -1...1, color: SIMD4(0.2, 0.78, 1, 1), width: 2.5, fill: ramp, load: .clear))
            } answer: { step, picture in
                let columns = Array(stride(from: 60, to: resolution.width, by: 120))
                let traced = columns.count { x in
                    let sample = values[cycling: step][(2 * x + 1) * sampleCount / (2 * resolution.width)]
                    let y = min(max(Int((1 - sample) / 2 * Float(resolution.height)), 0), resolution.height - 1)
                    return simd_distance(picture[x, y], SIMD4(0.2, 0.78, 1, 1)) < 0.35
                }
                return [Claim("share of probed columns whose line passes through the sample", Float(traced) / Float(columns.count), in: 0.85...1)]
            }
        }
    }

    waveformForms.forEach { name, form in
        [16_384, 131_072].forEach { sampleCount in
            registerMetalWorkload("ChartVisualization.waveform", tags: ["form": name, "samples": "\(sampleCount)"]) { resolution async throws(RenderingError) in
                let output = try resolution.output()
                let valuesA = (0..<sampleCount).map { index in sin(Float(index) * 0.015) * (0.4 + 0.5 * abs(cos(Float(index) * 0.002))) }
                let valuesB = (0..<sampleCount).map { index in cos(Float(index) * 0.018) * (0.4 + 0.5 * abs(sin(Float(index) * 0.003))) }
                let series = try [SeriesSamples(valuesA, on: output.device), SeriesSamples(valuesB, on: output.device)]
                let playheads: [Float] = [0.35, 0.72]
                return Workload(into: output) { step, graph throws(RenderingError) in
                    try graph.encode(
                        ChartVisualization.waveform(
                            series[cycling: step], into: output, peak: 1, form: form, playhead: playheads[cycling: step], played: SIMD4(0.25, 0.85, 0.55, 1), remaining: SIMD4(0.45, 0.48, 0.54, 0.7),
                            load: .clear))
                } answer: { step, picture in
                    let playhead = Int(playheads[cycling: step] * Float(resolution.width))
                    let (played, remaining) = (picture.mean(across: 0..<(playhead - 2)), picture.mean(across: (playhead + 2)..<resolution.width))
                    return [
                        Claim("green over blue before the playhead", played.y / played.z, in: 1.53...1.56), Claim("green over blue after the playhead", remaining.y / remaining.z, in: 0.88...0.9),
                        Claim("mean coverage", picture.mean().w, in: 0.02...0.95)
                    ]
                }
            }
        }
    }

    registerMetalWorkload("SpectrogramRing.appendAndResolve", tags: ["bins": "\(spectrogramBins)"]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let ramp = try defaultVisualizationRamp()
        let ring = try SpectrogramRing(device: output.device, timeColumns: 256, frequencyBins: spectrogramBins)
        let (quiet, loud) = (Float(-80), Float(0))
        let columns = try [quiet, loud].map { level throws(RenderingError) in try makeBuffer(Array(repeating: level, count: spectrogramBins), device: output.device) }
        let period = 64
        let full = try await prepareOnGPU(on: output.device, label: "Spectrogram") { graph throws(RenderingError) in
            try (0..<ring.texture.width).reduce(ring) { current, index throws(RenderingError) in
                let appended = try current.appending(columns[index % period == 0 ? 1 : 0], encoding: .decibels)
                try graph.encode(appended.pass)
                return appended.next
            }
        }
        return Workload { step, last, graph throws(RenderingError) -> SpectrogramRing in
            let appended = try (last ?? full).appending(columns[step % period == 0 ? 1 : 0], encoding: .decibels)
            try graph.encode([appended.pass, appended.next.resolve(into: output, decibels: quiet...loud, frequencies: .logarithmic(1...Float(spectrogramBins)), ramp: ramp)])
            return appended.next
        } answer: { step, ring, read in
            let picture = try await read(output)
            let width = Float(resolution.width) / Float(ring.texture.width)
            let red = { (age: Int) in picture[resolution.width - 1 - Int((Float(age) + 0.5) * width), resolution.height / 2].x }
            let since = step % period
            return [
                Claim("red of the loud column \(since) columns back", red(since), in: 0.7...1), Claim("red of the quiet column \(since + 8) columns back", red(since + 8), in: 0...0.3),
                Claim("red of the loud column one period further back", red(since + period), in: 0.7...1)
            ]
        }
    }
}

private func registerMarks() {
    [16_384, 131_072].forEach { pointCount in
        registerMetalWorkload("ChartVisualization.density", tags: ["points": "\(pointCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let points = try (0x9100...0x9101).map { salt throws(RenderingError) in
                var random = DeterministicLCG(seed: workloadSeed ^ UInt32(salt))
                return try makeBuffer((0..<pointCount).map { _ in SIMD2<Float>(random.nextUnit(), random.nextUnit()) }, device: output.device)
            }
            let grid = try ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(128, 128), cellSize: 1 / 128)
            let viewport = try PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(
                    ChartVisualization.density(points[cycling: step], count: pointCount, into: output, grid: grid, viewport: viewport, ramp: ramp, referenceCount: 16, scale: .logarithmic))
            } answer: { _, picture in
                [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-4...0.5)]
            }
        }
    }

    [1_024, 16_384].forEach { markCount in
        registerMetalWorkload("ChartVisualization.scatter", tags: ["marks": "\(markCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let radius: Float = 4
            let marks = (0x9200...0x9201).map { salt in
                var random = DeterministicLCG(seed: workloadSeed ^ UInt32(salt))
                return (0..<markCount).map { index in ChartVisualization.ScatterMark(at: SIMD2(random.nextUnit(), random.nextUnit()), radius: radius, category: UInt32(index % 4)) }
            }
            let grid = try ChartVisualization.DensityGrid(origin: .zero, dimensions: SIMD2(64, 64), cellSize: 1 / 64)
            let viewport = try PlotRegion(minimum: .zero, extent: SIMD2(1, 1))
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(ChartVisualization.scatter(marks[cycling: step], into: output, grid: grid, viewport: viewport, palette: ramp, load: .clear))
            } answer: { _, picture in
                let covered = 1 - exp(-Float(markCount) * Float.pi * radius * radius / Float(resolution.width * resolution.height))
                return [Claim("coverage against that of disks placed at random", picture.mean().w / covered, in: 0.2...1.1)]
            }
        }
    }

    [64, 1_024].forEach { leaves in
        registerMetalWorkload("ChartVisualization.treemap", tags: ["nodes": "\(leaves)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let roots = try sampleTreemapNodes(leaves)
            return Workload(into: output) { step, graph throws(RenderingError) in
                let light = step.isMultiple(of: 2) ? SIMD3<Float>(0.5, 0.6, 1) : SIMD3<Float>(-0.5, 0.4, 1)
                try graph.encode(ChartVisualization.treemap(roots, into: output, height: 0.6, attenuation: 0.75, light: light, inset: 2, load: .clear))
            } answer: { _, picture in
                [0, leaves / 3, leaves - 1].map { leaf in
                    let node = roots[0].children[leaf]
                    let place = (node.normalizedRegion.minimum + node.normalizedRegion.extent / 2) * SIMD2(Float(resolution.width), Float(resolution.height))
                    let texel = picture[Int(place.x), Int(place.y)]
                    return Claim("red over green in leaf \(leaf) against its own", texel.x / texel.y / (node.color.x / node.color.y), in: 0.97...1.03)
                }
            }
        }
    }
}

private func registerRasters() {
    comparisons.forEach { name, mode in
        registerMetalWorkload("RasterVisualization.compare", tags: ["mode": name]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let ramp = try defaultVisualizationRamp()
            let candidates = try [surfaces.natural[1], naturalTexture(device: surfaces.device, width: resolution.width, height: resolution.height, frame: 2)]
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try graph.encode(RasterVisualization.compare(surfaces.natural[0], with: candidates[cycling: step], into: surfaces.output, mode: mode, ramp: ramp))
            } answer: { step, picture in
                let candidate = try Picture(candidates[cycling: step])
                return switch mode {
                case .split: [Claim("share of texels taken from the candidate", 1 - picture.share(differingFrom: candidate, by: 0.002), in: 0.45...0.55)]
                case .blink: [Claim("share of texels taken from the candidate", 1 - picture.share(differingFrom: candidate, by: 0.002), in: 0.999...1)]
                default: [Claim("light", picture.light, in: 0.005...1), Claim("detail", picture.detail, in: 1e-5...1)]
                }
            }
        }
    }

    registerMetalWorkload("RasterVisualization.heatCells") { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let ramp = try defaultVisualizationRamp()
        let fields = try Resolution(width: 128, height: 128).textures(on: output.device, scalarR16Texture)
        return Workload(into: output) { step, graph throws(RenderingError) in
            try graph.encode(RasterVisualization.heatCells(fields[cycling: step], into: output, domain: 0...1, ramp: ramp, gap: 1, cornerRadius: 2, smoothing: 0.3, levels: 8))
        } answer: { _, picture in
            let cell = SIMD2(Float(resolution.width), Float(resolution.height)) / 128
            let filled = (cell.x - 1) * (cell.y - 1) / (cell.x * cell.y)
            return [Claim("coverage against cells less their gaps", picture.mean().w / filled, in: 0.8...1.15), Claim("light", picture.light, in: 0.05...1)]
        }
    }

    [UInt8(8), 32].forEach { steps in
        registerMetalWorkload("RasterVisualization.lineConvolution", tags: ["steps": "\(steps)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let ramp = try defaultVisualizationRamp()
            let vectors = try resolution.textures(on: output.device, velocity2DTexture)
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(
                    RasterVisualization.lineConvolution(
                        vectors[cycling: step], into: output, direction: .vectors, ramp: ramp, magnitude: 0...1, length: 18, noiseScale: 4, steps: steps, phase: Float(step % 2) * 0.2))
            } answer: { _, picture in
                [Claim("light", picture.light, in: 0.01...1), Claim("detail", picture.detail, in: 1e-4...0.5)]
            }
        }
    }
}
