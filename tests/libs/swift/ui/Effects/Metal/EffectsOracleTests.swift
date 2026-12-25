internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Fixtures
internal import Foundation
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

    @Test func compilesSwiftUIEffects() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in
                let device = gpu.device
                let available = try Set(EffectLibrary.pipelineLibrary(on: device).library.functionNames)
                let drawnApart: Set = [LightFunction.lensFlare.name, LightFunction.layerStyles.name]
                let passes = EffectLibrary.stitchablePasses.compactMap { pass in
                    pass.configuration.map { shader, _, usage -> (pass: InlinePass, name: String, kernel: String?, kind: [AnyHashable]) in
                        let name = shader.function.name
                        let effect = String(name.trimmingPrefix("limited_"))
                        let form = drawnApart.contains(effect) ? nil : ["image", "planar"].first { form in available.contains("\(form)_\(effect)") }
                        let kind = form.map { form -> [AnyHashable] in [form, usage, name == effect] } ?? [effect]
                        return (pass, name, form.map { form in "\(form)_\(effect)" }, kind)
                    }
                }
                expectNoDifference(passes.map(\.name).filter { name in !available.contains(name) }, [])
                let kernels = passes.compactMap(\.kernel).map { kernel in
                    EffectLibrary.Pipeline.compute(kernel, constants: kernel.hasPrefix("planar_") ? [0: .uint32(MaterialChannels.lit.rawValue)] : [:])
                }
                let kinds = Dictionary(passes.map { entry in (entry.kind, entry.pass) }, uniquingKeysWith: { first, _ in first })
                async let compiled = EffectLibrary.prepare(Set(kernels), device: device, format: .rgba8Unorm)
                await EffectLibrary.prewarm(maxConcurrent: device.maximumConcurrentCompilationTaskCount, passes: Array(kinds.values)).forEach { failure in Issue.record(failure) }
                _ = try await compiled
            }
        }
    }

    @Test(.gpu) func dispatchCoversTheBoundOptionalOutput() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let columns: [UInt8] = [17, 51, 77, 115, 161]
        let rows: [UInt8] = [23, 94, 191]
        let source = try device.texture(.rgba8, columns.count, rows.count) { x, y in SIMD4(columns[x], rows[y], 101, 255) }
        let target = try device.output(.rgba8, source.width, source.height)
        let library = try renderer.pipelineLibrary(bundle: EffectLibrary.bundle)
        let pipeline = try await library.pipeline(for: ComputeRequest("field_copy"))
        let input = try #require(pipeline.reflection?.bindings.first { $0.access == .readOnly && $0.type == .texture })
        let key = Pass.Binding.named(input.name)
        let copy = Pass(pipeline: pipeline, bindings: [.texture(0): .textures([target]), key: .texture(source)])
        _ = try await renderer.run([copy])
        let expected = rows.flatMap { row in columns.map { column in SIMD4(column, row, 101, 255) } }
        expectNoDifference(try target.raster(.rgba8).values, expected)
        let ambiguous = Pass(pipeline: pipeline, bindings: [.texture(0): .texture(target), key: .texture(source), .texture(input.index): .texture(source)])
        await #expect(throws: RenderingError.unmet(.argument(key))) { _ = try await renderer.run([ambiguous]) }
    }

    @Test(.gpu) func drawsWithStageLocalAndSharedBufferSlots() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let chart = try device.output(.rgba8, 12, 6)
        let output = try device.output(.rgba8, chart.width, chart.height)
        let half = SIMD2<Float>(0.5, 1)
        let nodes: [ChartVisualization.TreemapNode] = [
            .init(normalizedRegion: try .init(minimum: .zero, extent: half), color: SIMD4(1, 0, 0, 1)),
            .init(normalizedRegion: try .init(minimum: SIMD2(0.5, 0), extent: half), color: SIMD4(0, 1, 0, 1))
        ]
        let state = RenderState(scissors: [MTLScissorRect(x: 2, y: 1, width: chart.width - 4, height: chart.height - 2)])
        let draw = try ChartVisualization.treemap(nodes, into: chart, height: 0, attenuation: 1, light: SIMD3(0, 0, 1), load: .clear, state: state)
        let present = try ImagePresentation().passes(chart, into: output)
        _ = try await renderer.run([draw] + present)
        expectNoDifference(try output.raster(.rgba8)[3, 3], SIMD4<UInt8>(255, 0, 0, 255))
        expectNoDifference(try output.raster(.rgba8)[9, 3], SIMD4<UInt8>(0, 255, 0, 255))
        expectNoDifference(try output.raster(.rgba8)[1, 3], SIMD4<UInt8>.zero)
    }

    // --- [MATERIALS]

    @Test(.gpu) func bakedSatinRepeatsItsAuthoredCellsAcrossTheOrigin() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let weave = MaterialEffect.Weave.satin
        let samples = 4
        let width = weave.columns * samples
        let height = weave.rows * samples
        let opacity: Float = 0.25
        func plane() throws -> any MTLTexture { try device.output(.rgba32, width * 3, height * 3) }
        let (base, properties, direction, masks) = try (plane(), plane(), plane(), plane())
        let cloth = MaterialEffect(
            pattern: .fabric(weave: weave, threadsPerMeter: .one, twist: 0, threadHeight: 0.001, warp: .white, weft: .black), origin: SIMD3(-Float(weave.columns), -Float(weave.rows), 0),
            opacity: opacity)
        let pass = try cloth.bake(metersPerTexel: 1 / Float(samples), into: (base, properties, direction, masks))
        _ = try await renderer.run([pass])
        let fields = try masks.raster(.rgba32).values
        let expected = fields.indices.map { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: masks.width)
            return weave.warpOnTop[(y % height) / samples * weave.columns + (x % width) / samples]
        }
        let warp = fields.map { $0.x > 0.5 }
        expectNoDifference(warp, expected)
        let pigment = try base.raster(.rgba32)[samples + 1, 1]
        let surface = try properties.raster(.rgba32)[samples + 1, 1]
        #expect(pigment.x > opacity)
        expectNoDifference(SIMD2(pigment.w, surface.w), SIMD2(opacity, 1))
    }

    @Test(.gpu, arguments: [Float(0.5), 4]) func projectedReliefUsesWorldMetersAcrossTileEdges(_ scale: Float) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let (width, height) = (35, 3)
        let positions = try device.texture(.rgba32, width, height) { x, y in SIMD4<Float>(Float(x) / 64, Float(y) / 32, 0, 0.5) }
        let source = try device.texture(.rgba32, width, height) { x, y in
            let level = Float(8 + x - 2 * y) / 32
            return SIMD4(level, level, level, 0.5)
        }
        let effect = MaterialEffect(pattern: .lit(colorReliefMeters: 0.25), lighting: MaterialLighting(roughness: 0.25, metalness: 0.5), opacity: 0.5, projectedScale: scale)
        let properties = try device.output(.rgba32, width, height)
        let normals = try device.output(.rgba32, width, height)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(to: properties, into: &graph, positions: positions, source: source, channels: .properties)
            try effect.encode(to: normals, into: &graph, positions: positions, source: source, channels: .normal)
        }
        _ = try await ticket.completion()
        let surfaces = try properties.raster(.rgba32).values
        let directions = try normals.raster(.rgba32).values
        let normal = SIMD4(simd_normalize(SIMD3<Float>(-0.5, 0.5, scale)), 0.125)
        surfaces.indices.forEach { index in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let expected = SIMD4(Float(8 + x - 2 * y) / (128 * scale), 0.25, 0.5, 0.125)
            #expect(simd_distance(surfaces[index], expected) <= 8 * Float.ulpOfOne, "Properties at (\(x), \(y))")
            #expect(simd_distance(directions[index], normal) <= 64 * Float.ulpOfOne, "Normal at (\(x), \(y))")
        }
    }

    @Test(.gpu) func vanishingGroovesPreserveTheFinishAtDistance() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        func plane() throws -> any MTLTexture { try device.output(.rgba32, 1, 1) }
        let pitch: Float = 0.0001
        let finish = MaterialLighting(roughness: 0.24, metalness: 1)
        func sample(depth: Float) async throws -> SIMD4<Float> {
            let face = try plane()
            let grooves = MaterialEffect(pattern: .machined(direction: .linear, center: .zero, angle: 0, grooveSpacing: pitch, grooveDepth: depth, tint: .white), lighting: finish)
            let pass = try grooves.bake(metersPerTexel: pitch, into: (plane(), face, plane(), plane()))
            _ = try await renderer.run([pass])
            return try face.raster(.rgba32)[0, 0]
        }
        let smooth = try await sample(depth: 0)
        let cut = try await sample(depth: pitch / 20)
        expectNoDifference(smooth.y, finish.roughness)
        #expect(cut.y > smooth.y)
    }

    @Test(.gpu, arguments: [Float(0.2), 0.5, 0.8]) func aPatinaCoversTheShareItsAgeStates(_ age: Float) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let side = 128
        func plane() throws -> any MTLTexture { try device.output(.rgba32, side, side) }
        let (base, properties, direction, features) = try (plane(), plane(), plane(), plane())
        let patch: Float = 0.06
        let pass = try MaterialEffect(pattern: .patina(age: age, patchSize: patch, margin: 0)).bake(metersPerTexel: patch / 8, into: (base, properties, direction, features))
        _ = try await renderer.run([pass])
        let crust: [Float] = try features.raster(.rgba32).values.map(\.x)
        let covered = crust.reduce(0) { total, share in total + share } / Float(crust.count)
        #expect(abs(covered - age) < 0.1)
    }

    // --- [TRANSITIONS]

    @Test(.gpu, arguments: [(CGFloat.zero, SIMD4<Float>(0.1084, 0, 0, 0.502)), (0.5, SIMD4(0.0542, 0, 0.5, 0.751)), (1, SIMD4(0, 0, 1, 1))]) func reducedTransitionBlendsLinearPremultipliedPixels(
        _ progress: CGFloat, _ expected: SIMD4<Float>
    ) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let red = try device.texture(.rgba8sRGB, 1, 1) { _, _ in SIMD4<UInt8>(128, 0, 0, 128) }
        let blue = try device.texture(.rgba8sRGB, 1, 1) { _, _ in SIMD4<UInt8>(0, 0, 255, 255) }
        let output = try device.output(.rgba32, 1, 1)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try ImageTransition.MapWipe(map: .noise()).encode(
                from: red, progress: progress, into: output, graph: &graph, to: blue, pixels: (.init(space: .sRGB, alpha: .straight), nil, .init(space: .extendedLinearSRGB)), budget: .reduced)
        }
        _ = try await ticket.completion()
        let pixel = try output.raster(.rgba32)[0, 0]
        #expect(pixel.indices.allSatisfy { abs(pixel[$0] - expected[$0]) <= 0.002 })
    }

    @Test(.gpu, arguments: [true, false]) func foldedPanelReflectsTheAuthoredLightColor(_ red: Bool) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(64, 64, 64, 255) }
        let output = try device.output(.rgba32, source.width, source.height)
        let color = Color(.sRGBLinear, red: red ? 1 : 0, green: 0, blue: red ? 0 : 1)
        let material = ImageTransition.Material(light: .init(direction: SIMD3(1, 0, 1), intensity: 3, color: color))
        let space = PixelColorSpace.extendedLinearSRGB
        let progress: CGFloat = 0.5
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try ImageTransition.PanelFold(folds: 1, depth: 0, shade: 1, material: material).encode(
                from: source, progress: progress, into: output, graph: &graph, pixels: (.init(space: space), nil, .init(space: space)), budget: .full)
        }
        _ = try await ticket.completion()
        let pixel = try output.raster(.rgba32)[4, 4]
        #expect(red ? pixel.x > pixel.z : pixel.z > pixel.x)
        expectNoDifference(pixel.w, Float(1 - progress))
    }

    @Test(
        .gpu,
        arguments: [
            ImageTransition.LiquidWipe(feather: .fraction(0)), ImageTransition.LiquidWipe(amplitude: 2, feather: .fraction(0)), ImageTransition.MapWipe(map: .clock(center: .topLeading), softness: 0),
            ImageTransition.MapWipe(map: .clock(center: .leading), softness: 0), ImageTransition.RadialSweep(feather: 0, center: .bottomTrailing)
        ] as [any PairedTransition]) func aWipeTakesItsWholeTime(_ wipe: any PairedTransition) async throws
    {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let black = try device.texture(.rgba8, 24, 16) { _, _ in SIMD4<UInt8>(0, 0, 0, 255) }
        let white = try device.texture(.rgba8, black.width, black.height) { _, _ in SIMD4<UInt8>(255, 255, 255, 255) }
        let (early, late) = (try device.output(.rgba8, black.width, black.height), try device.output(.rgba8, black.width, black.height))
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try wipe.encode(from: black, progress: 0.04, into: early, graph: &graph, to: white)
            try wipe.encode(from: black, progress: 0.96, into: late, graph: &graph, to: white)
        }
        _ = try await ticket.completion()
        let revealed = try [early, late].map { output in try output.raster(.rgba8).values.count { pixel in pixel.x > 127 } }
        #expect(revealed[0] > 0)
        #expect(revealed[1] > revealed[0])
        #expect(revealed[1] < black.width * black.height)
    }

    @Test(.gpu) func aRefractingWipeLeavesTheClearPartsOfBothPicturesClear() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let gap = 16..<20
        let card = try device.texture(.rgba8, 32, 8) { x, _ in gap.contains(x) ? .zero : SIMD4<UInt8>(repeating: 255) }
        let output = try device.output(.rgba8, card.width, card.height)
        let wipe = ImageTransition.LiquidWipe(amplitude: 0, refraction: 6, feather: .fraction(0), meniscus: .fraction(0.25))
        let ticket = try await ring.submit { graph throws(RenderingError) in try wipe.encode(from: card, progress: 0.5, into: output, graph: &graph, to: card) }
        _ = try await ticket.completion()
        let raster = try output.raster(.rgba8)
        #expect(gap.allSatisfy { column in raster[column, 4] == .zero })
    }

    @MainActor
    @Test(
        .gpu,
        arguments: [
            ImageTransition.MapWipe(map: .direction(.zero), softness: 0), ImageTransition.MapWipe(map: .clock()), ImageTransition.GeometricGrid(feather: 0), ImageTransition.RadialSweep(feather: 0)
        ] as [any PairedTransition]) func swappedViewsFillTheirFrameTogether(_ transition: any PairedTransition) throws
    {
        let size = CGSize(width: 40, height: 24)
        let drawn = try [TransitionStage.Share.leaving, .arriving].map { share in
            let pass = transition.layer(at: 0.5, in: size, share: share, context: .idle, budget: .full).inline
            return try Offscreen().raster(of: Color.white.visualEffect { view, _ in view.applying(pass, isEnabled: true) }, size: size).values
        }
        #expect(zip(drawn[0], drawn[1]).allSatisfy { leaving, arriving in abs(Int(leaving.w) + Int(arriving.w) - 255) <= 2 })
    }

    // --- [CHAINS]

    @Test(.gpu, arguments: [(EffectBudget.full, false, SIMD4<UInt8>(128, 128, 128, 255)), (.full, true, SIMD4(0, 0, 0, 255)), (.minimal, false, SIMD4(0, 255, 0, 255))])
    func imageChainAppliesOnlyPermittedEffects(_ budget: EffectBudget, _ reduceTransparency: Bool, _ expected: SIMD4<UInt8>) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let input = try device.texture(.rgba8, 9, 9) { _, _ in SIMD4<UInt8>(0, 255, 0, 255) }
        let output = try device.output(.rgba8, input.width, input.height)
        let chain = ImageEffectChain {
            ColorGradeEffect.Blend(color: .black, opacity: 1)
            GlassEffect.Clear(cornerRadii: .zero, tint: .white, tintOpacity: 1, rimOpacity: 0, frost: 0, specularStrength: 0)
            BlurEffect.Backdrop(radius: 0, saturation: 1, brightness: 0.5)
        }
        let context = EffectContext(reduceTransparency: reduceTransparency)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try chain.encode(source: input, destination: output, context: context, budget: budget, session: ComputeEffectSession(device: device), into: &graph)
        }
        _ = try await ticket.completion()
        let center = try output.raster(.rgba8)[output.width / 2, output.height / 2]
        #expect(center.maximumDifference(from: expected) <= 1)
    }

    // --- [GRADES]

    @Test(.gpu) func aGradeMixesEachChannelFromTheOnesItsRowNames() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba32, 1, 1) { _, _ in SIMD4<Float>(0.125, 0.25, 0.5, 1) }
        let output = try device.output(.rgba32, 1, 1)
        let turn = ColorGradeEffect.Grade.channelMixer(red: SIMD3(0, 1, 0), green: SIMD3(0, 0, 1), blue: SIMD3(1, 0, 0), offset: SIMD3(0, 0, 0.25))
        let context = EffectContext(destination: .extendedLinearSRGB)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try turn.encode(source: source, destination: output, context: context, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        _ = try await ticket.completion()
        expectNoDifference(try output.raster(.rgba32)[0, 0].snapped(to: SIMD4(0.25, 0.5, 0.375, 1), within: 1e-4), SIMD4(0.25, 0.5, 0.375, 1))
    }

    // --- [LIMITS]

    @Test(.gpu) func aLimitReadsTheCropAndChannelOfItsPictureAndKeepsItsFloor() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>(1, 1, 1, 1) }
        let mask = try device.texture(.r8, 4, 1) { x, _ in [255, 0, 255, 0][x] }
        let output = try device.output(.rgba32, 2, 1)
        let effect = ColorGradeEffect.Blend(color: .black, opacity: 1).limited(least: 0.25)
        let coverage = Coverage.Raster(mask, pixelExtent: CGRect(x: 1, y: 0, width: 2, height: 1))
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(source: source, image: nil, coverage: coverage, destination: output, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        _ = try await ticket.completion()
        let light = try output.raster(.rgba32).values.map(\.x)
        #expect(abs(light[0] - 0.75) < 0.002)
        #expect(abs(light[1]) < 0.002)
    }

    // --- [LUMINANCE]

    @Test(
        .gpu,
        arguments: [([SIMD4(1, 0, 0, 1), SIMD4(0, 0.5, 0, 0.5), .zero], (0.2126 + 0.7152 * 0.5) / 1.5), ([SIMD4(4, 4, 4, 1), SIMD4(0, 0, 0, 1), SIMD4(4, 4, 4, 1)], 8.0 / 3), ([.zero, .zero], nil)]
            as [([SIMD4<Float16>], Double?)]) func luminanceIsTheMeanOfWhatAPictureCovers(pixels: [SIMD4<Float16>], mean: Double?) async throws
    {
        let device = try GPU.current.device
        let picture = try device.texture(.rgba16, pixels.count, 1) { x, _ in pixels[x] }
        let measured = try await SurfaceLumaSensor(device: device).measureLuminance(of: picture, sampling: .exact)
        expectNoDifference(measured.map { luminance in (luminance * 1e3).rounded() }, mean.map { luminance in (luminance * 1e3).rounded() })
    }

    @Test(.gpu) func aBoundedMeasurementOfARampIsWithinOneStepOfItsMean() async throws {
        let device = try GPU.current.device
        let ramp = try device.texture(.rgba16, 64, 1) { x, _ in
            let level = Float16(x) / 63
            return SIMD4(level, level, level, 1)
        }
        let measured = try #require(try await SurfaceLumaSensor(device: device, maxAnalysisDimension: 4).measureLuminance(of: ramp))
        #expect(abs(measured - 0.5) < 1.0 / 63)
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

    @Test(.gpu, arguments: Self.distanceMasks, Self.distanceFormats) func jumpFloodDistance(_ mask: (width: Int, height: Int, seeds: [Int]), _ format: MTLPixelFormat) async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let (width, height, seeds) = mask
        let foreground = (0..<(width * height)).map { seeds.contains($0) }
        let source =
            try format == .r8Unorm
            ? device.texture(.r8, width, height) { x, y in foreground[y * width + x] ? UInt8.max : 0 }
            : device.texture(.rgba32, width, height) { x, y in foreground[y * width + x] ? SIMD4<Float>(0, 0, 0, 1) : SIMD4<Float>(1, 0, 0, 0.5) }
        let output = try device.output(.rgba32, width, height)
        let ticket = try await ring.submit(label: #function) { graph throws(RenderingError) in
            try FieldImageEffect.signedDistance().encode(source: source, destination: output, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        let feedback = try await ring.awaitCompletion(ticket)
        expectNoDifference(feedback.error, nil)
        let expected = Self.signedDistances(foreground, width: width).map { SIMD4($0, max(0, $0), max(0, -$0), 1) }
        let actual = try output.raster(.rgba32).values
        try #require(actual.count == expected.count)
        let mismatch = actual.indices.first { index in actual[index].indices.contains { !(abs(actual[index][$0] - expected[index][$0]) <= 0.002) } }
        switch mismatch {
        case let index?: Issue.record("Field sample at (\(index % width), \(index / width)) was \(actual[index]), expected \(expected[index])")
        case nil: ()
        }
    }

    @Test(.gpu) func layerStylesDistance() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let (width, height) = (41, 27)
        let foreground = (0..<(width * height)).map { index in
            let (x, y) = (index % width, index / width)
            let body = (6..<29).contains(x) && (4..<22).contains(y)
            let notch = (21..<29).contains(x) && (14..<22).contains(y)
            let hole = (12..<16).contains(x) && (9..<13).contains(y)
            return body && !notch && !hole
        }
        let source = try device.texture(.rgba8, width, height) { x, y in foreground[y * width + x] ? SIMD4<UInt8>(0, 0, 255, 255) : .zero }
        let field = try device.output(.rgba32, width, height)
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

        let values = try field.raster(.rgba32).values
        let expected = Self.signedDistances(foreground, width: width).map { distance in distance - (distance < 0 ? -0.5 : 0.5) }
        try #require(values.count == expected.count)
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
