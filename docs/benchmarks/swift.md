# [SWIFT_BENCHMARKS]

Swift suites under `tests/benchmarks/swift/` run `ordo-one/benchmark` through `BenchmarkSupport`. Use `docs/benchmarks/gate.md` for configurations and metric names, and `docs/Swift.md` for manifests.

## [01]-[PACKAGES]

`ordo-one/malloc-interposer` counts allocations in the `counted` phase. Stack capture runs separately because it adds work and allocations per sample.

## [02]-[LAYOUT]

```text
tests/benchmarks/swift/
├── Benchmarks/<Suite>/          # Suites that run without a Metal host
├── Benchmarks/MetalBenchmarks/  # Workloads on a Metal 4 device, one file per kind of picture
└── Support/                     # Benchmark cases, phases, and units
```

- `nx build <Suite>` builds one executable with the Release flags used by `nx bench <Suite>`. Use `nx check swift-benchmarks` for the full package
- `InterfaceBenchmarks` draws a graph on Canvas. Its grid needs the shader library even when the suite runs without a window
- The manifest maps trait `AllocationCounting` to the dependency's `MallocInterposer` trait and leaves out `.defaults`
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
- Work with a clock of its own hands its readings to `timedBy`. They replace `wall_ns` and `cpu_ns` over 240 calls, so both builds see the same frames
- Timed runs refuse a Mac in Low Power Mode or above its nominal thermal state

## [04]-[METAL]

`Workload` states what one family of effects alone knows. `Stage` makes the pictures every family draws over, and `Frames` owns the queue, the warm-up, the clock and the answer. An effect and the choice it stands for make a row:

```swift
Self(Blur(radius: 64), "64-points").shows(detail: 0.0007...0.004)
```

Work that is no single effect prepares what it needs once and returns what it records in each frame:

```swift
Self("GlyphAtlas", "32-outlines") { stage in
    let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: stage.device)
    return { _, graph throws(RenderingError) in try graph.encode([built.pass, .copy(from: built.atlas.texture, to: stage.output)]) }
}.with { atlas in atlas.size = SIMD2(512, 256) }.shows(light: 0.05...2, detail: 0.01...1, changed: 0.8...1)
```

- Names read `<Type>/<choice>/<size>-pixels`, the type coming from the effect
- Rows differ by a branch, a kernel or a loop count of the shader. A second size of one loop is the same row, and so is a chain of effects each measured alone
- `Workload.passes` takes work that waits for the GPU before it knows its passes (`VectorScene`, `HandDrawing`)
- `costs` is `timed` alone by default. Add `instructions` or `counted` to the rows whose named change is on the host, as every row records its frame through the same calls
- Calls that return to the host (`VectorDrawing`, `SurfaceLumaSensor`, `PipelineLibrary`) are plain `BenchmarkCase` values in `HostCalls.swift`

Frames:
- `gpu_ns` is the time from the start to the end of the GPU work of a frame, less the gaps between its commands. The display and other apps move the wall clock and leave it alone
- Queue events start a frame after the one before it has ended, and one frame always waits, which keeps the GPU at its clock
- Frames run until the medians of two windows of 8 agree within 5%. A case that never settles fails, as in C++
- `gpu_peak_bytes` is the most device memory the frames held at once beyond the pictures the workload was given, and `gpu_allocated_bytes` what the device holds more than when they settled
- A slower `gpu_ns` finds its pass in the C++ case of the same plan, which reports `pass_<kernel>_ns`
- `step` counts the frames from 0, moves time by 1/60 s and alternates between two photographs

