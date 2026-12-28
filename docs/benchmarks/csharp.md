# [CSHARP_BENCHMARKS]

BenchmarkDotNet suites under `tests/benchmarks/dotnet/` measure .NET libraries headless, in a Metal app, and inside Rhino. Use `docs/benchmarks/gate.md` for the comparison and metric names.

## [01]-[PACKAGES]

`BenchmarkDotNet` pins a nightly build by hand as an exact range, since SemVer orders `nightly` below `preview` and an updater moves it backward. Rejected packages and features:

| [INDEX] | [PACKAGE]                                         | [REASON]                                   |
| :-----: | :------------------------------------------------ | :----------------------------------------- |
|  [01]   | `BenchmarkDotNet.Diagnostics.Windows`             | ETW needs Windows and administrator rights |
|  [02]   | `PerfCollectProfiler`, `dotnet-trace` perf events | Linux alone, suites measure on macOS       |
|  [03]   | `BenchmarkDotNet.TestAdapter`                     | Pass or fail result without samples        |
|  [04]   | `dotTrace` and `dotMemory` diagnosers             | `EventPipeProfiler` reads the same runtime |
|  [05]   | NativeAOT toolchain                               | Rhino loads plug-ins under tiered JIT      |
|  [06]   | `--statisticalTest`, `Baseline = true`            | Gate compares with the merge base          |

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/dotnet/
│   ├── Directory.Build.props             # Portable PDBs, settings of projects BenchmarkDotNet generates
│   └── <category>/<Assembly>/            # Projects under rhino/ run in Rhino
│       ├── <Assembly>.Benchmarks.csproj  # One per library assembly, with BenchHost for a Metal app
│       └── <Folder>/<Type>Benchmarks.cs  # One class per library type, folders as in libs/dotnet
└── support/dotnet/
    ├── Harness.props                     # BenchmarkDotNet, Rasm.Benchmarking, and the harness of the host a project names
    ├── ConsoleBenchHost.cs               # Entry point of projects outside a host application
    ├── Rasm.Benchmarking/                # Profiles, diagnosers, digest validator
    ├── RhinoHost/                        # Rhino startup, display harness, Grasshopper 2 plug-in
    └── MacOSHost/                        # macOS app on Apple silicon, unhosted library elsewhere
