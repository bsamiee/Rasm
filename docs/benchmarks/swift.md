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

`registerEffects` in `EffectCase.swift` measures a list of effects over shared pictures. A case holds an effect, its inputs and the answer it must give:

```swift
EffectCase(Blur(radius: 4), ["radius": "4"], answer: changes(detail: 0.08...0.3))
```

`registerMetalWorkload` in `Workload.swift` measures any other work. This `Workload` records one frame and states claims about its picture:

```swift
registerMetalWorkload("TrailAgents.encode", tags: ["agents": "4096"]) { resolution async throws(RenderingError) in
    let output = try resolution.output()
    let foods = try resolution.textures(on: output.device, scalarR16Texture)
    let session = ComputeEffectSession(device: output.device)
    let (trails, frame) = (TrailAgents(count: 4_096, seed: 17), EffectFrame(covering: output))
    return Workload(into: output) { step, graph throws(RenderingError) in
        try trails.encode(food: foods[cycling: step], destination: output, ink: SIMD4(0.95, 0.85, 0.3, 1), session: session, in: frame.at(Double(step) / 60), into: &graph)
    } answer: { _, picture in
        [picture.drawn(on: 5e-4...0.98)]
    }
}
```

- Suites take the names of the folders in `libs/swift/ui/Effects`, `libs/swift/ui/Viewport` and `libs/swift/graphics`
- Names read `<Type>.<member>`. `EffectCase` takes its name from the type of its effect, and the runner adds the `resolution` tag
- `tags` hold parameters under lowerCamelCase keys, with values free of spaces and `/`
- Cases state one size and one resolution, as every build runs the same one, and a second joins only where a change can move it alone

Frames:
- `step` counts the frames of a case from 0. Alternating inputs read `inputs[cycling: step]`, and simulations derive their time from it
- An `EffectCase` alternates between two times. Give an effect that evolves `at: .running`, which moves 1/60 s a frame, and one that stands still and hides its source an array of two effects
- Use `Workload(draw:answer:)` for state a frame hands to the next one, and `Workload(passes:answer:)` for a pass list `Renderer.submit` records
- Runs warm until successive medians of 8 GPU samples agree within 5% or 12 rounds pass
- Each measured step submits the next frame and stops measurement when the frame before it completes
- Queue events start a frame after the frame before it ends. A frame with no interval or one overlapping its predecessor fails the case
- `prepareOnGPU` runs setup passes (pyramids, lookup tables) once, outside measurement
- `FrameRing.Configuration.commandLimit` bounds the wait for the oldest submission. The ring retains its resources until GPU feedback arrives

Answers:
- After measurement, two consecutive frames are read, and each must give its answer
- Pictures of the two frames must differ unless the workload states `repeats: true`
- Use `maps` for an operation on stored color with a published formula, `grades` for one on linear sRGB and `equals` for one reading neighbors
- Use `changes` for an effect with no formula. It bounds light, detail, share of changed texels and red from left to right against the source
- Work out the range of a `changes` claim from the operation on the shared picture, and leave a factor of two on each side, as GPUs differ in filtering and rounding
- Outputs start as NaN, so a texel nothing writes fails every claim
- `Subject` picks the source: an opaque photograph, a cutout for effects reading alpha, a banded gradient, or stairs along a slope whose share of each texel is known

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
|  [06]   | Custom GPU metrics                                  | `gpu_ns`, `encode_ns`, `gpu_*`, `pass_<name>_ns`        | `timed`        |
|  [07]   | Cold compilation                                    | `pipeline_archive_bytes`, `library_bytes`               | `timed`        |

Metal suites report one frame in each metric:

