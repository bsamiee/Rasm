# [SWIFT_BENCHMARKS]

Swift suites under `tests/benchmarks/swift/` run `ordo-one/package-benchmark` through `BenchmarkSupport`. Use `docs/benchmarks/gate.md` for configurations and metric names, and `docs/Swift.md` for manifests.

## [01]-[PACKAGES]

`ordo-one/malloc-interposer` counts allocations in the `counted` phase alone. Rejected packages:

| [INDEX] | [PACKAGE]                           | [REASON]                                                   |
| :-----: | :---------------------------------- | :--------------------------------------------------------- |
|  [01]   | `apple/swift-collections-benchmark` | Time alone, no counts                                      |
|  [02]   | `XCTMetric`                         | Test plan refuses XCTest, and no metric counts allocations |
|  [03]   | Native thresholds and baselines     | Merge base is the base                                     |

## [02]-[LAYOUT]

```text
tests/benchmarks/swift/
  headless/Benchmarks/<Suite>/          # suites without a window or GPU
  metal/Benchmarks/MetalBenchmarks/     # suites on a Metal 4 device, warming one renderer
tests/support/swift/BenchmarkSupport/   # modes, units, smoke limits, GPU metric
```

- Cases take `<Type>.<member>` of the measured member, with parameters in `tags` under lowerCamelCase keys and values free of spaces and `/`
- `Benchmark.defaultConfiguration` takes `Measurement.current.configuration(tags:timing:)`, which reads `BENCHMARK_MODE`
- Benchmark manifests map trait `AllocationCounting` to the dependency's `MallocInterposer` trait and leave out `.defaults`

## [03]-[METAL]

`registerMetalWorkload`, `registerEffect`, and `registerSurfaceEffect` of `MetalRunner.swift` register GPU cases over a shared renderer:
- Cases warm until medians of 8 samples agree within 5%, then submit each frame before awaiting the one ahead of it
- `gpu_ns` leaves out time a frame overlaps the one ahead of it, and a missing GPU interval fails the case
- Alternating frames must differ, and the last one must match its warmup digest unless the case `evolves`
- `prepareOnGPU` runs setup passes (pyramids, lookup tables) once, outside measurement
- Cold compile cases pass a function constant unique to the run, as Metal caches pipelines across processes

## [04]-[RUNS]

`@rasm/nx-swift` infers a project per benchmark executable, hosted on `metal` where it links Metal, and targets without `BenchmarkPlugin` run without a comparison:

| [INDEX] | [CONFIGURATION] | [PHASES]                                                                                                      |
| :-----: | :-------------- | :------------------------------------------------------------------------------------------------------------ |
|  [01]   | Default         | `instructions`, `counted`, then `timed` in each round, alternating the merge base of `base` and the workspace |
|  [02]   | `smoke`         | One iteration of each case at HEAD, reported with no comparison                                               |
|  [03]   | `stacks`        | `counted` with `--allocation-stacks`                                                                          |

| [INDEX] | [NATIVE]                                            | [METRIC]                                                | [PHASE]          |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------ | :--------------- |
|  [01]   | `instructions`                                      | Same name                                               | `instructions`   |
|  [02]   | `mallocCountTotal`, `mallocBytesCount`              | `alloc_count`, `alloc_bytes`                            | `counted`        |
|  [03]   | `memoryLeakedBytes`                                 | `live_bytes`, with no growth tolerated                  | `counted`        |
|  [04]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | `counted`        |
|  [05]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | `timed`, `smoke` |
|  [06]   | Custom GPU metrics                                  | `gpu_ns`, `encode_ns`, `gpu_*`, `pass_<label>_ns`       | Every phase      |

- Each run clears `outputDir` and writes one report, `<project>.json`, naming entries of a suite other than the project `<suite>/<case>`
- Merge-base trees build in their own scratch path under `.cache/` of the merge-base checkout
- Nx fails a run on a scaled export header, a missing or repeated metric, or a failure the benchmark output reports behind a clean exit
- Swift counts depend on the compiler, so every count stays a paired metric and no case holds a counted assertion
- Profilers attach to a built executable started directly with `BENCHMARK_MODE` and `--filter`

