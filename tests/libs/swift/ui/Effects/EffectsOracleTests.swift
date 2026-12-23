internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import Interface
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectsOracleTests {

    // --- [PIPELINES]

    @Test(.tags(.metal)) func compilesSwiftUIEffects() async {
        let failures = await EffectLibrary.prewarm()
        failures.forEach { Issue.record($0) }
    }

    @Test(.tags(.metal), .metal4) func dispatchCoversTheBoundOptionalOutput() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let columns: [UInt8] = [17, 51, 77, 115, 161]
        let rows: [UInt8] = [23, 94, 191]
        let source = try device.makeTexture(width: columns.count, height: rows.count, usage: .shaderRead) { x, y in SIMD4(columns[x], rows[y], 101, 255) }
        let target = try device.makeTexture(width: source.width, height: source.height)
        let library = try renderer.pipelineLibrary(bundle: EffectLibrary.bundle)
        let pipeline = try await library.computePipeline(functionName: "field_copy", reflection: PipelineLibrary.bindingReflection)
        let input = try #require(pipeline.reflection?.bindings.first { $0.access == .readOnly && $0.type == .texture })
        let key = Pass.Binding.named(input.name)
        let copy = Pass(pipeline: pipeline, bindings: [.texture(0): .textures([target]), key: .texture(source)])
        _ = try await renderer.run([copy])
        let expected = rows.flatMap { row in columns.map { column in SIMD4(column, row, 101, 255) } }
        expectNoDifference(try target.texels(), expected)
        let ambiguous = Pass(pipeline: pipeline, bindings: [.texture(0): .texture(target), key: .texture(source), .texture(input.index): .texture(source)])
        await #expect(throws: RenderingError(.unmet(.argument(key)))) { _ = try await renderer.run([ambiguous]) }
    }

    @Test(.tags(.metal), .metal4) func drawsWithStageLocalAndSharedBufferSlots() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let chart = try device.makeTexture(width: 12, height: 6)
        let output = try device.makeTexture(width: chart.width, height: chart.height)
        let half = SIMD2<Float>(0.5, 1)
        let nodes: [ChartVisualization.TreemapNode] = [
            .init(normalizedRegion: .init(minimum: .zero, extent: half), color: SIMD4(1, 0, 0, 1)), .init(normalizedRegion: .init(minimum: SIMD2(0.5, 0), extent: half), color: SIMD4(0, 1, 0, 1))
        ]
        let rasterization = Pass.Rasterization(scissor: MTLScissorRect(x: 2, y: 1, width: chart.width - 4, height: chart.height - 2))
        let draw = try ChartVisualization.treemap(nodes, into: chart, height: 0, attenuation: 1, light: SIMD3(0, 0, 1), load: .clear, rasterization: rasterization)
        let present = try ImagePresentation().pass(chart, into: output)
        _ = try await renderer.run([draw, present])
        expectNoDifference(try output.texel(3, 3), SIMD4<UInt8>(255, 0, 0, 255))
        expectNoDifference(try output.texel(9, 3), SIMD4<UInt8>(0, 255, 0, 255))
        expectNoDifference(try output.texel(1, 3), SIMD4<UInt8>.zero)
    }

    // --- [MATERIALS]

    @Test(.tags(.metal), .metal4) func bakedSatinRepeatsItsAuthoredCellsAcrossTheOrigin() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        let weave = MaterialEffect.Weave.satin
        let samples = 4
        let width = weave.columns * samples
        let height = weave.rows * samples
        let opacity: Float = 0.25
        func plane() throws -> any MTLTexture { try device.makeTexture(width: width * 3, height: height * 3, pixelFormat: .rgba32Float) }
        let (base, properties, direction, masks) = try (plane(), plane(), plane(), plane())
        let cloth = MaterialEffect(
            pattern: .fabric(weave: weave, threadsPerMeter: .one, twist: 0, threadHeight: 0.001, warp: .white, weft: .black), origin: SIMD3(-Float(weave.columns), -Float(weave.rows), 0),
            opacity: opacity)
        let pass = try cloth.bake(metersPerTexel: 1 / Float(samples), into: (base, properties, direction, masks))
        _ = try await renderer.run([pass])
        let fields = try masks.texels(as: SIMD4<Float>.self)
        let expected = fields.indices.map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: masks.width)
            return weave.warpOnTop[(y % height) / samples * weave.columns + (x % width) / samples]
        }
        let warp = fields.map { $0.x > 0.5 }
        expectNoDifference(warp, expected)
        let pigment = try base.texel(samples + 1, 1, as: SIMD4<Float>.self)
        let surface = try properties.texel(samples + 1, 1, as: SIMD4<Float>.self)
        let straight = pigment.x > opacity
        #expect(straight)
        expectNoDifference(SIMD2(pigment.w, surface.w), SIMD2(opacity, 1))
    }

    @Test(.tags(.metal), .metal4, arguments: [Float(0.5), 4]) func projectedReliefUsesWorldMetersAcrossTileEdges(_ scale: Float) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let (width, height) = (35, 3)
        let positions = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float) { x, y in SIMD4<Float>(Float(x) / 64, Float(y) / 32, 0, 0.5) }
        let source = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float) { x, y in
            let level = Float(8 + x - 2 * y) / 32
            return SIMD4(level, level, level, 0.5)
        }
        let effect = MaterialEffect(pattern: .lit(colorReliefMeters: 0.25), lighting: MaterialLighting(roughness: 0.25, metalness: 0.5), opacity: 0.5, projectedScale: scale)
        let properties = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float)
        let normals = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(to: properties, into: &graph, positions: positions, source: source, channels: .properties)
            try effect.encode(to: normals, into: &graph, positions: positions, source: source, channels: .normal)
        }
        _ = try await ticket.completion()
        let surfaces = try properties.texels(as: SIMD4<Float>.self)
        let directions = try normals.texels(as: SIMD4<Float>.self)
        let normal = SIMD4(simd_normalize(SIMD3<Float>(-0.5, 0.5, scale)), 0.125)
        surfaces.indices.forEach { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let expected = SIMD4(Float(8 + x - 2 * y) / (128 * scale), 0.25, 0.5, 0.125)
            #expect(simd_distance(surfaces[index], expected) <= 8 * Float.ulpOfOne, "Properties at (\(x), \(y))")
            #expect(simd_distance(directions[index], normal) <= 64 * Float.ulpOfOne, "Normal at (\(x), \(y))")
        }
    }

    @Test(.tags(.metal), .metal4) func vanishingGroovesPreserveTheFinishAtDistance() async throws {
        let device = try MetalDevice.current
        let renderer = try Renderer.shared(for: device)
        func plane() throws -> any MTLTexture { try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba32Float) }
        let pitch: Float = 0.0001
        let finish = MaterialLighting(roughness: 0.24, metalness: 1)
        func sample(depth: Float) async throws -> SIMD4<Float> {
            let face = try plane()
            let grooves = MaterialEffect(pattern: .machined(direction: .linear, center: .zero, angle: 0, grooveSpacing: pitch, grooveDepth: depth, tint: .white), lighting: finish)
            let pass = try grooves.bake(metersPerTexel: pitch, into: (plane(), face, plane(), plane()))
            _ = try await renderer.run([pass])
            return try face.texel(0, 0, as: SIMD4<Float>.self)
        }
        let smooth = try await sample(depth: 0)
        let cut = try await sample(depth: pitch / 20)
        expectNoDifference(smooth.y, finish.roughness)
        #expect(cut.y > smooth.y)
    }

    // --- [TRANSITIONS]

    @Test(.tags(.metal), .metal4, arguments: [(CGFloat.zero, SIMD4<Float>(0.1084, 0, 0, 0.502)), (0.5, SIMD4(0.0542, 0, 0.5, 0.751)), (1, SIMD4(0, 0, 1, 1))])
    func reducedTransitionBlendsLinearPremultipliedPixels(_ progress: CGFloat, _ expected: SIMD4<Float>) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let red = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba8Unorm_srgb, usage: .shaderRead) { _, _ in SIMD4<UInt8>(128, 0, 0, 128) }
        let blue = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba8Unorm_srgb, usage: .shaderRead) { _, _ in SIMD4<UInt8>(0, 0, 255, 255) }
        let output = try device.makeTexture(width: 1, height: 1, pixelFormat: .rgba32Float)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try ImageTransition.mapWipe(.noise()).encode(
                from: red, progress: progress, into: output, graph: &graph, to: blue, pixels: (.init(space: .sRGB, alpha: .straight), nil, .init(space: .extendedLinearSRGB)), budget: .reduced)
        }
        _ = try await ticket.completion()
        let pixel = try output.texel(0, 0, as: SIMD4<Float>.self)
        #expect(pixel.indices.allSatisfy { abs(pixel[$0] - expected[$0]) <= 0.002 })
    }

    @Test(.tags(.metal), .metal4, arguments: [true, false]) func foldedPanelReflectsTheAuthoredLightColor(_ red: Bool) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.makeTexture(width: 8, height: 8, usage: .shaderRead) { _, _ in SIMD4<UInt8>(64, 64, 64, 255) }
        let output = try device.makeTexture(width: source.width, height: source.height, pixelFormat: .rgba32Float)
        let color = Color(.sRGBLinear, red: red ? 1 : 0, green: 0, blue: red ? 0 : 1)
        let material = ImageTransition.Material(light: .init(direction: SIMD3(1, 0, 1), intensity: 3, color: color))
        let space = PixelColorSpace.extendedLinearSRGB
        let progress: CGFloat = 0.5
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try ImageTransition.panelFold(folds: 1, depth: 0, shade: 1, material: material).encode(
                from: source, progress: progress, into: output, graph: &graph, pixels: (.init(space: space), nil, .init(space: space)), budget: .full)
        }
        _ = try await ticket.completion()
        let pixel = try output.texel(4, 4, as: SIMD4<Float>.self)
        #expect(red ? pixel.x > pixel.z : pixel.z > pixel.x)
        expectNoDifference(pixel.w, Float(1 - progress))
    }

    // --- [CHAINS]

    @EffectChain private static func layeredBackdrop(withRelief: Bool) -> EffectChain {
        EffectChain(BlurEffect.backdrop(radius: 14), id: "background")
        withRelief ? EffectChain.buildExpression(WarpEffect.embossRelief()) : EffectChain.buildBlock()
        EffectChain(BlurEffect.backdrop(radius: 14), id: "foreground")
    }

    @Test func surfaceEffectsKeepTheirIdentityWhenTheMiddleLayerOrTransparencyChanges() {
        let withoutRelief = Self.layeredBackdrop(withRelief: false)
        let withRelief = Self.layeredBackdrop(withRelief: true)
        let backdrops = withoutRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let layers = withRelief.resolvedPasses(context: .idle, budget: .full).map(\.id)
        let opaque = withRelief.resolvedPasses(context: EffectContext(reduceTransparency: true), budget: .full).map(\.id)

        expectNoDifference(Set(backdrops).count, 2)
        expectNoDifference(layers.filter { backdrops.contains($0) }, backdrops)
        expectNoDifference(opaque, layers)
    }

    @Test(.tags(.metal), .metal4, arguments: [(EffectBudget.full, false, SIMD4<UInt8>(128, 128, 128, 255)), (.full, true, SIMD4(0, 0, 0, 255)), (.minimal, false, SIMD4(0, 255, 0, 255))])
    func imageChainAppliesOnlyPermittedEffects(_ budget: EffectBudget, _ reduceTransparency: Bool, _ expected: SIMD4<UInt8>) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let input = try device.makeTexture(width: 9, height: 9) { _, _ in SIMD4<UInt8>(0, 255, 0, 255) }
        let output = try device.makeTexture(width: input.width, height: input.height)
        let chain = ImageEffectChain {
            ColorGradeEffect.blend(color: .black, opacity: 1)
            GlassEffect.clearGlass(cornerRadii: .zero, tint: .white, tintOpacity: 1, rimOpacity: 0, frost: 0, specularStrength: 0)
            BlurEffect.backdrop(radius: 0, saturation: 1, brightness: 0.5)
        }
        let context = EffectContext(reduceTransparency: reduceTransparency)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try chain.encode(source: input, destination: output, context: context, budget: budget, session: ComputeEffectSession(device: device), into: &graph)
        }
        _ = try await ticket.completion()
        let center = try output.texel(output.width / 2, output.height / 2)
        #expect(center.maximumDifference(from: expected) <= 1)
    }

    // --- [BUDGETS]

    @Test(arguments: [(24, Float(24)), (120, 60)]) func resolvedBudgetCapsSurfaceCadence(_ requested: Int, _ expected: Float) {
        let budget = EffectBudget.resolve(renderActivity: .throttled(hz: requested), thermalState: .nominal, lowPowerMode: false)
        let surface = MetalSurfaceConfiguration(preferredMinimumFrameRate: 90, preferredMaximumFrameRate: 120, preferredFrameRate: 120)
        let cadence = surface.resolvedFrameRateRange(renderActivity: .active, budget: budget)
        expectNoDifference(cadence.minimum, expected)
        expectNoDifference(cadence.maximum, expected)
        expectNoDifference(cadence.preferred, expected)
    }

    @Test func burstRespectsMotionAndThermalLimits() {
        let burst = CelebrationBurst(startTime: 0)
        let reduced = EffectBudget.resolve(motionPolicy: .reduced, thermalState: .nominal, lowPowerMode: false)
        let disabled = EffectBudget.resolve(motionPolicy: .disabled, thermalState: .nominal, lowPowerMode: false)
        let critical = EffectBudget.resolve(motionPolicy: .disabled, thermalState: .critical, lowPowerMode: false)
        expectNoDifference(burst.passes(context: .idle, budget: reduced).count, 1)
        expectNoDifference(burst.passes(context: EffectContext(time: MotionScale.reducedDuration), budget: reduced).count, 0)
        expectNoDifference(burst.passes(context: .idle, budget: disabled).count, 0)
        #expect(!critical.permitsShaders)
    }

    @Test func circuitBreakerStateMachine() {
        var breaker = GPUCircuitBreaker(frameBudgetSeconds: 0.008, tripConsecutiveOverruns: 3, cooldownFrames: 4)
        #expect(!breaker.isTripped)
        let initialAttempt = breaker.shouldAttemptFrame()
        #expect(initialAttempt)

        breaker.recordCommitDuration(0.012)
        breaker.recordCommitDuration(0.010)
        #expect(!breaker.isTripped)

        breaker.recordCommitDuration(0.009)
        let overrunsOK = breaker.totalOverruns == 3
        #expect(breaker.isTripped)
        #expect(overrunsOK)

        let skipped = (0..<4).map { _ in breaker.shouldAttemptFrame() }
        let skipsMatch = skipped == [false, false, false, false]
        let isHalfOpen = breaker.phase == .halfOpen
        #expect(skipsMatch)
        #expect(isHalfOpen)
        let probeAttempt = breaker.shouldAttemptFrame()
        #expect(probeAttempt)

        breaker.recordCommitDuration(0.002)
        let recovered = !breaker.isTripped && breaker.phase == .closed && breaker.consecutiveOverruns == 0
        #expect(recovered)
    }

    // --- [LUMINANCE]

    @Test func lumaHysteresisDeadband() {
        var hysteresis = LumaHysteresis(initial: .dark)
        let step1 = hysteresis.update(luminance: 0.55) == .dark
        let step2 = hysteresis.update(luminance: 0.60) == .light
        let step3 = hysteresis.update(luminance: 0.45) == .light
        let step4 = hysteresis.update(luminance: 0.40) == .dark
        let step5 = hysteresis.update(luminance: .nan) == .dark
        #expect(step1)
        #expect(step2)
        #expect(step3)
        #expect(step4)
        #expect(step5)
    }

    @Test(.tags(.metal), .metal4) func weighsLinearLuminanceByCoverageAndPreservesHighlights() async throws {
        let device = try MetalDevice.current
        let sensor = try SurfaceLumaSensor(device: device, maxAnalysisDimension: 1)
        let pixels: [SIMD4<Float16>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 0.5, 0, 0.5), .zero]
        let mixed = try device.makeTexture(width: 3, height: 1, pixelFormat: .rgba16Float) { x, _ in pixels[x] }
        let weighted = try #require(try await sensor.measureLuminance(of: mixed, sampling: .exact))
        let expectedWeighted = (0.2126 + 0.7152 * 0.5) / 1.5
        let weightedMatches = abs(weighted - expectedWeighted) < 1e-4
        #expect(weightedMatches)

        let transparent = try device.makeTexture(width: 1, height: 1) { _, _ in SIMD4<UInt8>(0, 0, 0, 0) }
        #expect(try await sensor.measureLuminance(of: transparent) == nil)

        let highlights = try device.makeTexture(width: 3, height: 1, pixelFormat: .rgba16Float) { x, _ in x == 1 ? SIMD4<Float16>(0, 0, 0, 1) : SIMD4<Float16>(4, 4, 4, 1) }
        let bounded = try #require(try await sensor.measureLuminance(of: highlights))
        let exact = try #require(try await sensor.measureLuminance(of: highlights, sampling: .exact))
        #expect(abs(bounded - 4) < 1e-4)
        #expect(abs(exact - 8.0 / 3) < 1e-4)

        let gray = try CGImage.bitmap(width: 3, height: 1, fill: CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        let linear = try #require(try await sensor.measureLuminance(of: gray))
        #expect(abs(linear - 0.214) < 0.005)
    }

    // --- [DISTANCE_FIELDS]

    private static func signedDistances(_ foreground: [Bool], width: Int) -> [Float] {
        let height = foreground.count / width
        return foreground.indices.map { index in
            let x = index % width
            let y = index / width
            let squaredDistances = foreground.indices.lazy.filter { foreground[$0] != foreground[index] }.map { other in
                let dx = x - other % width
                let dy = y - other / width
                return dx * dx + dy * dy
            }
            return (foreground[index] ? -1 : Float(1)) * Float(squaredDistances.min() ?? (width * width + height * height)).squareRoot()
        }
    }

    private static let distanceMasks: [(width: Int, height: Int, seeds: [Int])] = [(1, 1, []), (1, 1, [0]), (3, 2, []), (3, 2, [5]), (5, 3, [1, 11])]
    private static let distanceFormats: [MTLPixelFormat] = [.r8Unorm, .rgba32Float]

    @Test(.tags(.metal), .metal4, arguments: Self.distanceMasks, Self.distanceFormats) func jumpFloodDistance(_ mask: (width: Int, height: Int, seeds: [Int]), _ format: MTLPixelFormat) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let (width, height, seeds) = mask
        let foreground = (0..<(width * height)).map { seeds.contains($0) }
        let source =
            try format == .r8Unorm
            ? device.makeTexture(width: width, height: height, pixelFormat: format, usage: .shaderRead) { x, y in foreground[y * width + x] ? UInt8.max : 0 }
            : device.makeTexture(width: width, height: height, pixelFormat: format, usage: .shaderRead) { x, y in foreground[y * width + x] ? SIMD4<Float>(0, 0, 0, 1) : SIMD4<Float>(1, 0, 0, 0.5) }
        let output = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let ticket = try await ring.submit(label: #function) { graph throws(RenderingError) in
            try FieldImageEffect.signedDistance().encode(source: source, destination: output, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        let feedback = try await ring.awaitCompletion(ticket)
        expectNoDifference(feedback.error, nil)
        let expected = Self.signedDistances(foreground, width: width).map { SIMD4($0, max(0, $0), max(0, -$0), 1) }
        let actual = try output.texels(as: SIMD4<Float>.self)
        let fullField = actual.count == expected.count
        try #require(fullField)
        let mismatch = actual.indices.first { index in actual[index].indices.contains { !(abs(actual[index][$0] - expected[index][$0]) <= 0.002) } }
        switch mismatch {
        case let index?: Issue.record("Field sample at (\(index % width), \(index / width)) was \(actual[index]), expected \(expected[index])")
        case nil: ()
        }
    }

    @Test(.tags(.metal), .metal4) func layerStylesDistance() async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let (width, height) = (41, 27)
        let foreground = (0..<(width * height)).map { index in
            let (x, y) = (index % width, index / width)
            let body = (6..<29).contains(x) && (4..<22).contains(y)
            let notch = (21..<29).contains(x) && (14..<22).contains(y)
            let hole = (12..<16).contains(x) && (9..<13).contains(y)
            return body && !notch && !hole
        }
        let source = try device.makeTexture(width: width, height: height, usage: .shaderRead) { x, y in foreground[y * width + x] ? SIMD4<UInt8>(0, 0, 255, 255) : .zero }
        let field = try device.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let offsets = try device.buffer(of: SIMD2<UInt16>.self, count: foreground.count)
        let sites = try device.buffer(of: SIMD2<UInt16>.self, count: 2 * foreground.count)
        let edges = EdtRecord(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)

        let ticket = try await ring.submit(label: #function) { graph throws(RenderingError) in
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass("edt_row_pass", textures: [source], buffers: [.value(edges), .buffer(offsets)], grid: .threads(MTLSize(width: height, height: 2, depth: 1))),
                    EffectLibrary.pass("edt_col_pass", textures: [field], buffers: [.value(edges), .buffer(offsets), .buffer(sites)], grid: .threads(MTLSize(width: width, height: 2, depth: 1)))
                ], into: &graph)
        }
        let completion = try await ring.awaitCompletion(ticket)
        expectNoDifference(completion.error, nil)

        let values = try field.texels(as: SIMD4<Float>.self)
        let expected = Self.signedDistances(foreground, width: width).map { distance in distance - (distance < 0 ? -0.5 : 0.5) }
        let fullField = values.count == expected.count
        try #require(fullField)
        let mismatch = values.indices.first { index in
            let distance = values[index].x
            return !distance.isFinite || abs(distance - expected[index]) >= 1e-4
        }
        switch mismatch {
        case let index?: Issue.record("Distance at (\(index % width), \(index / width)) was \(values[index].x), expected \(expected[index])")
        case nil: ()
        }
        #expect(values.allSatisfy { sample in abs(hypot(sample.y, sample.z) - 1) < 1e-4 })
        let probes: [(x: Int, y: Int, normal: SIMD2<Float>)] = [(9, 2, SIMD2(0, -1)), (4, 7, SIMD2(-1, 0)), (12, 10, SIMD2(1, 0)), (6, 16, SIMD2(-1, 0)), (25, 12, SIMD2(0, 1))]
        probes.forEach { probe in
            let actual = values[probe.y * width + probe.x]
            #expect(simd_distance(SIMD2(actual.y, actual.z), probe.normal) < 1e-4, "Normal at (\(probe.x), \(probe.y))")
        }
    }
}
