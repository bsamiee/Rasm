# [SWIFT_BENCHMARKS]

Swift suites under `tests/benchmarks/swift/` run `ordo-one/benchmark` through `BenchmarkSupport`. Use `docs/benchmarks/gate.md` for configurations and metric names, and `docs/Swift.md` for manifests.

## [01]-[PACKAGES]

`ordo-one/malloc-interposer` counts allocations in the `counted` phase. Stack capture runs separately because it adds work and allocations per sample.

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/swift/
│   ├── headless/Benchmarks/<Suite>/       # Suites that run without a Metal host
│   └── metal/Benchmarks/MetalBenchmarks/  # Suites on a Metal 4 device, warming one renderer
└── support/swift/BenchmarkSupport/        # Benchmark cases, phases, and units
```

- Benchmark manifests map trait `AllocationCounting` to the dependency's `MallocInterposer` trait and leave out `.defaults`
- `Package.resolved` pins the packages of every trait, as `nx upgrade` resolves with all of them on
- Recorded inputs sit in `Fixtures/` of their suite, beside the script that records them

## [03]-[CASES]

In this headless `BenchmarkCase`, `Lookup.nearest` queries the spatial index for each point. `nearestByScan` supplies reference distances after measurement.

```swift
BenchmarkCase("find-nearest", "scattered", 100_000, "rectangles", moves: [.instructions, .timed], input: { Lookup(rectangles: $0) }, run: \.nearest) { lookup, found in
    found.elementsEqual(lookup.nearestByScan) { nearest, wanted in abs(nearest - wanted) < 1e-9 }
}.register()
```

- Names read `<operation>/<regime>/<size>-<unit>`, and exports write `_` for `/`
- Use `moves` to select the phases that measure the cost a change can affect
- Each series reuses one input. After measurement, `run` uses that input once more and `check` compares the answer
- Derive the expected value independently from a formula, a plain search or recorded bytes
- Release the input's resources in `register(teardown:)`. Teardown runs even when the final call or comparison fails
- `BenchmarkCase` sets `maxDuration` to 100 ms for `instructions` and `counted`, and 1 s for `timed`
- Timed runs refuse a Mac in Low Power Mode or above its nominal thermal state

## [04]-[METAL]

Use `registerMetalWorkload` or `registerEffect` in `MetalRunner.swift` for GPU cases that share a renderer.

- Timed, counted, and instruction runs warm until successive medians of 8 GPU samples agree within 5% or warmup reaches its limit
- Each measured step submits the next frame and stops measurement as soon as the preceding frame completes
- Only `timed` runs report the completed frame's GPU metrics. They count its allocations after measurement stops
- `gpu_ns` measures only the completed interval beyond its predecessor's end time. Missing and nonpositive intervals fail the case
- Cases take `<Type>.<member>` of the measured member, with parameters in `tags` under lowerCamelCase keys and values free of spaces and `/`
- Warmup records distinct digests for two alternating frames. Teardown awaits the last frame before releasing the workload's residency set
- The last digest must match its warmup frame. For an `evolves` case it must differ from both warmup digests
- `prepareOnGPU` runs setup passes (pyramids, lookup tables) once, outside measurement
- Cold compile samples use a specialization name unique to the run and iteration, and state the archive of their kernel and the shader library beside the time
- Cases state one size and one resolution, as every build runs the same one, and a second joins only where a change can move it alone
- `FrameRing.Configuration.commandLimit` bounds the wait for the oldest submission. The ring retains its resources until GPU feedback arrives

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
|  [03]   | `memoryLeakedBytes`                                 | `live_bytes`                                            | `counted`      |
|  [04]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | `counted`      |
|  [05]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | `timed`        |
|  [06]   | Custom GPU metrics                                  | `gpu_ns`, `encode_ns`, `gpu_*`, `pass_<label>_ns`       | `timed`        |
|  [07]   | Cold compilation                                    | `pipeline_archive_bytes`, `library_bytes`               | `timed`        |

- A comparison replaces earlier `*.bench.json` files in its output folder with `<project>.bench.json`. Other suites use `<suite>/<case>` names
- Merge-base trees build in their own scratch path under `.cache/` of the merge-base checkout, reusing the user's SwiftPM downloads and build cache
- Nx rejects scaled headers, partial sets of native metrics within a phase and any metric exported twice for one case, even across phases
- Failures the benchmark output reports behind a clean exit fail the run too
- On macOS, Nx forms `--triple` from the compiler's unversioned triple and the deployment target in each checkout's benchmark manifest
- Both sides use the `Release` value of `SWIFT_OPTIMIZATION_LEVEL` when `XCODE_XCCONFIG_FILE` supplies it
- An increase in the worst observation of `live_bytes` or `retain_release_delta` fails the comparison
- Swift counts depend on the compiler, so every count stays a paired metric and no case holds a counted assertion
- Profilers attach to a built executable started directly with `BENCHMARK_MODE` and `--filter`

## [06]-[SUITES]

Each case group names the production change that turns it red and the metric that change moves first:
- `Appearance` `map-gamut`: `Gamut.maximumChroma(lightness:hue:)` takes more steps, or `gamutMapped` drops its in-gamut return (`instructions`)
- `Appearance` `solve-scheme`: `corrected(_:)` rebuilds the scheme per bisection probe (`instructions`)
- `ConcurrencyRPC` `broadcast-messages`: `Broadcast.yield` copies its continuations into a new array per message (`alloc_count`)
- `ConcurrencyRPC` `answer-requests`: `Connection` or `Server` handles one request at a time, or flushes a socket per byte range (`wall_ns`)
- `Data` `encode-lines`: `encodeLine` copies the line again to append its newline (`alloc_bytes`)
- `Data` `decode-lines`: `JSONValue.init(from:)` tries a rare kind ahead of `String` and `Double`, each miss throwing `typeMismatch` (`alloc_count`)
- `Data` `rank-commands`: `SearchIndex.ranked` copies a row before its letters admit it, or sorts every hit in place of the best (`instructions`)
- `Data` `index-commands`: `SearchIndex.init` splits a keyword or subtitle again that an earlier row holds (`instructions`)
- `Data` `insert-past-capacity`: `BoundedCache.insert` searches every entry for the one used longest ago (`instructions`)
- `Interface` `find-nearest`: `SpatialIndex.nearest` visits every leaf in place of the closer branch (`instructions`)
- `Interface` `flow-tags`: `FlowLayout` measures each tag again for every line (`instructions`)
- `Interface` `pan-graph`: `GraphCanvas` routes edges again or evaluates nodes out of sight for each step of its viewport (`instructions`)
- `Interface` `show-notices`: `OverlaySchedule` sorts its waiting requests again for each one it admits, or `OverlayController` draws every card for one that waits (`instructions`)
- `Interface` `step-list`: `ListBox` flattens and filters every row for each step of its highlight, or evaluates rows out of sight (`instructions`)
- `Interface` `type-character`: `CodeEditor` copies or scans the whole text for each key (`alloc_bytes`)
- `WindowLayout` `fill-free-space`: `largestEmptyRect` searches linearly in place of `partitioningIndex` (`instructions`)
- `WindowLayout` `swipe-strip`: `geometry(reusing:)` solves its columns again for each offset, or `retaining` rebuilds unchanged ones (`instructions`)
- `WindowLayout` `drag-window`: `TilePlacement.filling` solves the areas of a container once per child (`instructions`)
- `CoreEffects` `BlurEffect.encode`: `BlurEffect.filterStages` drops the large-radius mip pass (`gpu_ns`)
- `CoreEffects` `LayerBody.encode`: `effect_layer_body` softens the layer when frost is 0, or visits 32 lamps at every count (`gpu_ns`)
- `CoreEffects` `LiquidDynamicsEffect.encode`: `glass_drops` visits every level of drops where none covers the pixel (`gpu_ns`)
- `CoreEffects` `LightingEffect.encode`: halation replaces its separable convolution with a 2D kernel (`gpu_ns`)
- `CoreEffects` `OpticsEffect.encode`: `OpticsEffect` builds its PSF passes per frame in place of its cached resources (`gpu_ns`)
- `CoreEffects` `ColorGradeEffect.encode`: `ColorGradeEffect.draw` uploads its LUT per frame (`alloc_bytes`)
- `CoreEffects` `LayerBody.encode`, `foil` and `glitter`: `groove_light` splits light where no groove sends it to the eye, or `LayerFlakes.scatter` takes more levels (`gpu_ns`)
- `CoreEffects` `BlurEffect.prepareSource`: `prepareSource` reduces each pyramid level from level 0 (`wall_ns`)
- `CoreEffects` `SurfaceLumaSensor.measureLuminance`: `SurfaceLumaSensor.reduce` ignores bounded sampling (`wall_ns`)
- `CoreEffects` `PlatformImagePass.learnedTone`: `learnedTone` drops its `ToneLattice` cache (`alloc_count`)
- `CoreEffects` `LiquidParticles.encode`: `LiquidParticles.encode` adds density rounds per substep (`gpu_ns`)
- `Finishing` `FinishingEffect.encode`: `FinishingEffect.EdgeAntialias` stops scaling its search length by the sample budget (`gpu_ns`)
- `Finishing` `MediaEffect.encode`: `MediaEffect` reloads its glyph atlas per frame (`alloc_count`)
- `Finishing` `Relight.encode`: `imaging_relight` derives normals per lamp (`gpu_ns`)
- `Finishing` `CameraMotionBlur.encode`: `imaging_motion_blur_expose` looks at every moment where nothing moves (`gpu_ns`)
- `Finishing` `FinishingGuidedFilter.encode`: `FinishingEffect.GuidedFilter` runs at full resolution (`gpu_ns`)
- `Finishing` `FinishingDetail.encode`: `FinishingEffect.Detail` builds more pyramid levels than its gains read (`gpu_ns`)
- `Finishing` `FinishingDehaze.encode`: dark channel takes one wide window in place of doubling strides (`gpu_ns`)
- `Finishing` `FinishingContours.encode`: `FinishingEffect.StructureTensor` blurs with a 2D window in place of separable passes (`gpu_ns`)
- `Finishing` `FinishingHatching.encode`: `image_hatch` samples the tensor per layer (`gpu_ns`)
- `Finishing` `FinishingSpotInk.encode`: `spot_ink` evaluates all four plate screens past `count` (`gpu_ns`)
- `Finishing` `Painting.encode`: `imaging_paint_plan` runs its rounds at full size in place of a grid for each scale (`gpu_ns`)
- `Finishing` `Stipple.encode`: `imaging_stipple_plan` finds nearest dots twice a round (`gpu_ns`)
- `Finishing` `FinishingGainMap.encode`: `Gain_applied` drops its zero-weight skip, or interpolates weights per pixel (`gpu_ns`)
- `Finishing` `FinishingGainMap.encodeGain`: `encode_gain` computes gain per channel in the luminance variant (`gpu_ns`)
- `Finishing` `FinishingAntialiasing.encode`: `Edge_antialias` samples protection per search tap (`gpu_ns`)
- `Finishing` `FinishingEngraving.encode`: `Line_engraving` takes a multi-tap gradient in place of one central difference (`gpu_ns`)
- `Finishing` `ColorMatch.fit`: `ColorMatch.fit` ignores its count of samples (`gpu_ns`)
- `Materials` `MaterialEffect.encode`: `material` drops its threadgroup height tile (`gpu_ns`)
- `Backgrounds` `Ornament.encode`: `OrnamentDesign.rows` builds its rows again for each frame (`wall_ns`), or a background loops to its limit at every count (`gpu_ns`)
- `Materials` `ClearSky.encode`: `clear_sky` integrates scattering per pixel in place of its lookup table (`gpu_ns`)
- `Materials` `WorldTexture.encode`: `WorldTexture` samples every projection where weights are 0 (`gpu_ns`)
- `Pipeline` `Pipeline.passTimings`: one pass of a chart does more work while the others stay level (`pass_<label>_ns`), or `Renderer.run` splits timestamped passes into encoders (`gpu_ns`)
- `Pipeline` `Pipeline.compileCold`: shader helpers inline or unroll further (`wall_ns`, `pipeline_archive_bytes`), or a header instantiates kernels no host names (`library_bytes`)
- `Simulation` `SpatialCellIndex.encode`: `SpatialCellIndex` scans cells serially in place of hierarchical levels (`gpu_ns`)
- `Simulation` `FieldSimulation.fluid`: pressure dispatches over the full grid per half sweep (`gpu_ns`)
- `Simulation` `Waves.field`: a lower `stable_crossing` in `simulation_waves_plan` divides a step into more passes (`gpu_ns`)
- `Simulation` `FieldEffect.encode`: `noiseField` drops its half-resolution bake (`gpu_ns`)
- `Warping` `Warp.encode`: `Layer_strengths` reads a mask for a step that has none, or `drawn(effect_warp)` traces moments a still picture does not need (`gpu_ns`)
- `Warping` `Warp.Lattice.encode`: `warp_landed` solves every cell in place of those whose bounds hold the pixel (`gpu_ns`)
- `Warping` `Warp.Displacement.encode`: `Table_plane` reads the layer where the map holds a texture (`gpu_ns`)
- `Warping` `Warp.Motion.encode`: `Motion_reader` weighs four texels where all are trusted (`gpu_ns`)
- `Warping` `Warp.Brush.encode`: `StrokePlanes` lays the settled strokes again while the last one grows (`gpu_ns`)
- `Warping` `PixelSort.encode`: `imaging_sort_plan` ranks whole rows where a run has a limit (`gpu_ns`)
- `Warping` `Ripple.encode`: `drawn(effect_ripples)` visits ripples that have died away (`gpu_ns`)
- `Warping` `Emboss.encode`: `drawn(effect_emboss)` reads the layer where the strength is 0 (`gpu_ns`)
- `Simulation` `FieldImageEffect.signedDistance`: `imaging_distance_columns` stores wider sites or walks a column twice (`gpu_ns`)
- `Simulation` `ReactionDiffusion.encode`: `ReactionDiffusion` cache keys on time, reallocating its fields (`alloc_count`)
- `Simulation` `AlphaOutline.encode`: `AlphaOutline` measures the distance field beside the nearest sites (`gpu_ns`)
- `Simulation` `ParticleLayers.imageMorph`: prepared coverage sorts image points per frame (`gpu_ns`)
- `Simulation` `PlatformImagePass.imagePyramid`: `imagePyramid` reduces each level from level 0 (`gpu_ns`)
- `Simulation` `PlatformImagePass.bounceLight`: `bounceLight` drops its cached history (`alloc_count`)
- `Simulation` `WeatherLayer.precipitation`: `precipitation` evaluates more layers or scatter levels (`gpu_ns`)
- `Simulation` `WeatherLayer.cover`: `cover` computes slope cosines per pixel (`gpu_ns`)
- `Simulation` `FieldImageEffect.radiance`: `radiance` drops its occupancy tiles (`gpu_ns`)
- `Simulation` `PlatformImagePass.frameInputs`: `frameInputs` splits depth and motion into separate dispatches (`gpu_ns`)
- `Simulation` `CloudLayer.encode`: `CloudLayer` marches every output pixel at full resolution (`gpu_ns`)
- `Simulation` `CelebrationBurst.encode`: drag integrals move into the per-vertex shader (`gpu_ns`)
- `Simulation` `ParticleLayers.curlRibbons`: ribbons cache keys on time, reallocating samples (`alloc_count`)
- `Water` `OceanSurface.encode`: `simulation_ocean_spectrum` runs each frame in place of once for a sea (`gpu_ns`)
- `Simulation` `ParticleSystem.encode`: flocking scans all particles in place of `SpatialCellIndex` cells (`gpu_ns`)
- `Simulation` `CurveTubeScene.encode`: curve geometry turns non-opaque (`gpu_ns`)
- `Simulation` `GroundCover.encode`: `ground_cover` ignores its distance thinning (`gpu_ns`)
- `Simulation` `TrailAgents.encode`: `TrailAgents` cache keys on time, reallocating agents and fields (`alloc_count`)
- `Transitions` `PictureTransition.encode`: `PictureTransition` builds a pyramid for a picture that nothing shrinks or blurs (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `defocus`: `pyramid` builds the full mip chain in place of the levels of the footprint (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `motionMorph`: `effect_transition_morph` iterates its consistency check (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `depth`: `sighted` visits 64 depths at every setting (`gpu_ns`)
- `Transitions` `ShardTransition.encode`: `effect_shatter_tiles` lists every shard in every tile (`gpu_ns`)
- `Viewport` `ViewportDaylight.sunShadow`: `viewport_exposed` traces to the closest hit in place of any hit (`gpu_ns`)
- `Viewport` `ViewportDaylight.sunlightAndMap`: `sunlight` dispatches one pass per path sample (`gpu_ns`)
- `Viewport` `ViewportDaylight.skyExposure`: `skyExposure` traces its limit of 64 rays at every setting, or to the closest hit (`gpu_ns`)
- `Viewport` `Viewport.draftingLines`: `drafted` draws each pencil pass in its own render pass (`gpu_ns`)
- `Viewport` `Viewport.splats`: `splats` drops its threadgroup sort (`gpu_ns`)
- `Viewport` `Viewport.ambientOcclusion`: `viewport_occluded` marches its limit of 16 steps at every setting (`gpu_ns`)
- `Viewport` `Viewport.relief`: `viewport_relieved` samples the far ring densely (`gpu_ns`)
- `Viewport` `Viewport.contactShadow`: `viewport_shadowed` marches its limit of 32 steps at every setting (`gpu_ns`)
- `Viewport` `Viewport.hiddenPart`: `viewport_marked` searches the full outline square (`gpu_ns`)
- `Viewport` `Viewport.groundReflection`: `viewport_reflected` marches linearly in place of the depth pyramid (`gpu_ns`)
- `Viewport` `Viewport.marks`: `viewport_marked` evaluates every plane of its frame at each pixel (`gpu_ns`)
- `Viewport` `Viewport.planeGrid`: `viewport_marked` finds the ground again for each mark (`gpu_ns`)
- `Viewport` `Viewport.isolineBands`: `chart_scaled_colors` filters readings whose cells match its pixels (`gpu_ns`)
- `Viewport` `Viewport.capturedTones`: `viewport_toned` turns its view basis per pixel (`gpu_ns`)
- `Viewport` `Viewport.surfaceAngleMap`: `viewport_measured` derives normals from positions (`gpu_ns`)
- `Viewport` `Viewport.litTones`: `viewport_toned` evaluates highlights at 0 (`gpu_ns`)
- `Viewport` `Viewport.reflectionLines`: `Value_colors` averages every knot of its colors in place of those a pixel spans (`gpu_ns`)
- `Model` `ModelScene.encode`: a surface, a cut or a layer takes a draw or a pass for each body (`gpu_ns`, `instructions`)
- `Visualization` `SeriesLayer.passes`: a line draws every sample in place of its buckets, or each line takes a pass of its own (`gpu_ns`, `instructions`)
- `Visualization` `WaveformLayer.passes`: samples are reduced again for each of its three bars (`gpu_ns`)
- `Visualization` `FlowTrails.advance`: `advance` splits fade and trails into separate render passes (`gpu_ns`)
- `Visualization` `GlyphAtlas.buildAndRender`: `glyph_atlas` tests every outline curve per texel (`gpu_ns`)
- `Visualization` `BinLayer.passes`: `chart_bins_add` runs for each cell over all points (`gpu_ns`)
- `Visualization` `MarkLayer.passes`: a layer uploads its columns again for each frame (`instructions`)
- `Visualization` `BarLayer.treemap`: `chart_bars_fragment` works out a cushion for flat bars (`gpu_ns`)
- `Visualization` `GlyphVisualization.draw`: band indices sort curves per band (`instructions`)
- `Visualization` `PathVisualization.draw`: `StrokeMarks` turns private in place of memoryless (`gpu_ns`)
- `Visualization` `RadialGaugeEffect.encode`: `Gauge` loops over every tick per pixel (`gpu_ns`)
- `Visualization` `InterfaceEffect.encode`: merged controls evaluate a wider reach, a loupe magnifies the content under a lens another one hides, a drawn level visits a path's sides past the ones it has, or a front asks its wipe more than five times a pixel (`gpu_ns`)
- `Visualization` `SelectionAnts.encode`: `selection_ants_field` takes a multi-tap gradient (`gpu_ns`)
- `Vector` `VectorDrawing.init`: `VectorRows` copies an outline again for each shape that names it (`alloc_bytes`)
- `Vector` `Pass.vector`: `VectorScene.prepared` runs its counting passes again for a scene it holds, or a changed scene counts more than twice (`gpu_ns`)
- `Vector` `VectorDeposit.drawn`: `vector_deposit` evaluates the page or the grain more than once a pixel (`gpu_ns`)
- `Charts` `ScaledColors.encode`: `differences::between` searches on past a match no eye can tell apart (`gpu_ns`)
- `Visualization` `PictureLayer.passes`: `chart_scaled_colors` takes neighbor taps in place of the analytic corner (`gpu_ns`)
- `Visualization` `RasterVisualization.hillshade`: `viewport_measured` works the slope out for each lamp (`gpu_ns`)
- `Visualization` `PictureRing.appendAndDraw`: `PictureRing.appending` rewrites the ring per append (`gpu_ns`)
- `Visualization` `StreakLayer.passes`: `chart_flow_streaks` steps past its stated length, or its noise is drawn again for each frame (`gpu_ns`)