Answers:
- After measurement the output is filled with NaN and one more frame drawn, so a texel nothing writes, or a picture kept from an earlier frame, fails
- `shows` states three ranges against the photograph: its light, its detail (mean step between neighbors) and the share of texels changed
- Work the ranges out from the published curve or the geometry on that photograph, never from a reading. Formulas per texel belong to the test suites
- `Subject` picks the photograph, a cutout for effects reading alpha, or a banded ramp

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
|  [06]   | Readings of a Metal frame                           | `gpu_ns`, `gpu_peak_bytes`, `gpu_allocated_bytes`       | `timed`        |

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
- `Filters` `Blur`: `imaging_blur_plan` reads the whole picture for a large radius in place of its smaller levels, or `lens` stops gathering from a smaller picture (`gpu_ns`)
- `Filters` `ImageEffectChain`: the picture is copied once more before, between or after its effects (`gpu_ns`, `gpu_peak_bytes`)
- `Filters` `Sharpen`, `EdgeMatte`: a neighbor is read more than once (`gpu_ns`)
- `Filters` `GuidedFilter`: `imaging_guided_filter_plan` averages at full size for a large radius (`gpu_ns`)
- `Filters` `LocalTone`: `imaging_local_tone_plan` builds more levels than its details read, or finds the haze in one wide window in place of doubling steps (`gpu_ns`)
- `Filters` `Debanding`: the ring is read where the center lies past the threshold already (`gpu_ns`)
- `Filters` `EdgeAntialias`: the search stops scaling by the sample budget, or `protected` reads its picture at each step of it (`gpu_ns`)
- `Camera` `Defocus`: `imaging_defocus_plan` gathers its widest reach where the picture is sharp (`gpu_ns`)
- `Camera` `Diffraction`: the star is drawn again in place of the one its session keeps (`gpu_ns`)
- `Camera` `MotionBlur`: `imaging_path_blur_plan` takes the reads of the longest path at every length, or weighs a spectrum for white light (`gpu_ns`)
- `Camera` `CameraMotionBlur`: `imaging_motion_blur_expose` looks at every moment where nothing moves (`gpu_ns`)
- `Camera` `Glare`: `imaging_glare_plan` gathers its lobes from the whole picture in place of its smaller levels (`gpu_ns`)
- `Camera` `LensFlare`: `flare_elements` works out an element past the end of its light (`gpu_ns`)
- `Camera` `LightShafts`: `imaging_shafts_sample_limit` samples are taken at every budget (`gpu_ns`)
- `Camera` `Relight`: `imaging_relight` derives normals per lamp (`gpu_ns`)
- `Color` `Grade`: `imaging_color_run` works out steps the grade has none of (`gpu_ns`), or the steps are laid out again for each frame (`instructions` of `exposure`)
- `Color` `Grade`, `exposure-by-field`: `fields_answered` walks the fields again for each step of the grade (`gpu_ns`)
- `Color` `Grade`, `bayer`, `blue-noise` and `white-noise`: `imaging_dither_thresholds::threshold` works out every kind of threshold for the one it uses (`gpu_ns`)
- `Color` `GainMap`: `show` converts a picture that is in linear light already, or `measure-rgb` weighs light where the map holds three channels (`gpu_ns`)
- `Color` `ColorMatch`: the fit ignores its count of samples (`gpu_ns`)
- `Film` `WornFilm`: a part of the wear the film has none of is still worked out at each pixel (`gpu_ns`), or its marks are placed again for each frame (`instructions` of `marks`)
- `Film` `FilmPhotograph`: `imaging_film_plan` develops the table of its stock again for each frame (`gpu_ns`)
- `Film` `DisplayFace`, `PlayedVideo`: `imaging_video_plan` solves the signal of a clip that reaches its display without one (`gpu_ns`)
- `Film` `BlockGlitch`: `Glitch::place` visits blocks where nothing breaks, or drags them where no picture of motion is given (`gpu_ns`)
- `Film` `Datamosh`: `imaging_codec_smoothing` takes the shown picture and the clean one in passes of their own (`gpu_ns`)
- `Film` `SavedPicture`: its textures come from outside the graph, new for each frame (`gpu_peak_bytes`)
- `Painting` `Mosaic`: rows are found by form where they run even (`gpu_ns`)
- `Painting` `GlyphMosaic`: its sheet of characters is loaded again for each frame (`gpu_peak_bytes`)
- `Painting` `Kuwahara`: `imaging_kuwahara_plan` gathers its widest brush where the picture is even (`gpu_ns`)
- `Painting` `Contours`: `imaging_structure_plan` averages directions over a 2D window in place of two passes (`gpu_ns`)
- `Painting` `HatchedLines`: `hatched` finds the rows of a layer that lays no ink at the pixel, or `relief_shift` takes a gradient of many taps in place of one central difference (`gpu_ns`)
- `Painting` `Painting`: `imaging_paint_plan` runs its rounds at full size in place of a grid for each scale (`gpu_ns`)
- `Painting` `Stipple`: `imaging_stipple_plan` finds nearest dots twice a round (`gpu_ns`)
- `Painting` `PrintedSheet`: `imaging_print_plan` solves its tables of inks, films and thresholds again for each frame, or a second copy scans the sheet again (`gpu_ns`)
- `Painting` `HalftonePrint`: `halftone_applied` separates the color again for each plate in place of once for four (`gpu_ns`)
- `Warping` `Warp`: `Effect_mask` reads a picture for a warp that has none, or traces moments a still picture does not need (`gpu_ns`)
- `Warping` `Lattice`: `warp_landed` solves every cell in place of those whose bounds hold the pixel (`gpu_ns`)
- `Warping` `Displacement`: `Table_plane` reads the layer where the map holds a texture (`gpu_ns`)
- `Warping` `Motion`: `Motion_reader` weighs four texels where all are trusted (`gpu_ns`)
- `Warping` `Brush`: `StrokePlanes` lays the settled strokes again while the last one grows (`gpu_ns`)
- `Warping` `ImageWarp`: each of its planes walks the maps by itself (`gpu_ns`)
- `Warping` `PixelSort`: `imaging_sort_plan` ranks whole rows where a run has a limit (`gpu_ns`)
- `Warping` `Ripple`: `drawn(effect_ripples)` visits ripples that have died away (`gpu_ns`)
- `Warping` `Emboss`: `drawn(effect_emboss)` reads the layer where the strength is 0 (`gpu_ns`)
- `Warping` `DrivenEffect`: `fields_answered` walks the fields of a control at each read of the layer in place of once a pixel (`gpu_ns`)
- `Transitions` `PictureTransition`: `effect_transition_plan` works out a wipe, a wave or a scatter its look has none of, or builds a pyramid for a picture that nothing shrinks or blurs (`gpu_ns`)
- `Transitions` `PictureTransition`, `defocus`: `pyramid` builds the full mip chain in place of the levels of the footprint (`gpu_ns`)
- `Transitions` `PictureTransition`, `morph-by-motion`: `carried_along` reads the motion of a picture that nothing carries (`gpu_ns`)
- `Transitions` `PictureTransition`, `depth`: `sighted` visits 64 depths at every setting (`gpu_ns`)
- `Transitions` `PictureTransition`, `16-cracks`, `blast` and `crazed-pane`: `effect_shatter_tiles` lists every part in every tile (`gpu_ns`)
- `Transitions` `PictureParticles`: `sorting` leaves its pieces to be sorted again in each frame (`gpu_ns`)
- `Layers` `LayerBody`: `effect_layer_body` softens the layer when frost is 0, or visits 32 lamps at every count (`gpu_ns`)
- `Layers` `LayerBody`, `foil` and `glitter`: `groove_light` splits light where no groove sends it to the eye, or `LayerFlakes.scatter` takes more levels (`gpu_ns`)
- `Layers` `LayerBody`, `ants` and `joined`: `effect_layer_plan` measures an outline its regions already state (`gpu_ns`)
- `Layers` `LayerBody`, `beaded`: `beaded` visits cells whose drops do not reach the pixel (`gpu_ns`)
- `Layers` `LayerBody`, `160-beads`: `regions_joined` measures beads too far from the pixel to join it (`gpu_ns`)
- `Layers` `IndirectLight`: `effect_indirect_light_plan` traces every level where the reach needs one, or drops its map of empty tiles (`gpu_ns`)
- `Layers` `AlphaOutline`: `imaging_distance_plan` stores wider sites or walks a column twice (`gpu_ns`)
- `Layers` `RegionSheet`: `effect_layer_sheet_plan` draws each group on its own in place of one draw for those that read the same pictures (`gpu_ns`, `instructions`)
- `Backgrounds` every scene: a background loops to its limit at every count of points, curtains, strands or ridges (`gpu_ns`)
- `Backgrounds` `Ornament`: `Ornament.Pattern.rows` builds its rows again for each frame (`instructions` of `fine-stars`)
- `Backgrounds` `NoiseField`: `imaging_density_step` works out a bend, a vortex or a sun the field has none of (`gpu_ns`)
- `Interface` every mark: a loupe magnifies the content under a lens another one hides, a level visits sides past the ones its path has, a front asks its wipe more than five times a pixel, or an orb takes more than `effect_orb_steps` steps (`gpu_ns`)
- `Sky` `Sky`: `effect_sky_plan` integrates scattered light per pixel in place of its tables, or marches the clouds at the size of the picture in place of their `share` (`gpu_ns`)
- `Water` `Precipitation`: `effect_precipitation_drawn` visits every sheet at each pixel in place of the cells a ray meets (`gpu_ns`)
- `Water` `PaneDrops`: a drop searches every other in place of its neighboring cells, or the pane draws its picture in each step (`gpu_ns`)
- `Water` `Caustics`: a wave that lies still is summed with the ones that move (`gpu_ns`)
- `Water` `OceanSurface`: `simulation_ocean_spectrum` runs each frame in place of once for a sea (`gpu_ns`)
- `Water` `LiquidParticles`: density rounds are added per substep (`gpu_ns`)
- `Ground` `GroundWeather`: a dry or snowed place walks a reflection it does not show (`gpu_ns`)
- `Ground` `GroundCover`: `effect_ground_cover_blades` ignores its distance thinning (`gpu_ns`)
- `Simulation` `Fluid`: `refinement` is taken for the velocity as well, which solves the pressure on the cells of the smoke (`gpu_ns`)
- `Simulation` `Waves`: a lower `stable_crossing` in `simulation_waves_plan` divides a step into more passes (`gpu_ns`)
- `Simulation` `Reaction`: `simulation_reaction_advance` takes one step a pass in place of four (`gpu_ns`), or `Reaction` keys its state on time and allocates it again (`alloc_count`)
- `Particles` `ParticleSystem`: a flock heeds every particle in place of those in the cells around it, or a step runs over its whole room in place of the living (`gpu_ns`)
- `Particles` `Population`: `effect_population_layer` visits cells that none of its elements reach (`gpu_ns`)
- `Particles` `Ribbons`: `evolve` keys ribbons by their time and allocates their stations again (`alloc_count`)
- `Particles` `TrailAgents`: cache keys on time reallocate agents and fields (`alloc_count`)
- `Charts` `SeriesLayer`: a line draws every sample in place of its buckets, or each line takes a pass of its own (`gpu_ns`, `instructions`)
- `Charts` `SeriesLayer`, `40-lines-in-chalk-1-live`: `ChartSignal.append` writes more than the new samples, or each line takes a page of its own (`gpu_ns`, `instructions`)
- `Charts` `WaveformLayer`: samples are reduced again for each of its three bars (`gpu_ns`)
- `Charts` `MarkLayer`: a layer uploads its columns again for each frame (`instructions` of `16384-marks`), or `chart_marks_plan` draws marks that lie outside the page or have given way to their cells (`gpu_ns`)
- `Charts` `MarkLayer`, `131072-points`: `chart_bins_add` runs for each cell over all points (`gpu_ns`)
- `Charts` `BarLayer`: `chart_bars_fragment` works out a glow for bars that have none (`gpu_ns`)
- `Charts` `RadialGauge`: `chart_bars_fragment` works out a cushion for flat bars, or each tick takes a draw of its own (`gpu_ns`, `instructions`)
- `Charts` `PictureLayer`: `chart_scaled_colors` takes neighbor taps in place of the analytic corner (`gpu_ns`)
- `Charts` `PictureRing`: `PictureRing.appending` rewrites the ring per append (`gpu_ns`)
- `Charts` `TrailLayer`: `chart_flow_trails` walks a trail before its birth or past its tail (`gpu_ns`)
- `Charts` `StreakLayer`: `chart_flow_streaks` steps past its stated length, or its noise is drawn again for each frame (`gpu_ns`)
- `Charts` `ScaledColors`: `graphics::imaging::between` searches on past a match no eye can tell apart (`gpu_ns`)
- `Vector` `VectorScene`: `VectorScene.prepared` runs its counting passes again for a scene it holds, or a changed scene counts more than twice (`instructions`)
- `Vector` `GlyphAtlas`: `vector_multichannel_distance` visits every arc of an outline in place of the branches near its texel (`gpu_ns`)
- `Vector` `GlyphField`: a letter visits every curve of its outline in place of those in its band (`gpu_ns`), or `GlyphField` writes its outlines again for each frame (`instructions`)
- `Vector` `VectorLine`: each line takes a draw of its own (`gpu_ns`), or a curve is flattened again for each frame (`instructions`)
- `Vector` `VectorDeposit`: `vector_deposit` evaluates the page or the grain more than once a pixel (`gpu_ns`)
- `Vector` `HandDrawing`: rows are solved at full size, or a drawing goes to the GPU once for each layer (`gpu_ns`, `instructions`)
- `Vector` `VectorDrawing`: `VectorRows` copies an outline again for each shape that names it (`alloc_bytes`)
- `Surfaces` `ViewportMesh`: a cap or a layer takes a pass for each part (`gpu_ns`), or a swept tube draws triangles its poles close to a line (`gpu_ns`)
- `Surfaces` `ViewportLines`: `ViewportLines.drafted` states room for lines outside the picture (`gpu_peak_bytes`), or samples a line at more than one place per point of its length (`gpu_ns`)
- `Surfaces` `ViewportSplats`: `effect_splat_sprites` works out the harmonics of splats the box leaves out (`gpu_ns`)
- `Surfaces` `ViewportAcceleration`: `viewport_exposed` traces to the closest hit in place of any hit, or a pass is spent for each sun (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `occluded` and `shadowed`: the march takes its limit of steps at every setting (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `bounced`: light is gathered in a new stream for each frame (`alloc_count`)
- `Surfaces` `ViewportSurfaces`, `relieved`: `viewport_relieved` samples the far ring densely (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `outlined`: `viewport_marked` searches the full outline square (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `mirrored`: `viewport_reflected` marches linearly in place of the depth pyramid (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `hatched`, `dotted` and `ruled`: `viewport_marked` evaluates every plane of its frame, or finds the ground again, for each mark (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `toned`: `viewport_toned` turns its view basis per pixel, or evaluates highlights at 0 (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `measured`: `viewport_measured` derives normals from positions, or `Value_colors` averages every knot of its colors in place of those a pixel spans (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `textured`: `viewport_textured` samples planes whose weight is 0, or the levels of a kept picture are made again (`gpu_ns`)
- `Surfaces` `ColorScale`: `chart_scaled_colors` filters readings whose cells match its pixels (`gpu_ns`)
- `Surfaces` `ViewportSurfaces`, `hill-shaded`: `viewport_measured` works the slope out for each lamp (`gpu_ns`)
- `Surfaces` `Renderer`: passes with timestamps between them are split into encoders of their own (`gpu_ns`)
- In `Surfaces` and `ComputeEffectSession`, `MipPyramid.passes` reduces each level from level 0 (`gpu_ns`)
- `Surfaces` `reconstruction_frame_history`: `reconstruction_history_plan` splits depth and motion into separate dispatches (`gpu_ns`)
- `HostCalls` `SurfaceLumaSensor`: `SurfaceLumaSensor.reduce` ignores bounded sampling (`wall_ns`)
- `HostCalls` `PipelineLibrary`: shader helpers inline or unroll further, so a first frame waits longer for its pipeline (`wall_ns`)