```

- Projects reference the library they measure and what their own sources name. The harness supplies the rest, entry point included
- `Rasm.Benchmarking` references no host SDK, so Rhino helpers sit in `RhinoHost`
- Metal projects build off macOS as libraries without source that keep their project edges, so `nx affected` selects their builds on every system
- Benchmark ids are full names, `<Namespace>.<Class>.<Method>(<Param>: <value>)`, and case records print a kebab id (`zip-f16-4aov-1920x1080`)

| [INDEX] | [MEMBER]  | [NAME]                                             |
| :-----: | :-------- | :------------------------------------------------- |
|  [01]   | Class     | `<Type>Benchmarks`                                 |
|  [02]   | Benchmark | Library member's operation (`Decode`, `Union`)     |
|  [03]   | Size      | `[Params]` named for its unit (`Texels`, `Solids`) |
|  [04]   | Regime    | Enum `<Type>Regime`, or a `<Type>Case` record      |
|  [05]   | Setup     | `[GlobalSetup] Prepare`, checking the first result |
|  [06]   | Cleanup   | `[GlobalCleanup] Verify`, repeating the check      |

## [03]-[CASES]

Inputs draw from `new Random(seed)`, as both builds of a comparison run on one runtime, and `DigestValidator.RequireEqual` compares result digests:
- Runs fail without a case, which includes a filter that matches nothing
- Metal and Rhino projects refuse a runtime or toolchain option, as they run inside their host
- Jobs force tier 1, run one launch of at most 20 iterations at 250 ms, and warm up on Metal alone
- Category `Interface` marks Rhino cases needing a visible window and an awake display
- On macOS, Rhino cases and workloads returning `Task` or `ValueTask` count the whole process
- Synchronous workloads dispatching to other threads use `CpuCounterDiagnoser.ProcessCounters`
- Cases counted on one thread refuse a run with under 98% of cycles on performance cores
- Metal cases state command buffers through `MetalGpuDiagnoser.ExpectCommandBuffers`, a missing or failed buffer fails the case, and a wait past 8 seconds ends the run

## [04]-[RUNS]

`@rasm/nx-dotnet` infers `bench` for optimized `Exe` configurations that reference BenchmarkDotNet and target a framework the host can run. The host sets the ecosystem and `bench` depends on the project's `build`. BenchmarkDotNet compiles its generated project in each tree, and Metal and Rhino projects run every profile in process on one thread:

| [INDEX] | [CONFIGURATION]         | [RUNS]                                             | [HOSTS]         |
| :-----: | :---------------------- | :------------------------------------------------- | :-------------- |
|  [01]   | `proxy`                 | Short run with memory, taking `-- --filter <glob>` | All             |
|  [02]   | `analysis`              | Short run with memory and disassembly              | Headless, Metal |
|  [03]   | `simd`                  | Baseline, intrinsics off, and AVX2 off on x64      | Headless        |
|  [04]   | `trace`                 | CPU sampling through `EventPipeProfiler`           | All             |
|  [05]   | `headless`, `interface` | Compared run of one Rhino `Configurations` row     | Rhino           |

Projects `main` lacks fail a compared run, as the merge base has nothing to measure. Run `proxy` until they are merged.

Runs on macOS hold the machine awake through `caffeinate`, and each report replaces `.artifacts/dotnet/bench/<project>/<suite>.bench.json`:

| [INDEX] | [METRIC]                                                | [SOURCE]                                                     |
| :-----: | :------------------------------------------------------ | :----------------------------------------------------------- |
|  [01]   | `alloc_bytes`, `gen0_collections` to `gen2_collections` | Memory diagnoser                                             |
|  [02]   | `alloc_count`                                           | EventPipe allocation samples, an estimate                    |
|  [03]   | `work_items`, `lock_contentions`                        | Threading diagnoser                                          |
|  [04]   | `exceptions`                                            | Exception diagnoser, with no growth tolerated                |
|  [05]   | `instructions`, `cycles`, `energy_nj`                   | CPU counters on macOS, package energy on Linux when readable |
|  [06]   | `live_bytes`                                            | Managed live growth                                          |
|  [07]   | `footprint_growth_bytes`                                | Footprint change less managed commitment change              |
|  [08]   | `footprint_bytes`                                       | Memory peak above stage entry                                |
|  [09]   | `resident_peak_bytes`                                   | Resident set peak during the stage, Linux alone              |
|  [10]   | `gpu_ns`, `schedule_ns`                                 | `MetalGpuDiagnoser`, GPU run and driver scheduling           |

Memory samples come from the final launch, after a full collection at both ends of the stage, resetting the high-water mark after the first sample. macOS reads physical footprint, Linux reads resident set size through a writable `/proc/self/clear_refs`, and other platforms report `live_bytes` alone.

Linux energy samples sum package counters from one powercap driver and include all work on those packages during each iteration.

Hosted sessions too long for a case (Rhino load, document open) take `dotnet-counters` and `dotnet-trace` attached by process id.

## [05]-[SUITES]

Each case names the production change that turns it red and the metric that shows it:
- `ObjectPlacement` `Tidy`: one Kiwi solver for all constraints in place of one per component, or `Horizon` scanning all pairs (`wall_ns`)
- `ObjectPlacement` `Layered`: constraint per object pair replaces the shared `Boundary` per layer pair (`wall_ns`)
- `ComponentSolve` `PerItem`: `DynamicInvoke` replaces the `MethodInvoker` cached per layout (`wall_ns`, `alloc_bytes`)
- `ComponentSolve` `WholeTree`: `Whole` calls `Solved` per peer in place of once (`wall_ns`)
- `KeptIterations` `EditOne`: `IterationInputs` compares rebuilt curves by reference, so every panel solves again in place of one (`wall_ns`)
- `Bake` `Update`: `Matched` finds earlier objects by linear scan in place of the map each pass builds (`wall_ns`)
- `DefinitionSummary` `Of`: `Described` decodes the document entry for each fact in place of once (`wall_ns`, `alloc_bytes`)
- `SceneChanges` `MoveOne`: `Merged` always rebuilds `later + earlier` (`alloc_bytes`, `wall_ns`)
- `SceneChanges` `ReplaceAll`: `Merged` drops its count branch (`alloc_bytes`)
- `SceneMotion` `Dragged`: `Motions` or `After` reads every instance in place of those that changed (`wall_ns`, `alloc_bytes`)
- `ContentRows` `RenameOne`: `Reread` lists the whole table in place of looking up one id (`wall_ns`)
- `QueuedJob` `Of`: the forecast adds up the frame times of every view again for each view not yet started, in place of once per program (`wall_ns`, `alloc_bytes`)
- `RenderChannel` `Interleaved`: `Woven` runs serially in place of `Parallel.For` (`wall_ns`)
- `RenderFrame` `Frame`: rGBA frames lose the pass-through and copy a second buffer (`alloc_bytes`)
- `RenderFrame` `Tile`: `Exact` reads the whole window and crops (`alloc_bytes`, `wall_ns`)
- `DepthReading`: `Drawn` decodes the full frame and slices, or widens through LINQ (`alloc_bytes`, `wall_ns`)
- `DisplayList` `ValuesOnly`: `Define` drops the `Shaped` to `Revalue` path (`wall_ns`)
- `DisplayList` `ShapeChanged`: lowering allocates a list in place of `_spare`, or `Written` rewrites unchanged bounds (`alloc_bytes`, `wall_ns`)
- `ShownWidget` `RedrawToOverlay`: camera redraw rebuilding retained widget definitions (`wall_ns`)
- `DocumentStatistics`: statistics add per object in place of per `AggregateBy` group (`alloc_bytes`, `wall_ns`)
- `UnusedRows` `Read`: each row scans the objects for its users in place of one pass over them all (`wall_ns`)
- `ArchiveDiff` `Since`: `Except` and `Contains` replace the hash sets (`wall_ns`)
- `ArchiveGraph` `Of`: `Resolve` scans rows in place of the frozen dictionary and set (`wall_ns`)
- `ObjectEdits`: `ObjectTarget.Ids` scans `GetObjectList` in place of memoized `FindId` (`wall_ns`)
- `TopologyGraph` `Build`: `Through` drops `memoUnsafe` (`wall_ns`)
- `SolidBoolean`: one difference call per cutter in place of one batched call (`wall_ns`)
- `SolidBooleanBatch`: `Grouped` hands every cutter to every brick in place of the ones its box reaches (`wall_ns`)
- `SolidBooleanShapes` `Updated`: moving one joint cuts every stone again in place of the two beside it (`wall_ns`)
- `CloudEdit` `Normals`: normals compute sequentially in place of `Parallel.For` (`wall_ns`)
- `CageLattice` `Drag`: `Edited` rebuilds more than the dragged control, or `At` places points on one thread (`wall_ns`, `alloc_bytes`)
- `Morph` `Along`: parameter lookup scans linearly in place of `BinarySearch` (`wall_ns`)
- `Crossing` `Pairs`: every item pair tests in place of the RTree-pruned pairs (`wall_ns`)
- `SpatialSearch` `Within`: rTree builds per region in place of once (`wall_ns`, `alloc_bytes`)
- `Section` `Cut`: `PlaneIntersectionCache` builds per plane (`wall_ns`)
- `HiddenLines` `Updated`: every brick draws again in place of those over the area the moved one left and entered (`wall_ns`)
- `ImplicitMesh` `Isosurface`: finite differences replace `DScalar3` gradients (`wall_ns`)
- `MeshField` `Levels`: level lookup scans every cut in place of the `Above` binary search (`wall_ns`)
- `ParametricCurve` `Evaluate`: harmonics sum a sine and cosine per term in place of the recurrence (`wall_ns`)
- `CurveCrossing` `Cross`: every pair of panels tests in place of the pairs the tree of boxes returns (`wall_ns`)
- `Spline` `Interpolate`: chords lose `Strict` and measure again per station (`alloc_bytes`, `wall_ns`)
- `Spline` `Locate`: each length integrates from the start of the curve in place of the join before it (`wall_ns`)
- `ControlNet` `Sample`: new arrays per point replace the band's `SpanOwner` (`alloc_bytes`, `wall_ns`)
- `ControlNet` `Power`: each axis copies the net in place of raising it within one array (`alloc_bytes`)
- `ScalarField` `Sample`: every operand measures in place of the ones `FieldTree` cannot rule out (`wall_ns`)
- `RigidBlockRing` `Solve`: `HighsLpSolver` builds per `Extreme`, or cached arrays rebuild (`wall_ns`, `alloc_bytes`)
- `NamingStandard`: parsing splits strings or parses substrings (`alloc_bytes`)
- `StandardName` `Renumber`: renumbering scans in place of the `CountBy` dictionary (`wall_ns`)
- `StandardName` `Positions`: `CompareTo` compares substrings (`alloc_bytes`, `wall_ns`)
- `EffectChain` `Apply`: `Replace` always goes through `Replaced` (`wall_ns`, `alloc_bytes`)
- `EffectChain` `Lower`: `Stepped` rebuilds the shared prefix (`wall_ns`)
- `EffectChain` `Deserialize`: `Info` rebuilds options in place of `s_infos.GetOrAdd` (`wall_ns`, `alloc_bytes`)
- `CodecStream` `Seek`: `Frame` builds the graph of every earlier frame in place of naming it, or an effect is serialized for each frame (`wall_ns`, `alloc_bytes`)
- `PictureFile` `Png16`: deflate runs serially or in one band, or decoded rows convert serially (`wall_ns`)
- `PictureFile` `FloatTiff`: strips encode serially or allocate per strip (`wall_ns`, `alloc_bytes`)
- `PictureFile` EXR cases: chunks decode serially or lose pooled scratch (`wall_ns`, `alloc_bytes`)
- `PixelStream` `Reduced`: target rows average serially, or a strip holds the whole source (`wall_ns`, `alloc_bytes`)
- `Document`: layers lose `AsParallel` or allocate per row (`wall_ns`, `alloc_bytes`)
- `LutFormat` text formats: writers split strings or build with `string.Create` in place of `TryFormat` (`alloc_bytes`, `wall_ns`)
- `LutFormat` `DirectDrawSurface`: scalar RGB9E5 loop replaces the shared-exponent kernel (`wall_ns`)
- `AppearanceSearch` `Measured`: rows of the region average serially (`wall_ns`)
- `AppearanceSearch` `Rank`: comparisons run serially, or each allocates its workspace (`wall_ns`, `alloc_bytes`)
- `PixelFrame` `Copy`: rows copy serially (`wall_ns`)
- `PixelFrame` `Samples`: rows allocate a `Vector4[]` each (`alloc_bytes`)
- `MaterialMaps` `Laid`: a window keeps four lanes for a property of one, or what lay before it is copied or measured again (`alloc_bytes`, `wall_ns`)
- `MaterialMaps` `Swapped`: a brick laid on a wall copies the wall, or measures all of it where the brick held no extreme alone (`alloc_bytes`, `wall_ns`)
- `MaterialMaps` `Normals`: each texel is gathered from its planes alone in place of a block at a time (`wall_ns`)
- `MaterialPieces` `Dragged`: the room of the last answer is dropped, so each step of a drag lays the wall twice (`wall_ns`)
- `MaterialPieces` `Ordered`: an order asks for storage of units and corners it never reads (`alloc_bytes`)
- `MaterialInfluence` `Found`: the finished surface of the design is formed again for each control in place of kept (`wall_ns`)
- `MaterialRaster` `EditThird`: an edit forms the stages before the edited one again, or reads its pictures again (`wall_ns`, `alloc_bytes`)
- `MetalRenderer` `FusedLook`: `Fuse` stops merging point passes or keeps the premultiply pair (`gpu_ns`)
- `MetalRenderer` `RetainedLook`: scratch textures allocate in place of coming from `TexturePool` (`live_bytes`, `wall_ns`)
- `MetalRenderer` `InteractiveTailEdit`: `Compiled` ignores the cached `TextureKey` (`gpu_ns`)
- `MetalRenderer` `LookWithLiveReadings`: each reading takes its own buffer (`wall_ns`, `gpu_ns`)
- `Shot` `Forward`: `StreamCache` keeps no stream, so each frame replays the shot from its start (`gpu_ns`, `wall_ns`)
- `Shot` `Back`: shown pictures of a stream leave `TextureCache`, so a frame seen before is coded again (`gpu_ns`)
- `Film` `Photograph`: the table of a process is made again for each frame, or marks lie in a buffer of their own per pass (`gpu_ns`, `wall_ns`)
- `PictureGraph` `Compile`: compilation drops the `_digests` memo (`wall_ns`, `alloc_bytes`)
- `FramePresenter` `Draw`: a picture weighs four texels by itself where the GPU filters its format, or its pipeline is made again for each draw (`gpu_ns`, `wall_ns`)
- `Filters` `GaussianPyramid`: gaussian blur stops decimating (`gpu_ns`)
- `Filters` `BloomPyramid`: each level takes full-resolution scratch (`gpu_ns`, `live_bytes`)
- `Filters` `LocalToneSurrounds`: surrounds sample at pitch 1 (`gpu_ns`)
- `Filters` `Defocused`: the widest blur of the picture sets the reach of every texel, also where nothing blurs (`gpu_ns`)
- `Convolution` `Side` 15: small kernels stop taking `convolution` (`gpu_ns`)
- `Convolution` `Side` 33: a spread of over 64 taps is weighed tap by tap, not in tiles of its spectrum (`gpu_ns`)
- `Warp` `Exposed`: every read of a pixel walks the maps of all moments in place of the two around it (`gpu_ns` at 16 `Moments`)
- `Quantization` without `DiffusesError`: noise texture decodes per dispatch (`wall_ns`, `alloc_bytes`)
- `Quantization` with `DiffusesError`: diffusion drops the wavefront tile (`gpu_ns`)
- `Sorting` `HorizontalSpans`: rows of up to 4,096 texels are ranked over the whole picture, not each in threadgroup memory (`gpu_ns`)
- `Sorting` `TailQuantiles`: tail quantiles run a full sort (`gpu_ns`)
- `Statistics` without `FlatExposure`: `histogram_accumulate` votes straight into its device bins in place of threadgroup `held` (`gpu_ns`)
- `Statistics` with `FlatExposure`: `histogram_vote` adds one vote per thread in place of one per SIMD-group (`gpu_ns`)
- `ErrorDiagnostics` `Unlistened`: `Span` drops the `HasListeners` check (`alloc_bytes`, `wall_ns`)
- `ErrorDiagnostics` `PropagationOnly`: `Failed` ignores `IsAllDataRequested` (`alloc_bytes`)
- `ErrorDiagnostics` `Recorded` over 512 causes: `Report` drops `Strict` on causes (`alloc_bytes`, `wall_ns`)
- `Layouts` `Open`: `Visible` stops windowing (`wall_ns`, `alloc_bytes`)
- `Layouts` `PageDown`: rows rebuild in place of moving from `Prior` (`alloc_bytes`, `wall_ns`)
- `CollectionView` `Redrawn`: every draw makes each item's face, or a sectioned gallery draws the tiles out of view (`wall_ns`, `alloc_bytes`)
- `Mount`: `Arranged` stops reusing `Prior` (`wall_ns`, `alloc_bytes`)
- `View` `Drawn`: `Built` rebuilds rebound members, or `Placed` redraws a component for an offer it never read (`wall_ns`, `alloc_bytes`)
- `Pointers` `Hover`: `Touched` stops pruning (`wall_ns`)
- `Pointers` `Scroll`: scrolling re-arranges in place of updating `Offsets` (`wall_ns`, `alloc_bytes`)
- `Curve` `Overview`: `Spread` scans in place of the `_levels` pyramid (`wall_ns`)
- `Curve` `Detail`: `Visible` returns the whole domain, or `Runs` rebuilds the mask (`wall_ns`, `alloc_bytes`)
- `Painter` `FullPane`: `Retain` rebuilds paints (`alloc_bytes`, `wall_ns`)
- `Painter` `OneRow`: `DrawLive` drops the `QuickReject` cull (`wall_ns`)
- `Paragraph` `Wrap`: breaks scan linearly or `_breaks` recomputes (`wall_ns`, `alloc_bytes`)
- `Paragraph` `Elide`: ellipsis shapes on every call (`alloc_bytes`)