## [05]-[SUITES]

Each case group names the production change that turns it red and the metric that change moves first:

- `Appearance` `PerceptualColor.gamutMapped`: `ColorGamut.bisectChroma` takes more bisection steps, or `gamutMapped` drops its in-gamut early return (`instructions`)
- `Appearance` `PerceptualColor.encoded`: `ColorGamut.encodeTransfer` applies its transfer per scalar in place of per `SIMD3` (`instructions`)
- `Appearance` `PerceptualColor.mixed`: `PerceptualColor.mixed` computes `.oklab` twice per operand (`instructions`)
- `Appearance` `PerceptualColor.deltaE`: `deltaE2000` computes `cieLab` per term in place of once per color (`instructions`)
- `Appearance` `PerceptualColor.contrast`: `contrast(against:)` rebuilds its backdrop arrays or readings per surface (`alloc_count`)
- `Appearance` `ViewingConditions.correlates`: `forwardCAM16` and `forwardHellwig2022` build a `CAMEnvironment` per call in place of the stored one (`instructions`)
- `Appearance` `ViewingConditions.color`: `inverseCAM16` and `inverseHellwig2022` build a `CAMEnvironment` per call (`instructions`)
- `Appearance` `ViewingConditions.difference`: `ViewingConditions.ucs(of:)` computes correlates twice per color (`instructions`)
- `Appearance` `ColorDeficiency.simulate`: `ConeType.deprived` builds its projection bases per call in place of the static table (`alloc_count`)
- `Appearance` `ColorDeficiency.daltonize`: `daltonize` simulates twice before redistributing (`instructions`)
- `Appearance` `ColorDeficiency.isConfusable`: `isConfusable` builds the dichromacy list per call or tests every deficiency (`alloc_count`)
- `Appearance` `SolvedColorScheme.solve`: `ContrastSolver.solve` always runs `correcting()`, rebuilding the scheme per bisection probe (`instructions`)
- `Appearance` `ColorScale.solve`: `ColorScale.tone()` finds the chroma cusp per tone, or `ContrastEvaluation.solve` takes more samples (`instructions`)
- `ConcurrencyRPC` `Broadcast.yield`: `Broadcast.yield` copies its continuations into a new array per message (`alloc_count`)
- `ConcurrencyRPC` `JSONLines.chunks`: `Chunks.Frames.frame` copies the remainder per frame in place of keeping its slice (`alloc_bytes`)
- `ConcurrencyRPC` `JSONRPCError.encode`: `EncodedError.encode` bridges every node through `NSError` (`alloc_count`)
- `ConcurrencyRPC` `JSONRPCError.reason`: `JSONRPCError.reason(classifying:)` tests its casts before the cheap cases (`instructions`)
- `Data` `JSONLines.encode`: `JSONLines.encode` copies the line again to append its newline (`alloc_count`)
- `Data` `JSONLines.decode`: `JSONLines.decode` copies the body into `Data`, or validates through `String` in place of `UTF8Span` (`alloc_bytes`)
- `Data` `JSONValue.encode`: `JSONEncodingNode` wraps children through an extra array per container (`alloc_count`)
- `Data` `JSONValue.decode`: `JSONDecodingNode` tries a decode that throws `typeMismatch` on every node first (`alloc_count`)
- `Data` `Hex.encode`: `Hex.encode` formats each byte as a `String` in place of writing in place (`alloc_count`)
- `Data` `Hex.decode`: `Hex.decode` copies the text in place of reading its contiguous span (`alloc_bytes`)
- `Data` `EncodedError.encode`: `EncodedError.encodeNode` scans for each child from the start (`instructions`)
- `Data` `AggregateError.traverse`: `AggregateError.failures(in:)` concatenates a fresh array per visited item (`alloc_bytes`)
- `Data` `SearchMatcher.ranked`: `rankedEntries` sorts every hit in place of the bounded heap (`instructions`)
- `Data` `SearchMatcher.rankedMatches`: `rankedMatches` highlights every candidate in place of the winners (`alloc_count`)
- `Data` `SearchMatcher.emphasis`: `normalize(highlighting:)` folds every character, dropping its ASCII path (`alloc_count`)
- `Interface` `SecondOrderDynamics.sample`: `SecondOrderDynamics` builds its `Spring` per sample in place of once (`instructions`)
- `Interface` `BallisticSpring.sample`: `BallisticSpring` samples motion after settling (`instructions`)
- `Interface` `OverlayReducer.reduce`: `OverlayReducer.reduce` regroups bands on events that touch no lane (`alloc_count`)
- `WindowLayout` `WindowPlacement.resolve`: `largestEmptyRect` searches linearly in place of `partitioningIndex` (`instructions`)
- `WindowLayout` `AxisSolveRequest.spans`: `AxisSolveRequest.spans` scans levels linearly in place of `partitioningIndex` (`instructions`)
- `WindowLayout` `StripWorkspace.resolveLayout`: `StripWorkspace.geometry()` computes column tracks per column (`alloc_count`)
- `WindowLayout` `TilingWorkspace.inserting`: `TilingNode.inserting` rebuilds subtrees off the target path (`alloc_count`)
- `WindowLayout` `TilingWorkspace.balancing`: `TilingNode.balanced()` computes each child extent inside its fold (`instructions`)
- `WindowLayout` `TilingWorkspace.neighbor`: neighbor lookup searches resolved frames linearly in place of the dictionary (`instructions`)
- `WindowLayout` `TilingNode.resolveFrames`: `resolveFrames` copies child bounds per node (`alloc_count`)
- `WindowLayout` `TilingNode.splitBoundaryHit`: `TilingNode.divider()` visits every subtree, not only those containing the point (`instructions`)
- `WindowLayout` `ZoneLayout.resolvedZoneRects`: `GridZoneModel.resolved` computes extents per index (`instructions`)
- `WindowLayout` `ZoneLayout.selectZone`: `selectZone` resolves zone rects inside its scoring closure (`instructions`)
- `WindowLayout` `ZoneLayout.combinedZonesRect`: `combinedZonesRect` resolves zone rects once per index (`instructions`)
- `WindowLayout` `StashLedger.stashing`: `StashLedger.stashing` clamps the incoming rect per entry (`instructions`)
- `WindowLayout` `StashLedger.updatingReveal`: `updatingReveal` loses `consuming` and copies its entries per probe (`alloc_count`)
- `WindowLayout` `RadialState.moving`: `RadialState.moving` computes every slot sector, not only the hit slot (`instructions`)
- `CoreEffects` `VectorGeometry.buildScene`: `VectorGeometry.buildScene` drops its digest cache and appends identical geometry again (`alloc_bytes`)
- `CoreEffects` `BlurEffect.encode`: `SurfaceBlur.filterStages` drops the large-radius mip pass (`gpu_ns`)
- `CoreEffects` `GlassEffect.encode`: `GlassEffect.frosted()` builds the frost pyramid when frost is 0 (`gpu_ns`)
- `CoreEffects` `FlutedGlassEffect.encode`: `Fluted_glass` refracts every pixel in place of the flat path (`gpu_ns`)
- `CoreEffects` `LiquidDynamicsEffect.encode`: `LiquidFunction` loops past its drop clamp (`gpu_ns`)
- `CoreEffects` `LightingEffect.encode`: halation replaces its separable convolution with a 2D kernel (`gpu_ns`)
- `CoreEffects` `OpticsEffect.encode`: `OpticsEffect` builds its PSF passes per frame in place of its cached resources (`gpu_ns`)
- `CoreEffects` `ColorGradeEffect.encode`: `ColorGradeEffect.draw` uploads its LUT per frame (`alloc_bytes`)
- `CoreEffects` `SurfaceFinishEffect.encode`: `SurfaceFinishEffect.draw` scatters more glitter and foil levels (`gpu_ns`)
- `CoreEffects` `Pass.vector`: `VectorPreparation` bin cache shrinks below 2 scenes, rerunning `vector_tile_bins` (`gpu_ns`)
- `CoreEffects` `BlurEffect.prepareSource`: `prepareSource` reduces each pyramid level from level 0 (`wall_ns`)
- `CoreEffects` `SurfaceLumaSensor.measureLuminance`: `SurfaceLumaSensor.reduce` ignores bounded sampling (`wall_ns`)
- `CoreEffects` `PlatformImagePass.learnedTone`: `learnedTone` drops its `ToneLattice` cache (`alloc_count`)
- `CoreEffects` `LiquidParticles.encode`: `LiquidParticles.encode` adds density rounds per substep (`gpu_ns`)
- `Finishing` `FinishingEffect.encode`: `FinishingAntialiasing.draw` stops scaling its search length by the sample budget (`gpu_ns`)
- `Finishing` `MediaEffect.encode`: `MediaEffect` reloads its glyph atlas per frame (`alloc_count`)
- `Finishing` `FinishingRelight.encode`: `depth_relight` derives normals per light (`gpu_ns`)
- `Finishing` `FinishingMotionBlur.encode`: `FinishingMotionBlur` drops its tile maximum pass (`gpu_ns`)
- `Finishing` `FinishingGuidedFilter.encode`: `FinishingGuidedFilter.passes` runs at full resolution (`gpu_ns`)
- `Finishing` `FinishingDetail.encode`: `FinishingDetail` builds more pyramid levels than its gains read (`gpu_ns`)
- `Finishing` `FinishingDehaze.encode`: dark channel takes one wide window in place of doubling strides (`gpu_ns`)
- `Finishing` `FinishingContours.encode`: `FinishingStructureTensor` blurs with a 2D window in place of separable passes (`gpu_ns`)
- `Finishing` `FinishingHatching.encode`: `image_hatch` samples the tensor per layer (`gpu_ns`)
- `Finishing` `FinishingSpotInk.encode`: `spot_ink` evaluates all four plate screens past `count` (`gpu_ns`)
- `Finishing` `FinishingWatercolor.encode`: `FinishingWatercolor` drops its cached pigment texture (`alloc_count`)
- `Finishing` `FinishingStipple.encode`: `FinishingStipple` measures and floods twice per round (`gpu_ns`)
- `Finishing` `FinishingGainMap.encode`: `Gain_applied` drops its zero-weight skip, or interpolates weights per pixel (`gpu_ns`)
- `Finishing` `FinishingGainMap.encodeGain`: `encode_gain` computes gain per channel in the luminance variant (`gpu_ns`)
- `Finishing` `FinishingAntialiasing.encode`: `Edge_antialias` samples protection per search tap (`gpu_ns`)
- `Finishing` `FinishingEngraving.encode`: `Line_engraving` takes a multi-tap gradient in place of one central difference (`gpu_ns`)
- `Finishing` `FinishingColorMatch.fit`: `FinishingColorMatch.fit` ignores its maximum sample extent (`gpu_ns`)
- `Materials` `MaterialEffect.encode`: `material` drops its threadgroup height tile (`gpu_ns`)
- `Materials` `BackgroundEffect.encode`: `BackgroundEffect.draw` loses a loop clamp (`gpu_ns`)
- `Materials` `ClearSky.encode`: `clear_sky` integrates scattering per pixel in place of its lookup table (`gpu_ns`)
- `Materials` `WorldTexture.encode`: `WorldTexture` samples every projection where weights are 0 (`gpu_ns`)
- `Materials` `MaterialEffect.projected`: projected placement ignores `place.joined` (`gpu_ns`)
- `Pipeline` `Pipeline.passTimings`: `Renderer.run` splits timestamped passes into encoders or syncs between them (`gpu_ns`)
- `Pipeline` `Pipeline.compileCold`: glass shader helpers inline or unroll further (`wall_ns`)
- `Simulation` `SpatialCellIndex.encode`: `SpatialCellIndex` scans cells serially in place of hierarchical levels (`gpu_ns`)
- `Simulation` `FieldSimulation.fluid`: pressure dispatches over the full grid per half sweep (`gpu_ns`)
- `Simulation` `FieldSimulation.wave`: lower CFL factor adds wave substeps (`gpu_ns`)
- `Simulation` `FieldEffect.encode`: `noiseField` drops its half-resolution bake (`gpu_ns`)
- `Simulation` `FieldSimulation.liquify`: `liquify` reruns its seed pass per frame (`gpu_ns`)
- `Simulation` `FieldImageEffect.signedDistance`: `jumpFlood` stores wider labels or adds steps (`gpu_ns`)
- `Simulation` `FieldEffect.encodeStep`: `reactionDiffusion` drops its resource cache (`alloc_count`)
- `Simulation` `AlphaOutline.encode`: `AlphaOutline` floods the full span, dropping `reach` (`gpu_ns`)
- `Simulation` `ParticleLayers.imageMorph`: prepared coverage sorts image points per frame (`gpu_ns`)
- `Simulation` `PlatformImagePass.imagePyramid`: `imagePyramid` reduces each level from level 0 (`gpu_ns`)
- `Simulation` `PlatformImagePass.bounceLight`: `bounceLight` drops its cached history (`alloc_count`)
- `Simulation` `WeatherLayer.precipitation`: `precipitation` evaluates more layers or scatter levels (`gpu_ns`)
- `Simulation` `WeatherLayer.cover`: `cover` computes slope cosines per pixel (`gpu_ns`)
- `Simulation` `FieldImageEffect.radiance`: `radiance` drops its occupancy tiles (`gpu_ns`)
- `Simulation` `PlatformImagePass.frameInputs`: `frameInputs` splits depth and motion into separate dispatches (`gpu_ns`)
- `Simulation` `CloudLayer.encode`: `CloudLayer` marches every output pixel at full resolution (`gpu_ns`)
- `Simulation` `CelebrationBurst.encode`: drag integrals move into the per-vertex shader (`gpu_ns`)
- `Simulation` `ParticleLayers.curlRibbons`: `RibbonHistory` cache keys on time, reallocating samples (`alloc_count`)
- `Simulation` `OceanSurface.encode`: `OceanSurface.evolve` seeds its spectrum per frame (`gpu_ns`)
- `Simulation` `ParticleEffect.simulation`: flocking scans all particles in place of `SpatialCellIndex` cells (`gpu_ns`)
- `Simulation` `CurveTubeScene.encode`: curve geometry turns non-opaque (`gpu_ns`)
- `Simulation` `GroundCover.encode`: `GroundCover` ignores its distance thinning (`gpu_ns`)
- `Simulation` `TrailAgents.encode`: `TrailAgents` cache keys on time, reallocating agents and fields (`alloc_count`)
- `Transitions` `ImageTransition.encode`: `ImageTransition.minifies` holds for every case, building pyramids for all (`gpu_ns`)
- `Transitions` `RenderedImageTransition.bokehDissolve`: `filterablePyramid` builds the full mip chain (`gpu_ns`)
- `Transitions` `RenderedImageTransition.flowMorph`: `pair_FlowMorph_kernel` iterates its consistency check (`gpu_ns`)
- `Transitions` `RenderedImageTransition.depthPush`: `depthPush` ignores its sample budget and step clamp (`gpu_ns`)
- `Transitions` `RenderedImageTransition.shardBreak`: shard attachments turn private in place of memoryless (`gpu_ns`)
- `Viewport` `ViewportDaylight.sunShadow`: `viewport_sun_shadow` traces to the closest hit in place of any hit (`gpu_ns`)
- `Viewport` `ViewportDaylight.sunlightAndMap`: `sunlight` dispatches one pass per path sample (`gpu_ns`)
- `Viewport` `ViewportDaylight.skyExposure`: `skyExposure` drops its ray clamp or traces to the closest hit (`gpu_ns`)
- `Viewport` `ViewportDrawing.draftingLines`: `draftingLines` draws each pencil pass in its own render pass (`gpu_ns`)
- `Viewport` `ViewportSplats.draw`: `ViewportSplats.sorted` drops its threadgroup sort (`gpu_ns`)
- `Viewport` `ViewportVisibility.ambientOcclusion`: `ambientOcclusion` ignores its filter stride (`gpu_ns`)
- `Viewport` `ViewportVisibility.cavityShade`: `viewport_cavity_shade` ignores its stride (`gpu_ns`)
- `Viewport` `ViewportVisibility.eyeDomeShade`: `viewport_eye_dome_shade` samples the long ring densely (`gpu_ns`)
- `Viewport` `ViewportVisibility.contactShadow`: `contactShadow` drops its march step clamp (`gpu_ns`)
- `Viewport` `ViewportVisibility.occludedGhost`: `viewport_occluded_ghost` searches the full outline square (`gpu_ns`)
- `Viewport` `ViewportVisibility.resolveHistory`: `resolveHistory` reprojects on reset (`gpu_ns`)
- `Viewport` `ViewportVisibility.groundReflection`: `viewport_ground_reflection` marches linearly in place of the depth pyramid (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.printSurface`: `printSurface` branches per pixel in place of function-constant variants (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.referenceGrid`: `viewport_reference_grid` reads occlusion per line (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.isolineBands`: `isolineBands` binds the labeled variant with no label mask (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.materialCapture`: `viewport_matcap_shade` rotates its view basis per pixel (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.surfaceAngleMap`: `viewport_surface_angle_map` derives normals from positions (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.coolWarmShade`: `viewport_cool_warm_shade` evaluates highlights at 0 (`gpu_ns`)
- `Viewport` `ViewportSurfaceStyle.reflectionLines`: `viewport_reflection_lines` supersamples stripes (`gpu_ns`)
- `Viewport` `ViewportDrawing.sectionCap`: `sectionCap` allocates a wider winding target (`gpu_ns`)
- `Viewport` `ViewportDrawing.xray`: `xray` accumulates into a private texture with a resolve pass (`gpu_ns`)
- `Viewport` `ViewportDrawing.layeredTransparency`: `layeredTransparency` peels depth in place of one imageblock pass (`gpu_ns`)
- `Visualization` `ChartVisualization.line`: `line` skips sample reduction and reads every sample (`gpu_ns`)
- `Visualization` `ChartVisualization.waveform`: `waveform` reduces with block 1 (`gpu_ns`)
- `Visualization` `FlowTrails.advance`: `advance` splits fade and trails into separate render passes (`gpu_ns`)
- `Visualization` `GlyphAtlas.buildAndRender`: `glyph_atlas` tests every outline curve per texel (`gpu_ns`)
- `Visualization` `ChartVisualization.density`: `density_accumulate` dispatches per cell over all points (`gpu_ns`)
- `Visualization` `ChartVisualization.scatter`: `scatter` sorts marks again or validates them in a second pass (`instructions`)
- `Visualization` `ChartVisualization.treemap`: `TreemapNode.vertices` builds an array per recursion level (`alloc_count`)
- `Visualization` `GlyphVisualization.draw`: band indices sort curves per band (`instructions`)
- `Visualization` `PathVisualization.draw`: `StrokeMarks` turns private in place of memoryless (`gpu_ns`)
- `Visualization` `RadialGaugeEffect.encode`: `Gauge` loops over every tick per pixel (`gpu_ns`)
- `Visualization` `InterfaceEffect.encode`: merged controls evaluate a wider reach (`gpu_ns`)
- `Visualization` `SelectionAnts.encode`: `selection_ants_field` takes a multi-tap gradient (`gpu_ns`)
- `Visualization` `GlyphVisualization.dryMedia`: `dry_media` branches on substrate at run time (`gpu_ns`)
- `Visualization` `RasterVisualization.compare`: `image_compare` widens its alignment search (`gpu_ns`)
- `Visualization` `RasterVisualization.heatCells`: `heat_cells` takes neighbor taps in place of the analytic corner (`gpu_ns`)
- `Visualization` `RasterVisualization.hillshade`: `hillshade` computes slope per light (`gpu_ns`)
- `Visualization` `SpectrogramRing.appendAndResolve`: `SpectrogramRing.appending` rewrites the ring per append (`gpu_ns`)
- `Visualization` `RasterVisualization.lineConvolution`: `lineConvolution` integrates a fixed maximum length (`gpu_ns`)
