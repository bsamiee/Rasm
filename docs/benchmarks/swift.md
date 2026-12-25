# [SWIFT_BENCHMARKS]

Swift suites under `tests/benchmarks/swift/` run `ordo-one/package-benchmark` through `BenchmarkSupport`. Use `docs/benchmarks/gate.md` for configurations and metric names, and `docs/Swift.md` for manifests.

## [01]-[PACKAGES]

`ordo-one/malloc-interposer` counts allocations in the `counted` phase. Stack capture runs separately because it adds work and allocations per sample.

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/swift/
│   ├── headless/Benchmarks/<Suite>/       # Suites without a window or GPU
│   └── metal/Benchmarks/MetalBenchmarks/  # Suites on a Metal 4 device, warming one renderer
└── support/swift/BenchmarkSupport/        # Benchmark cases, phases, and units
```

- Benchmark manifests map trait `AllocationCounting` to the dependency's `MallocInterposer` trait and leave out `.defaults`
- Recorded inputs sit in `Fixtures/` of their suite, beside the script that records them

## [03]-[CASES]

`BenchmarkCase` states an operation of a headless suite by its input, its work, and a check of its answer:

```swift
BenchmarkCase("find-nearest", "scattered", 100_000, "rectangles", moves: [.instructions, .timed], input: Lookup.init(rectangles:), run: \.nearest) { lookup, found in
    found == lookup.nearestByScan
}.register()
```

- Names read `<operation>/<regime>/<size>-<unit>`, and exports write `_` for `/`
- `moves` names each phase a case runs in, so a case skips phases its named change moves nothing in
- `check` reads one answer of a call made after the series and fails the case on a wrong one
- Checks take their expected value from a source outside the measured code (closed formula, plain search, recorded bytes)
- Counting phases run a case for 0.1 seconds, as a count repeats from call to call, and the timed phase for 1 second
- Timed runs refuse a Mac in Low Power Mode or above its nominal thermal state

## [04]-[METAL]

`registerMetalWorkload`, `registerEffect`, and `registerSurfaceEffect` of `MetalRunner.swift` register GPU cases over a shared renderer:
- Timed, counted, and instruction runs warm until successive medians of 8 GPU samples agree within 5% or warmup reaches its limit
- Each measured step submits the next frame before awaiting the current frame
- `gpu_ns` measures only the completed interval beyond its predecessor's end time. Missing and nonpositive intervals fail the case
- Cases take `<Type>.<member>` of the measured member, with parameters in `tags` under lowerCamelCase keys and values free of spaces and `/`
- Alternating frames must differ, and the last one must match its warmup digest unless the case `evolves`
- `prepareOnGPU` runs setup passes (pyramids, lookup tables) once, outside measurement
- Cold compile samples use a specialization name unique to the run and iteration

## [05]-[RUNS]

`@rasm/nx-swift` infers a project per benchmark executable, hosted on `metal` where it links Metal, and targets without `BenchmarkPlugin` run without a comparison:

| [INDEX] | [CONFIGURATION] | [PHASES]                                                                                                      |
| :-----: | :-------------- | :------------------------------------------------------------------------------------------------------------ |
|  [01]   | Default         | `instructions`, `counted`, then `timed` in each round, alternating the merge base of `base` and the workspace |
|  [02]   | `stacks`        | `counted` with `--allocation-stacks`                                                                          |

| [INDEX] | [NATIVE]                                            | [METRIC]                                                | [PHASE]        |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------ | :------------- |
|  [01]   | `instructions`                                      | Same name                                               | `instructions` |
|  [02]   | `mallocCountTotal`, `mallocBytesCount`              | `alloc_count`, `alloc_bytes`                            | `counted`      |
|  [03]   | `memoryLeakedBytes`                                 | `live_bytes`, with no growth tolerated                  | `counted`      |
|  [04]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | `counted`      |
|  [05]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | `timed`        |
|  [06]   | Custom GPU metrics                                  | `gpu_ns`, `encode_ns`, `gpu_*`, `pass_<label>_ns`       | Every phase    |

- Each run removes the earlier `*.bench.json` files of its output folder and writes one report, `<project>.bench.json`, naming entries of a suite other than the project `<suite>/<case>`
- Merge-base trees build in their own scratch path under `.cache/` of the merge-base checkout, reusing the user's SwiftPM downloads and build cache
- Nx fails a run on a scaled export header, a missing or repeated metric, or a failure the benchmark output reports behind a clean exit
- Swift counts depend on the compiler, so every count stays a paired metric and no case holds a counted assertion
- Profilers attach to a built executable started directly with `BENCHMARK_MODE` and `--filter`

## [06]-[SUITES]

Each case group names the production change that turns it red and the metric that change moves first:
- `Appearance` `PerceptualColor.gamutMapped`: `Gamut.maximumChroma(lightness:hue:)` taking more steps, or `gamutMapped` dropping its in-gamut return (`instructions`)
- `Appearance` `PerceptualColor.encoded`: `Gamut.encode` applies its transfer per scalar in place of per `SIMD3` (`instructions`)
- `Appearance` `PerceptualColor.mixed`: `PerceptualColor.mixed` computes `.oklab` twice per operand (`instructions`)
- `Appearance` `PerceptualColor.deltaE`: `deltaE2000` computes `cieLab` per term in place of once per color (`instructions`)
- `Appearance` `PerceptualColor.contrast`: `Contrast.Evaluation` rebuilds its backdrop arrays or readings per surface (`alloc_count`)
- `Appearance` `ViewingConditions.correlates`: `correlates(of:model:)` building a `Response` per call (`instructions`)
- `Appearance` `ViewingConditions.color`: `color(_:_:_:model:)` building a `Response` or inverting `cat16` per call (`instructions`)
- `Appearance` `ColorDeficiency.simulate`: `ColorDeficiency.Cone.projected` builds its projections per call in place of the static table (`alloc_count`)
- `Appearance` `ColorDeficiency.daltonize`: `daltonize` simulates twice before redistributing (`instructions`)
- `Appearance` `PerceptualColor.isConfusable`: `isConfusable` builds the dichromacy list per call or tests every deficiency (`alloc_count`)
- `Appearance` `SolvedColorScheme.init`: `corrected(_:)` rebuilding the scheme per bisection probe (`instructions`)
- `Appearance` `PerceptualColor.tones`: `tones` finding the cusp per tone, or more `Contrast.Evaluation` samples (`instructions`)
- `ConcurrencyRPC` `Broadcast.yield`: `Broadcast.yield` copies its continuations into a new array per message (`alloc_count`)
- `ConcurrencyRPC` `JSONRPCError.encode`: `EncodedError.encode` bridges errors conforming to `DomainError` through `NSError` (`alloc_count`)
- `ConcurrencyRPC` `JSONRPCError.init(classifying:)`: `JSONRPCError.init(classifying:)` tests its casts before the cheap cases (`instructions`)
- `Data` `JSONEncoder.encodeLine`: `encodeLine` copies the line again to append its newline (`alloc_count`)
- `Data` `TaggedCodable.decode`: the generated `init(from:)` opens a keyed container per field in place of one per value (`alloc_count`)
- `Data` `JSONValue.encode`: `JSONValue.encode` maps children through an extra array per container (`alloc_count`)
- `Data` `JSONValue.decode`: `JSONValue.init(from:)` tries a rare kind ahead of `String` and `Double`, each miss throwing `typeMismatch` (`alloc_count`)
- `Data` `Sequence.hexEncodedString`: `hexEncodedString` formats each byte as a `String` in place of appending two digits (`alloc_count`)
- `Data` `RangeReplaceableCollection.init(hexEncoded:)`: `init(hexEncoded:)` copies the text in place of reading its contiguous span (`alloc_bytes`)
- `Data` `EncodedError.encode`: `Error.causes` walks causes past `maximumDepth` (`instructions`)
- `Data` `Sequence.mapCollectingErrors`: `mapCollectingErrors` concatenates a fresh array per visited item (`alloc_bytes`)
- `Data` `BoundedCache.insert`: `insert` searches every entry for the one used longest ago in place of reading the end of its list (`instructions`)
- `Data` `SearchMatcher.ranked`: `ranked` sorts every hit in place of keeping the `limit` best (`instructions`)
- `Data` `SearchIndex.ranked`: `ranked` copies a row before its letters admit it, or searches folded text through `Foundation` (`instructions`)
- `Data` `SearchIndex.init`: `init` splits a keyword or subtitle again that an earlier row holds (`alloc_count`)
- `Data` `SearchMatcher.match`: `traced` keeps an origin per character of the title and subtitle twice (`alloc_count`)
- `Interface` `SecondOrderDynamics.sample`: `SecondOrderDynamics` builds its `Spring` per sample in place of once (`instructions`)
- `Interface` `OverlayReducer.reduce`: `OverlayReducer.reduce` regroups bands on events that touch no lane (`alloc_count`)
- `WindowLayout` `WindowPlacement.fill`: `largestEmptyRect` searches linearly in place of `partitioningIndex` (`instructions`)
- `WindowLayout` `TilingNode.drag`: `TilePlacement.filling` solves the areas of a container once per child (`instructions`)
- `CoreEffects` `VectorGeometry.buildScene`: repeated path geometry gets distinct storage per primitive (`alloc_bytes`)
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