| [INDEX] | [METRIC]                 | [QUANTITY]                                                                  |
| :-----: | :----------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `wall_ns`, `cpu_ns`      | Host time and process CPU time per frame while the queue holds the next one |
|  [02]   | `gpu_ns`                 | GPU time of the frame alone, without gaps between its commands              |
|  [03]   | `encode_ns`              | Host time the case takes to record the frame, absent for pass lists         |
|  [04]   | `gpu_bytes`              | Size of all allocations the frame uses                                      |
|  [05]   | `gpu_created_bytes`      | Size of allocations no earlier frame of the case used                       |
|  [06]   | `gpu_allocated_bytes`    | Device memory added since the frame before, 0 where it shrank               |
|  [07]   | `gpu_passes`             | Timed passes of `Pipeline.passTimings`                                      |
|  [08]   | `pass_<name>_ns`         | GPU time of one of those passes                                             |
|  [09]   | `pipeline_archive_bytes` | Archive of the kernel `Pipeline.compileUncached` compiles                   |
|  [10]   | `library_bytes`          | Shader libraries of `Effects`                                               |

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
- `Backgrounds` `Ornament.encode`: `OrnamentDesign.rows` builds its rows again for each frame (`encode_ns`)
- `Backgrounds` every scene: a background loops to its limit at every count of points, curtains, strands or ridges (`gpu_ns`)
- `Backgrounds` `NoiseField.encode`: `imaging_density_step` works out a bend, a vortex or a sun the field has none of (`gpu_ns`)
- `Camera` `Defocus.encode`: `imaging_defocus_plan` gathers its widest reach where the picture is sharp (`gpu_ns`)
- `Camera` `Diffraction.encode`: `Diffraction` draws its star again in place of the one its session keeps (`gpu_ns`)
- `Camera` `MotionBlur.encode`: `imaging_path_blur_plan` takes the reads of the longest path at every length (`gpu_ns`)
- `Camera` `CameraMotionBlur.encode`: `imaging_motion_blur_expose` looks at every moment where nothing moves (`gpu_ns`)
- `Camera` `Glare.encode`: `imaging_glare_plan` gathers its lobes from the whole picture in place of its smaller levels (`gpu_ns`)
- `Camera` `LensFlare.encode`: `flare_elements` works out an element past the end of its light (`gpu_ns`)
- `Camera` `LightShafts.encode`: `LightShafts` takes `imaging_shafts_sample_limit` samples at every budget (`gpu_ns`)
- `Charts` `ScaledColors.encode`: `differences::between` searches on past a match no eye can tell apart (`gpu_ns`)
- `Charts` `SeriesLayer.passes`: a line draws every sample in place of its buckets, or each line takes a pass of its own (`gpu_ns`, `instructions`)
- `Charts` `SeriesLayer.liveChalk`: `ChartSignal.append` writes more than the new samples, or each line takes a pass or a page of its own (`gpu_ns`, `instructions`)
- `Charts` `WaveformLayer.passes`: samples are reduced again for each of its three bars (`gpu_ns`)
- `Charts` `BinLayer.passes`: `chart_bins_add` runs for each cell over all points (`gpu_ns`)
- `Charts` `MarkLayer.passes`: a layer uploads its columns again for each frame (`instructions`)
- `Charts` `MarkLayer.zoom`: `chart_marks_drawing` draws marks that lie outside the page or have given way to their cells, in place of leaving them to `chart_marks_seen` (`gpu_ns`)
- `Charts` `BarLayer.treemap`: `chart_bars_fragment` works out a cushion for flat bars (`gpu_ns`)
- `Charts` `PictureLayer.passes`: `chart_scaled_colors` takes neighbor taps in place of the analytic corner (`gpu_ns`)
- `Charts` `PictureRing.appendAndDraw`: `PictureRing.appending` rewrites the ring per append (`gpu_ns`)
- `Charts` `StreakLayer.passes`: `chart_flow_streaks` steps past its stated length, or its noise is drawn again for each frame (`gpu_ns`)
- `Charts` `TrailLayer.passes`: `chart_flow_trails` walks a trail before its birth or past its tail (`gpu_ns`)
- `Charts` `RadialGauge.layers`: `chart_bars_fragment` works out a glow for bars that have none, or each tick takes a draw of its own (`gpu_ns`, `instructions`)
- `Color` `Grade.encode`: `imaging_color_run` works out steps the grade has none of (`gpu_ns`), or `Grade` lays its steps out again for each frame (`encode_ns`)
- `Color` `Grade.encode`, step `exposureOverField`: `fields_answered` walks the fields again for each step of the grade (`gpu_ns`)
- `Color` `Grade.encode`, step `quantized`: `Dither_parameters::threshold` works out every kind of threshold for the one it uses (`gpu_ns`)
- `Color` `GainMap.encode`: `effect_gain_decode` converts a picture that is in linear light already (`gpu_ns`)
- `Color` `GainMap.encodeGain`: `gain_encoded` weighs light where the map holds three channels (`gpu_ns`)
- `Color` `ColorMatch.fit`: `ColorMatch.fit` ignores its count of samples (`gpu_ns`)
- `Depth` `Relight.encode`: `imaging_relight` derives normals per lamp (`gpu_ns`)
- `Film` `WornFilm.encode`: a part of the wear the film has none of is still worked out at each pixel (`gpu_ns`), or its marks are placed again for each frame (`encode_ns`)
- `Film` `FilmPhotograph.encode`: `imaging_film_plan` develops the table of its stock again for each frame (`gpu_ns`)
- `Filters` `Blur.encode`: `imaging_blur_plan` reads the whole picture for a large radius in place of its smaller levels (`gpu_ns`)
- `Filters` `BackdropBlur.encode`: `ImageEffectChain` copies the picture once more before or after its effects (`gpu_ns`)
- `Filters` `GuidedFilter.encode`: `imaging_guided_filter_plan` averages at full size for a large radius (`gpu_ns`)
- `Filters` `LocalTone.encode`: `imaging_local_tone_plan` builds more levels than its details read, or finds the haze in one wide window in place of doubling steps (`gpu_ns`)
- `Filters` `Sharpen.encode`: `sharpened_detail` reads a neighbor more than once (`gpu_ns`)
- `Filters` `EdgeMatte.encode`: `edge_matted` reads a neighbor more than once (`gpu_ns`)
- `Filters` `Contours.encode`: `imaging_structure_plan` averages directions over a 2D window in place of two passes (`gpu_ns`)
- `Filters` `EdgeAntialias.encode`: `EdgeAntialias` stops scaling its search by the sample budget, or `antialiased` reads the protection at each step of it (`gpu_ns`)
- `Filters` `Debanding.encode`: `effect_deband` reads its ring where the center lies past the threshold already (`gpu_ns`)
- `Ground` `GroundWeather.encode`: a dry or snowed place walks a reflection it does not show (`gpu_ns`)
- `Ground` `GroundCover.plan`: `effect_ground_cover_blades` ignores its distance thinning (`gpu_ns`)
- `Interface` every mark: a loupe magnifies the content under a lens another one hides, a level visits sides past the ones its path has, a front asks its wipe more than five times a pixel, or an orb takes more than `effect_orb_steps` steps (`gpu_ns`)
- `Interface` `SurfaceLumaSensor.measureLuminance`: `SurfaceLumaSensor.reduce` ignores bounded sampling (`wall_ns`)
- `Layers` `LayerBody.encode`: `effect_layer_body` softens the layer when frost is 0, or visits 32 lamps at every count (`gpu_ns`)
- `Layers` `LayerBody.encode`, `foil` and `glitter`: `groove_light` splits light where no groove sends it to the eye, or `LayerFlakes.scatter` takes more levels (`gpu_ns`)
- `Layers` `LayerBody.encode`, `ants` and `joined`: `effect_layer_plan` measures an outline its regions already state (`gpu_ns`)
- `Layers` `LayerBody.encode`, `droplets`: `regions_joined` measures beads too far from the pixel to join it (`gpu_ns`)
- `Layers` `Caustics.encode`: a wave that lies still is summed with the ones that move (`gpu_ns`)
- `Layers` `IndirectLight.encode`: `effect_indirect_light_plan` traces every level where the reach needs one (`gpu_ns`)
- `Layers` `AlphaOutline.encode`: `AlphaOutline` measures the distance field beside the nearest sites (`gpu_ns`)
- `Layers` `RegionSheet.encode`: `effect_layer_sheet_plan` draws each group on its own in place of one draw for those that read the same pictures (`gpu_ns`)
- `Model` `ModelScene.encode`: a surface, a cut or a layer takes a draw or a pass for each body (`gpu_ns`, `instructions`)
- `Painting` `GlyphMosaic.encode`: `GlyphMosaic` loads its sheet of characters again for each frame (`gpu_created_bytes`)
- `Painting` `Kuwahara.encode`: `imaging_kuwahara_plan` gathers its widest brush where the picture is even (`gpu_ns`)
- `Painting` `HatchedLines.encode`: `hatched` finds the rows of a layer that lays no ink at the pixel (`gpu_ns`)
- `Painting` `Painting.encode`: `imaging_paint_plan` runs its rounds at full size in place of a grid for each scale (`gpu_ns`)
- `Painting` `Stipple.encode`: `imaging_stipple_plan` finds nearest dots twice a round (`gpu_ns`)
- `Particles` `ParticleLayers.imageMorph`: prepared coverage sorts image points per frame (`gpu_ns`)
- `Particles` `ParticleLayers.curlRibbons`: ribbons cache keys on time, reallocating samples (`alloc_count`)
- `Particles` `ParticleSystem.encode`: a flock heeds every particle in place of those in the cells around it, or a step runs over its whole room in place of the living (`gpu_ns`)
- `Particles` `BokehParticles`, `FluidDust`, `ScatteredShapes`: `effect_population_layer` visits cells that none of its elements reach (`gpu_ns`)
- `Particles` `TrailAgents.encode`: `TrailAgents` cache keys on time, reallocating agents and fields (`alloc_count`)
- `Particles` `FlowTrails.advance`: `advance` splits fade and trails into separate render passes (`gpu_ns`)
- `Pipeline` `Pipeline.passTimings`: one pass of a chart does more work while the others stay level (`pass_<name>_ns`), or `Renderer.run` splits timestamped passes into encoders (`gpu_ns`)
- `Pipeline` `Pipeline.compileUncached`: shader helpers inline or unroll further (`wall_ns`, `pipeline_archive_bytes`), or a header instantiates kernels no host names (`library_bytes`)
- `Print` `HatchedLines.encode`, by `relief`: `relief_shift` takes a gradient of many taps in place of one central difference (`gpu_ns`)
- `Print` `PrintedSheet.encode`: `imaging_print_plan` solves its tables of inks, films and thresholds again for each frame (`gpu_ns`)
- `Print` `HalftonePrint.encode`: `halftone_applied` separates the color again for each plate in place of once for four (`gpu_ns`)
- `Simulation` `FieldSimulation.fluid`: pressure dispatches over the full grid per half sweep (`gpu_ns`)
- `Simulation` `Waves.field`: a lower `stable_crossing` in `simulation_waves_plan` divides a step into more passes (`gpu_ns`)
- `Simulation` `Reaction.encode`: `simulation_reaction_advance` takes one step a pass in place of four (`gpu_ns`), or `Reaction` keys its state on time and allocates it again (`alloc_count`)
- `Simulation` `LiquidParticles.encode`: `LiquidParticles.encode` adds density rounds per substep (`gpu_ns`)
- `Simulation` `FieldImageEffect.encode`: `imaging_distance_columns` stores wider sites or walks a column twice, or `effect_indirect_light_plan` drops its map of empty tiles (`gpu_ns`)
- `Sky` `Sky.encode`: `effect_sky_plan` integrates scattered light per pixel in place of its tables (`gpu_ns`)
- `Sky` `Sky.encode`, by `clouds`: `effect_sky_plan` marches the clouds at the size of the picture in place of their `share` (`gpu_ns`)
- `Transitions` `PictureTransition.encode`: `PictureTransition` builds a pyramid for a picture that nothing shrinks or blurs (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `defocus`: `pyramid` builds the full mip chain in place of the levels of the footprint (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `motionMorph`: `effect_transition_morph` iterates its consistency check (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `depth`: `sighted` visits 64 depths at every setting (`gpu_ns`)
- `Transitions` `PictureTransition.encode`, preset `breakingPane`: `effect_shatter_tiles` lists every part in every tile (`gpu_ns`)
- `Vector` `VectorDrawing.init`: `VectorRows` copies an outline again for each shape that names it (`alloc_bytes`)
- `Vector` `Pass.vector`: `VectorScene.prepared` runs its counting passes again for a scene it holds, or a changed scene counts more than twice (`gpu_ns`)
- `Vector` `GlyphAtlas.buildAndRender`: `vector_multichannel_distance` visits every arc of an outline in place of the branches near its texel (`gpu_ns`)
- `Vector` `GlyphField.pass`: a letter visits every curve of its outline in place of those in its band (`gpu_ns`), or `GlyphField` writes its outlines again for each frame (`instructions`)
- `Vector` `VectorLine.pass`: each line takes a draw of its own (`gpu_ns`), or `VectorLine.points(along:)` flattens a curve again for each frame (`instructions`)
- `Vector` `VectorDeposit.drawn`: `vector_deposit` evaluates the page or the grain more than once a pixel (`gpu_ns`)
- `Video` `DisplayFace.encode`, `PlayedVideo.encode`: `imaging_video_plan` solves the signal of a clip that reaches its display without one (`gpu_ns`)
- `Video` `BlockGlitch.encode`: `Glitch::place` visits blocks where nothing breaks, or drags them where no picture of motion is given (`gpu_ns`)
- `Video` `Datamosh.encode`: `imaging_codec_smoothing` takes the shown picture and the clean one in passes of their own (`gpu_ns`)
- `Video` `SavedPicture.encode`: `SavedPicture` takes its textures from outside the graph, new for each frame (`gpu_created_bytes`)
- `Viewport` `SurfacePicture.exposed`: `viewport_exposed` traces to the closest hit in place of any hit (`gpu_ns`)
- `Viewport` `SurfacePicture.exposed`: `SurfaceExposure.round` spends a pass for each sun (`gpu_ns`)
- `Viewport` `Viewport.draftingLines`: `ModelInk` samples each line at more than one place per point of its length (`gpu_ns`)
- `Viewport` `Viewport.splats`: `effect_splat_sprites` works out the harmonics of splats the box leaves out (`gpu_ns`)
- `Viewport` `SurfacePicture.occluded`: `viewport_occluded` marches its limit of 16 steps at every setting (`gpu_ns`)
- `Viewport` `SurfacePicture.relieved`: `viewport_relieved` samples the far ring densely (`gpu_ns`)
- `Viewport` `SurfacePicture.shadowed`: `viewport_shadowed` marches its limit of 32 steps at every setting (`gpu_ns`)
- `Viewport` `SurfacePicture.hiddenPart`: `viewport_marked` searches the full outline square (`gpu_ns`)
- `Viewport` `SurfacePicture.mirrored`: `viewport_reflected` marches linearly in place of the depth pyramid (`gpu_ns`)
- `Viewport` `SurfacePicture.inked`: `viewport_marked` evaluates every plane of its frame at each pixel (`gpu_ns`)
- `Viewport` `SurfacePicture.inked`: `viewport_marked` finds the ground again for each mark (`gpu_ns`)
- `Viewport` `SurfacePicture.contoured`: `chart_scaled_colors` filters readings whose cells match its pixels (`gpu_ns`)
- `Viewport` `SurfacePicture.toned`: `viewport_toned` turns its view basis per pixel (`gpu_ns`)
- `Viewport` `SurfacePicture.measured`: `viewport_measured` derives normals from positions (`gpu_ns`)
- `Viewport` `SurfacePicture.toned`: `viewport_toned` evaluates highlights at 0 (`gpu_ns`)
- `Viewport` `SurfacePicture.measured`: `Value_colors` averages every knot of its colors in place of those a pixel spans (`gpu_ns`)
- `Viewport` `SurfaceTerrain.surface`: `viewport_measured` works the slope out for each lamp (`gpu_ns`)
- `Viewport` `SurfacePicture.textured`: `viewport_textured` samples planes whose weight is 0, or the levels of a kept picture are made again (`gpu_ns`)
- `Viewport` `CurveTubeScene.encode`: curve geometry turns non-opaque (`gpu_ns`)
- `Viewport` `ComputeEffectSession.pyramid`: `ImagePyramid.passes` reduces each level from level 0 (`gpu_ns`)
- `Viewport` `SurfacePicture.bounced`: `bounced` gathers in a new stream for each frame (`alloc_count`)
- `Viewport` `Frame_history.plan`: `reconstruction_history_plan` splits depth and motion into separate dispatches (`gpu_ns`)
- `Warping` `Warp.encode`: `Effect_mask` reads a picture for a warp that has none, or `drawn(effect_warp)` traces moments a still picture does not need (`gpu_ns`)
- `Warping` `Warp.Lattice.encode`: `warp_landed` solves every cell in place of those whose bounds hold the pixel (`gpu_ns`)
- `Warping` `Warp.Displacement.encode`: `Table_plane` reads the layer where the map holds a texture (`gpu_ns`)
- `Warping` `Warp.Motion.encode`: `Motion_reader` weighs four texels where all are trusted (`gpu_ns`)
- `Warping` `Warp.Brush.encode`: `StrokePlanes` lays the settled strokes again while the last one grows (`gpu_ns`)
- `Warping` `PixelSort.encode`: `imaging_sort_plan` ranks whole rows where a run has a limit (`gpu_ns`)
- `Warping` `Ripple.encode`: `drawn(effect_ripples)` visits ripples that have died away (`gpu_ns`)
- `Warping` `Emboss.encode`: `drawn(effect_emboss)` reads the layer where the strength is 0 (`gpu_ns`)
- `Warping` `DrivenEffect.encode`: `fields_answered` walks the fields of a control at each read of the layer in place of once a pixel (`gpu_ns`)
- `Water` `Precipitation.encode`: `effect_precipitation_drawn` visits every sheet at each pixel in place of the cells a ray meets (`gpu_ns`)
- `Water` `PaneDrops.encode`: a drop searches every other in place of its neighboring cells (`gpu_ns`), or the pane draws its picture in each step (`gpu_ns`)
- `Water` `OceanSurface.encode`: `simulation_ocean_spectrum` runs each frame in place of once for a sea (`gpu_ns`)
