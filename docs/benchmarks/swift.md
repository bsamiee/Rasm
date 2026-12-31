# [SWIFT_BENCHMARKS]

Swift suites in `tests/benchmarks/swift/` use `ordo-one/benchmark` through `BenchmarkSupport`. See [comparisons](gate.md) for shared statistics and [Swift](../Swift.md#03-manifests) for manifest settings.

## [01]-[PACKAGES]

`BenchmarkPlugin` generates an entry point for each of the 6 executables. Keep the shared `BenchmarkSupport` target and `BenchmarkSupportTests` free of that plugin. All 8 targets inherit `defaultSwiftSettings` through `.defaults` and set the C2y importer flags on the target. Apply `UntypedThrows` to support and the executables.

For `counted`, the `AllocationCounting` trait enables `MallocInterposer` on the benchmark dependency. Omit its default traits to keep the interposer out of ordinary timing. Counted builds use `.build-AllocationCounting`. `nx upgrade` resolves every trait into `Package.resolved`.

## [02]-[LAYOUT]

```text
tests/benchmarks/swift/
├── Benchmarks/<Suite>/          # Suites that run without a Metal host
├── Benchmarks/MetalBenchmarks/  # Workloads on a Metal 4 device, one file per kind of picture
├── Support/                     # Benchmark cases, phases and units
└── Tests/BenchmarkSupportTests/  # Registration, measurement selection, answers and cleanup
```

- `nx test swift-benchmarks` runs `BenchmarkSupportTests` without starting a measurement phase or requiring a host
- `nx check swift-benchmarks` compiles every executable and the support tests. `nx build <Suite>` takes the Release flags of `nx bench <Suite>`
- Only `MetalBenchmarks` needs a Metal host. `InterfaceBenchmarks` still needs the Canvas grid’s shader resource for offscreen drawing
- `DataBenchmarks` copies `Fixtures/session.jsonl` into its bundle and excludes `Fixtures/record-session.sh`
- Supply recordings, accounts, windows and input sequences as fixtures. Keep private hosted Materials artifacts out of benchmarks

## [03]-[CASES]

`Lookup.nearest` queries the spatial index for each point. After measurement, `nearestByScan` supplies reference distances.

```swift
BenchmarkCase(
    "find-nearest", "scattered", 100_000, "rectangles", moves: [.instructions, .timed],
    input: { Lookup(rectangles: $0) }, run: .synchronous(\.nearest)
) { lookup, found in
    found.elementsEqual(lookup.nearestByScan) { nearest, wanted in abs(nearest - wanted) < 1e-9 }
}.register()
```

- Name cases `<operation>/<regime>/<size>-<unit>`. Exports replace `/` with `_`
- Select the costs a change can affect in `moves`. Use `.synchronous` for pure work and `.asynchronous` for overlapping work or submission
- Use `.onMainActor` for offscreen UI work so the runner isolates the measured closure itself. Setup and comparison may suspend
- Reuse one fixture throughout a series. Rotate or reset state so each operation does equivalent work
- Release partial acquisitions in setup. A setup failure can bypass teardown
- After success run one extra untimed operation. Compare its result to a formula, a plain search or recorded bytes at that sequence position
- After a failed warm-up or sample skip further operations, readings and comparison
- `register(measuring:teardown:)` takes the fixture once and shields cleanup from cancellation. Preserve the first failure alongside cleanup errors

### [03.1]-[MEASUREMENT]

`Measurement.current` reads `BENCHMARK_MODE` once per process. Omitting it selects `timed`. An unknown mode fails. Only timing reads thermal state and Low Power Mode. A state above nominal or Low Power Mode emits one `refused: <reason>` line per cause and returns `nil`. Data consults that selection before reading its recording. Refusal skips registration, setup, warm-up, samples, the answer and teardown.

- Nx reports `Refused` before interpreting the exit status. Missing measurements are a separate failure
- For an accepted mode outside a case’s `moves`, `configuration.skip` omits the case
- After 3 warm-up iterations, take up to 10,000 samples in 100 ms for `instructions` or `counted`, or in 1 second for `timed`
- Custom `timedBy` readings replace `wall_ns` and `cpu_ns` only in `timed`. Stop at 240 iterations or 10 seconds, whichever comes first
- Preserve the regime, size, input sequence, work and metrics across revisions. A new case establishes a baseline
- Histogram exports preserve frequencies and lose frame order. Compare distributions and keep ordering assertions in the fixtures

## [04]-[METAL]

`Workload` pairs an operation with the choice a case measures. `Stage` supplies the pictures and `Frames` owns the queue, warm-up and measurements.

```swift
Self(Blur(radius: 64), "64-points").shows(detail: 0.0007...0.004)
```

Prepare resources once and return a closure recording each frame. This atlas holds 32 outlines in 4 rows of 8 tiles.

```swift
Self(GlyphAtlas.self, "32-outlines") { stage in
    let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: stage.device)
    return { _, graph throws(RenderingError) in try graph.encode([built.pass, .copy(from: built.atlas.texture, to: stage.output)]) }
}.shows(size: SIMD2(512, 256), light: 0.05...2, detail: 0.01...1, changed: 0.8...1)
```

- Name cases `<Type>/<choice>/<size>-pixels`. Use the effect’s type or supply a metatype
- Vary a shader branch, kernel or loop count. Changing size alone or chaining individually measured effects repeats a case
- Use `Self(passes: VectorScene.self, choice) { … }` for frames that supply passes directly
- Default to timing. Add `.shows(moving: [.timed, .instructions])` or `[.timed, .counted]` for choices that also affect host work
- `HostCalls.swift` registers `VectorDrawing`, `SurfaceLumaSensor` and `PipelineLibrary` directly as `BenchmarkCase` values

### [04.1]-[SUBMISSIONS]

Prepare pictures, sessions, geometry and maps once. Record public passes with `EffectLibrary.bundle` and preserve each nested pass’s source. Measure fresh pipeline specialization separately from repeated lookup or frame recording. Match the device, archives, format, extent, input and output. Disable capture, validation and the HUD during timing.

- `Stage.Subject` selects a photograph, an alpha cutout or a banded ramp. The default destination is 1,920 × 1,080 in half precision
- Start `step` at 0. Alternate cool and warm pictures and advance time by 1/60 second per accepted submission
- Queue events order frames. Submit one successor before waiting for the previous frame
- Retain each accepted ticket until completion. On cancellation or failure drain outstanding tickets under cancellation shielding
- `gpu_ns` counts overlapping GPU work once and excludes idle gaps. Reject nonfinite intervals, overlap between frames and nonpositive durations
- Compare upper medians of consecutive groups of 8 completed frames. Warm-up must settle within 5% in at most 64 retries
- Sample `device.currentAllocatedSize` at completion. Clamp negative differences to zero for both byte metrics
- `gpu_peak_bytes` tracks the largest sampled increase since setup, including warm-up. Peaks between completions can go unseen
- `gpu_allocated_bytes` measures the increase over the settled sample with one successor in flight. Use `counted` for host allocations
- To isolate an increase in `gpu_ns`, read `pass_<kernel>_ns` in the C++ case for the same plan

### [04.2]-[PICTURES]

After the extra operation, finish the pending frame. Fill the output with NaNs, save the photograph for the next step, then submit and await that frame. Read both pictures outside measurement. Require matching nonempty dimensions and finite RGBA across the whole output, including the last row and column.

- `shows` bounds relative light, relative detail and the share of changed pixels. Reference light and detail must be finite and nonzero
- Compare RGB means for light and mean absolute horizontal and vertical RGB differences for detail
- Count a pixel as changed when any component differs by more than 1/255
- Derive ranges from the published curve or the geometry on that photograph. Keep per-texel formulas in the test suites

## [05]-[RUNS]

`nx bench <Suite>` compares the working tree with the merge base of `HEAD` and `defaultBase`. Select another ref with `--base=<ref>`. Keep filtered options after `--` as described in [the comparison guide](gate.md). Each round runs `instructions`, `counted`, then `timed` per checkout. Start with the base and alternate order on the same host.

`nx bench <Suite> -c stacks` runs the working tree alone in `counted` mode with `--allocation-stacks`. Capture stacks separately because collection adds work and allocations per sample. Companion executables without `BenchmarkPlugin` run in Release without a comparison.

| [INDEX] | [NATIVE]                                            | [METRIC]                                                | [PHASE]        |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------ | :------------- |
|  [01]   | `instructions`                                      | Same name                                               | `instructions` |
|  [02]   | `mallocCountTotal`, `mallocBytesCount`              | `alloc_count`, `alloc_bytes`                            | `counted`      |
|  [03]   | `memoryLeakedBytes`                                 | `live_bytes`                                            | `counted`      |
|  [04]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | `counted`      |
|  [05]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | `timed`        |
|  [06]   | Readings of a Metal frame                           | `gpu_ns`, `gpu_peak_bytes`, `gpu_allocated_bytes`       | `timed`        |

- Each comparison replaces previous `*.bench.json` files with `<project>.bench.json`. Cases from another suite use `<suite>/<case>`
- Merge-base builds use their own scratch under `.cache/` in that checkout and share the user’s SwiftPM downloads and compilation cache
- Nx rejects scaled headers, incomplete native metric sets within a phase and duplicate metrics for a case, even across phases
- Failures reported in benchmark output fail the run even with a clean exit
- Nx combines the compiler’s unversioned triple with the deployment target in each checkout’s benchmark manifest
- Both sides use the Release value of `SWIFT_OPTIMIZATION_LEVEL` when `XCODE_XCCONFIG_FILE` supplies it
- Any increase in the worst observation of `live_bytes` or `retain_release_delta` fails the comparison
- Keep compiler-dependent counts as paired metrics. Omit counted assertions from correctness cases
- Attach profilers to a built executable started directly with `BENCHMARK_MODE` and `--filter`

## [06]-[SUITES]

Use these cases to locate extra work in production. Each entry identifies the first metric likely to move. Compare only cases present with equivalent work on both revisions.

### [06.1]-[APPEARANCE_AND_CONCURRENCY]

- `map-gamut` — extra chroma searches inside and outside sRGB and outside Display P3 (`instructions`)
- `solve-scheme` — `corrected(_:)` rebuilding a scheme at every bisection probe (`instructions`)

Compare drained streams with a bounded slow reader and vary request concurrency in `ConcurrencyRPCBenchmarks`.

- `broadcast-messages/drained` — copying continuations for each of 1,024 messages with 1 and 16 readers (`alloc_count`)
- `broadcast-messages/slow-reader` delays one of 16 readers until finish. Retaining more than its newest 8 messages raises `alloc_bytes`
- `answer-requests/socket` — serial replies or extra flushes at 1 and 64 concurrent requests (`wall_ns`)

### [06.2]-[DATA]

- `encode-lines` — extra copying in `encodeLine` to append a newline (`alloc_bytes`)
- `decode-lines` — `typeMismatch` throws when `JSONValue.init(from:)` tries rare kinds before `String` and `Double` (`alloc_count`)
- `rank-commands` varies result limits for prefix and fuzzy queries over 100,000 candidates to expose sorting every match (`instructions`)
- `index-commands` — `SearchIndex.init` splitting repeated keywords or subtitles again (`instructions`)
- `insert-past-capacity` adds 64 fresh keys at 64 and 16,384 residents. Scanning for the oldest entry raises `instructions`
- `replace-resident` alternates payloads on 64 resident keys at both capacities. Rebuilding storage raises `alloc_bytes`

### [06.3]-[INTERFACE_AND_WINDOW_LAYOUT]

In `InterfaceBenchmarks`, watch `instructions` for work repeated across visible elements and `alloc_bytes` for copies.

- `find-nearest` — `SpatialIndex.nearest` visiting every leaf instead of pruning by distance
- `flow-tags` — `FlowLayout` measuring every tag again for each line
- `pan-graph` — `GraphCanvas` rerouting edges or evaluating offscreen nodes on each viewport step
- `show-notices` — `OverlaySchedule` sorting the queue on each admission or `OverlayController` redrawing every card for a waiting request
- `step-list` — `ListBox` flattening and filtering all rows per highlight step or evaluating offscreen rows
- `type-character` — `CodeEditor` copying or scanning the whole text for each key (`alloc_bytes`)
- `theme-roles` reads 1,024 repeated or cycling roles. Rebuilding conversions or lookup tables raises `instructions` and `alloc_count`
- `append-series` interleaves 10,000 samples across 2 series. Rebuilding earlier groups per batch raises `instructions` and `alloc_bytes`

In `WindowLayoutBenchmarks`, each of these changes raises `instructions`.

- `fill-free-space` — linear search in `largestEmptyRect` where `partitioningIndex` can locate a boundary
- `swipe-strip` — `geometry(reusing:)` solving columns for each offset or `retaining` rebuilding unchanged columns
- `drag-window` — `TilePlacement.filling` solving the same container once per child
- `route-wheel` sends 768 supplied packets through capture and momentum to expose repeated admission on each change

### [06.4]-[FILTERS]

For Metal workloads below, watch `gpu_ns` unless an entry names another metric. The first 6 families share [ImageEffects.swift](../../tests/benchmarks/swift/Benchmarks/MetalBenchmarks/ImageEffects.swift).

- `Blur` — full-size reads for a large radius in `imaging_blur_plan` or `lens`
- `ImageEffectChain` — extra copies before, between or after effects (`gpu_ns` and `gpu_peak_bytes`)
- `Sharpen` and `EdgeMatte` — repeated reads of the same neighbor
- `GuidedFilter` — `imaging_guided_filter_plan` averaging at full size for a large radius
- `LocalTone` — unused levels or a wide haze window replacing doubling steps in `imaging_local_tone_plan`
- `Debanding` — ring reads after the center already passes the threshold
- `EdgeAntialias` — searches that ignore the sample budget or read the `protected` picture every step

### [06.5]-[CAMERA]

- `Defocus` — `imaging_defocus_plan` gathering at maximum radius in sharp regions
- `Diffraction` — redrawing the star held by the session
- `MotionBlur` — `imaging_path_blur_plan` taking maximum samples for short paths or weighting a spectrum for white light
- `CameraMotionBlur` — `imaging_motion_blur_expose` sampling every moment in still regions
- `Glare` — `imaging_glare_plan` gathering lobes at full resolution instead of smaller levels
- `LensFlare` — `flare_elements` evaluating an element beyond the reach of its light
- `LightShafts` — taking `imaging_shafts_sample_limit` samples at every budget
- `Relight` — `imaging_relight` deriving normals for each lamp

### [06.6]-[COLOR]

- `Grade` — `imaging_color_run` evaluating absent steps. Rebuilding step layouts per frame also raises `instructions` on `exposure`
- `exposure-by-field` — `fields_answered` walking the fields for every grading step
- `bayer`, `blue-noise` and `white-noise` — `imaging_dither_thresholds::threshold` computing every threshold kind
- `GainMap` — `show` converting linear light again or `measure-rgb` weighting luminance for a 3-channel map
- `ColorMatch` — fitting without regard to the sample count

### [06.7]-[FILM]

- `WornFilm` — per-pixel work for absent wear. Repositioning marks every frame also raises `instructions` on `marks`
- `FilmPhotograph` — `imaging_film_plan` rebuilding the stock table per frame
- `DisplayFace` and `PlayedVideo` — `imaging_video_plan` computing a signal the clip bypasses
- `BlockGlitch` — `Glitch::place` visiting intact blocks or moving them without a motion picture
- `Datamosh` — `imaging_codec_smoothing` using separate passes for the shown and clean pictures
- `SavedPicture` — new textures allocated outside the graph every frame (`gpu_peak_bytes`)

### [06.8]-[PAINTING]

- `Mosaic` — form-based row selection on even rows
- `GlyphMosaic` — reloading the glyph sheet per frame (`gpu_peak_bytes`)
- `Kuwahara` — `imaging_kuwahara_plan` using the widest brush on uniform regions
- `Contours` — `imaging_structure_plan` averaging over a 2D window instead of 2 separable passes
- `HatchedLines` — `hatched` evaluating inkless rows or `relief_shift` taking extra gradient samples beyond a central difference
- `Painting` — `imaging_paint_plan` running all rounds at full size instead of using a grid per scale
- `Stipple` — `imaging_stipple_plan` finding the nearest dots twice per round
- `PrintedSheet` — `imaging_print_plan` rebuilding ink, film and threshold tables per frame or rescanning the sheet for a second copy
- `HalftonePrint` — `halftone_applied` separating colors per plate instead of once for 4 plates

### [06.9]-[WARPING]

- `Warp` — `Effect_mask` reading an absent picture or tracing time samples for a still one
- `Lattice` — `warp_landed` solving cells whose bounds exclude the pixel
- `Displacement` — `Table_plane` reading the layer where the map already holds a texture
- `Motion` — `Motion_reader` weighting 4 texels when all are trusted
- `Brush` — `StrokePlanes` redrawing settled strokes while the last grows
- `ImageWarp` — each plane traversing the maps separately
- `PixelSort` — `imaging_sort_plan` ranking whole rows for bounded runs
- `Ripple` — `drawn(effect_ripples)` visiting expired ripples
- `Emboss` — `drawn(effect_emboss)` reading the layer at zero strength
- `DrivenEffect` — `fields_answered` traversing control fields per layer read instead of once per pixel

### [06.10]-[TRANSITIONS]

- `PictureTransition` — `effect_transition_plan` computing unused wipes, waves or scatter, or building a pyramid without scaling or blur
- `defocus` — `pyramid` building mip levels beyond the footprint
- `morph-by-motion` — `carried_along` reading motion for a stationary picture
- `depth` — `sighted` visiting 64 depths at every setting
- `16-cracks`, `blast` and `crazed-pane` — `effect_shatter_tiles` listing every part in every tile
- `PictureParticles` — `sorting` reordering the same pieces every frame

### [06.11]-[LAYERS]

- `LayerBody` — `effect_layer_body` softening layers at zero frost or visiting 32 lamps at every count
- `foil` and `glitter` — `groove_light` splitting light outside visible grooves or `LayerFlakes.scatter` taking extra levels
- `ants` and `joined` — `effect_layer_plan` measuring an outline already defined by regions
- `beaded` — `beaded` visiting cells whose drops miss the pixel
- `160-beads` — `regions_joined` measuring beads beyond joining distance
- `IndirectLight` — `effect_indirect_light_plan` tracing all levels for short reaches or discarding the empty-tile map
- `AlphaOutline` — `imaging_distance_plan` storing wider sites or walking a column twice
- `RegionSheet` — `effect_layer_sheet_plan` splitting groups that share pictures into separate draws (`gpu_ns` and `instructions`)

### [06.12]-[BACKGROUNDS_AND_MARKS]

- Background scenes — looping to the maximum count of points, curtains, strands or ridges
- `Ornament` — `Ornament.Pattern.rows` rebuilding rows per frame (`instructions` on `fine-stars`)
- `NoiseField` — `imaging_density_step` computing an absent bend, vortex or sun
- `PixelLoupe` — magnifying content hidden by another lens
- `LiquidLevel` — visiting sides beyond the end of its path
- `FrontMark` — evaluating its wipe more than 5 times per pixel
- `VoiceOrb` — exceeding `effect_orb_steps`

### [06.13]-[AIR_WATER_AND_GROUND]

- `Sky` — `effect_sky_plan` integrating scattered light per pixel instead of using tables or ignoring cloud resolution `share`
- `Precipitation` — `effect_precipitation_drawn` visiting every sheet instead of the cells along a ray
- `PaneDrops` — searching beyond neighboring cells or drawing the pane’s picture at every step
- `Caustics` — summing stationary waves with moving ones
- `OceanSurface` — running `simulation_ocean_spectrum` every frame instead of once per sea
- `LiquidParticles` — adding density rounds per substep
- `GroundWeather` — tracing reflections on dry or snow-covered ground
- `GroundCover` — `effect_ground_cover_blades` ignoring distance thinning

### [06.14]-[SIMULATION_AND_PARTICLES]

- `Fluid` — applying smoke `refinement` to velocity and solving pressure on the denser smoke grid
- `Waves` — lowering `stable_crossing` in `simulation_waves_plan` and splitting a step into extra passes
- `Reaction` — `simulation_reaction_advance` taking 1 step per pass instead of 4. Keying state by time also raises `alloc_count`
- `ParticleSystem` — searching beyond neighboring cells or iterating over capacity instead of live particles
- `Population` — `effect_population_layer` visiting cells beyond every element’s reach
- `Ribbons` — `evolve` keying ribbons by time and reallocating stations (`alloc_count`)
- `TrailAgents` — keying caches by time and reallocating agents and fields (`alloc_count`)

### [06.15]-[CHARTS]

- `SeriesLayer` — drawing samples individually instead of in buckets or using one pass per line (`gpu_ns` and `instructions`)
- `40-lines-in-chalk-1-live` — `ChartSignal.append` rewriting old samples or allocating one page per line (`gpu_ns` and `instructions`)
- Continuous and broken runs — drawing every sample within a bucket (`gpu_peak_bytes` and `gpu_ns`)
- `WaveformLayer` — repeating reduction for each of 3 bars
- `MarkLayer` — `chart_marks_plan` drawing offscreen marks or marks replaced by cells. Reuploading columns raises `instructions` on `16384-marks`
- `131072-points` — `chart_bins_add` scanning all points for every cell
- `BarLayer` — `chart_bars_fragment` evaluating absent glow
- `RadialGauge` — `chart_bars_fragment` cushioning flat bars or using one draw per tick (`gpu_ns` and `instructions`)
- `PictureLayer` — `chart_scaled_colors` sampling neighbors instead of calculating the corner analytically
- `PictureRing` — `PictureRing.appending` rewriting the ring on each append
- `TrailLayer` — `chart_flow_trails` walking a trail before birth or beyond its tail
- `StreakLayer` — `chart_flow_streaks` exceeding the stated length or regenerating noise per frame
- `ScaledColors` — `graphics::imaging::between` searching past a perceptually indistinguishable match

### [06.16]-[VECTOR]

- `VectorScene` — `VectorScene.prepared` recounting a retained scene or counting a changed one more than twice (`instructions`)
- Full and cropped draws — redrawing unaffected tiles after an edit to one of 1,024 shapes
- `GlyphAtlas` — `vector_multichannel_distance` visiting every arc instead of nearby branches
- `GlyphField` — visiting curves outside the letter’s band. Rewriting outlines every frame also raises `instructions`
- `VectorLine` — issuing one draw per line. Flattening curves every frame also raises `instructions`
- `VectorDeposit` — `vector_deposit` evaluating the page or grain more than once per pixel
- `HandDrawing` — solving rows at full size or uploading a drawing per layer (`gpu_ns` and `instructions`)

### [06.17]-[SURFACES]

- `ViewportMesh` — issuing a cap or layer pass per part or drawing triangles collapsed at tube poles
- `ViewportLines` — taking more than one sample per point of length. Reserving offscreen lines in `drafted` raises `gpu_peak_bytes`
- `ViewportSplats` — `effect_splat_sprites` computing harmonics outside the box
- `ViewportAcceleration` — `viewport_exposed` tracing to the closest hit when any hit suffices or issuing a pass per sun

For `ViewportSurfaces`, compare each rendering choice separately.

- `occluded` and `shadowed` — marching the maximum step count at every setting
- `bounced` — creating a new light stream per frame (`alloc_count`)
- `relieved` — `viewport_relieved` densely sampling the far ring
- `outlined` — `viewport_marked` searching the full outline square
- `mirrored` — `viewport_reflected` marching linearly instead of using the depth pyramid
- `hatched`, `dotted` and `ruled` — `viewport_marked` evaluating every plane or finding the ground again for each mark
- `toned` — `viewport_toned` rotating the view basis per pixel or evaluating highlights at zero strength
- `measured` — `viewport_measured` deriving normals from positions or `Value_colors` averaging knots outside the pixel’s span
- `textured` — `viewport_textured` sampling planes at zero weight or rebuilding levels of a retained picture
- `hill-shaded` — `viewport_measured` calculating slope per lamp

Neighboring passes share the same stage.

- `ColorScale` — `chart_scaled_colors` filtering readings whose cells already match the pixels
- `Renderer` — splitting passes into separate encoders for timestamps
- `ComputeEffectSession` — `MipPyramid.passes` reducing every level from level 0
- `reconstruction_frame_history` — `reconstruction_history_plan` splitting depth and motion into separate dispatches

### [06.18]-[HOST_CALLS]

- `VectorDrawing` — `VectorRows` copying an outline per shape that uses it (`alloc_bytes`)
- `SurfaceLumaSensor` — `SurfaceLumaSensor.reduce` ignoring bounded sampling (`wall_ns`)
- `PipelineLibrary` — extra shader inlining or unrolling delaying a fresh specialization (`wall_ns`)

Driver caches can serve a fresh specialization. Measure repeated `pipeline(for:)` lookup separately with a prepared request.
