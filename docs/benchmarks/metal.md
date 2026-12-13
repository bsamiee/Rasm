# [METAL_BENCHMARKS]

Benchmark specification for GPU work Rasm encodes through Metal on Apple silicon: GPU timing sources, GPU clock state, counter heaps, compile and residency exclusion, host conditions, and the Metal cases the C++, Swift, and .NET suites hold.

## [01]-[PACKAGES]

Metal has no benchmark runner, so each host language's runner measures the GPU work its library encodes, and every host reads GPU time from the GPU's own completion record:

| [INDEX] | [PACKAGE]                    | [HOST]            | [ROLE]                                                          |
| :-----: | :--------------------------- | :---------------- | :-------------------------------------------------------------- |
|  [01]   | Google Benchmark             | C++, ObjC++       | Kernel and C ABI cases, GPU time through `UseManualTime`        |
|  [02]   | `ordo-one/package-benchmark` | Swift             | `Rendering` and `Effects` cases, GPU time as a custom metric    |
|  [03]   | BenchmarkDotNet              | .NET              | `Rasm.Metal` pass graphs, GPU time through `MetalGpuDiagnoser`  |
|  [04]   | `MTL4CommitFeedback`         | Metal 4 queue     | `GPUStartTime` and `GPUEndTime` of one commit                   |
|  [05]   | `MTLCommandBuffer` times     | `MTLCommandQueue` | GPU and CPU scheduling interval of one command buffer           |
|  [06]   | `MTL4CounterHeap`            | Metal 4 queue     | Timestamps between passes and between dispatches                |
|  [07]   | `xctrace`, Xcode GPU capture | Diagnosis         | Encoder intervals, GPU performance state, counters, shader cost |
|  [08]   | `powermetrics`               | Diagnosis         | GPU frequency residency and power over a run, read as root      |

Runner members the GPU cases use:
- Google Benchmark: `UseManualTime` with `State::SetIterationTime(seconds)`, so `real_time`, rates, and `MinTime` read GPU time
- Google Benchmark: `ArgNames` for width and height, `Complexity(oN)` over pixels, `SkipWithError` for a refused device or buffer
- Swift: `BenchmarkMetric.custom(name, polarity:, useScalingFactor:)` in `Configuration.metrics`, filled by `benchmark.measurement(metric, Int)`
- Swift: `setup` and `teardown` closures run once around warmup and iterations, and `startMeasurement` excludes a preamble
- Swift: `--format histogramSamples` exports an HDR histogram of 3 significant digits per metric, sorted by value
- BenchmarkDotNet: `InProcessEmitToolchain` with `ExecuteOnSeparateThread = false`, keeping Metal objects in the benchmark process
- BenchmarkDotNet: `IInProcessDiagnoser` with `BenchmarkSignal.BeforeActualRun` and `AfterActualRun`, which bracket the actual stage the gate reads

Rejected:

| [INDEX] | [CANDIDATE]                                  | [REASON]                                                                         |
| :-----: | :------------------------------------------- | :------------------------------------------------------------------------------- |
|  [01]   | Hand loops (MLX `time_fn`, ncnn `benchncnn`) | Mean or min of a fixed count after a fixed warmup, no samples for a rank test    |
|  [02]   | Own runners (llama.cpp `llama-bench`)        | Restates repetitions, statistics, and export a host runner supplies              |
|  [03]   | `MTLCounterSampleBuffer`                     | MPS, Core Image, and OIDN encode their own passes, Rasm passes use counter heaps |
|  [04]   | Counter sets beyond `timestamp`              | Apple GPUs list `timestamp` alone, with one counter `GPUTimestamp`               |
|  [05]   | `metal-cpp`                                  | Manual reference counting over the API Objective-C++ calls under ARC             |
|  [06]   | XCTest `measure(metrics:)`                   | No GPU metric and no raw sample export for the gate                              |
|  [07]   | `package-benchmark` baselines                | Second baseline store beside the ledger                                          |
|  [08]   | `MTL_HUD_ENABLED=1`, `powermetrics` samples  | Interactive or root-only sampling per interval, no per-iteration sample          |

## [02]-[LAYOUT]

Metal cases sit in the suite of the host language encoding the work, at the path its spec gives, and reach shaders through the dispatching library:

| [INDEX] | [HOST] | [SUITE]                                            | [GPU_SUPPORT]                                                             |
| :-----: | :----- | :------------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | C++    | `tests/benchmarks/cpp/graphics/<suite>/`           | `tests/support/cpp/metal/` harness, `rasm::bench::measure_gpu`            |
|  [02]   | Swift  | Targets `RenderingBenchmarks`, `EffectsBenchmarks` | `tests/support/swift/TestSupport/`, GPU nanoseconds of `GPUCommitMetrics` |
|  [03]   | .NET   | `Rasm.Metal` benchmark project                     | `tests/support/dotnet/Rasm.Benchmarking/MetalGpuDiagnoser.cs`             |

Layout rules:
- Swift GPU suites take one target per library, and `MetalBenchmarks` splits into the 2 targets above
- C++ suites name the library area (`imaging`, `denoising`), and each `.mm` file holds the cases of one kernel family
- .NET files take the name of the type under test, and categories hold `Metal` with the subject
- C++ kernel cases encode on their production caller's queue: `MTL4CommandQueue` for Swift `Rendering`, `MTLCommandQueue` for .NET passes

Case names state the subject and its variant, parameters stay parameters:

| [INDEX] | [HOST] | [NAME]                                | [PARAMETERS]                             |
| :-----: | :----- | :------------------------------------ | :--------------------------------------- |
|  [01]   | C++    | `imaging/convolution/5x5`             | `ArgNames({"width", "height"})`          |
|  [02]   | Swift  | `ComputeEffect.encode`                | Tags `effect`, `resolution`              |
|  [03]   | .NET   | `DenoiserBenchmarks.DenoiseGuidedHdr` | `[ParamsAllValues]` over a workload enum |

Metric names hold their unit as a suffix, and one name means one quantity in every host:

| [INDEX] | [METRIC]              | [QUANTITY]                                                          | [BUDGET]        |
| :-----: | :-------------------- | :------------------------------------------------------------------ | :-------------- |
|  [01]   | `gpu_ns`              | GPU interval of one iteration's submission, `real_time` in C++      | Latency         |
|  [02]   | `encode_ns`           | Host time from the first encode call to the return of `commit`      | Latency         |
|  [03]   | `schedule_ns`         | `kernelEndTime - kernelStartTime` of `MTLCommandBuffer`             | Latency         |
|  [04]   | `wall_ns`             | Host time from encode to observed completion                        | Latency         |
|  [05]   | `pass_<label>_ns`     | Counter heap interval of one pass, pass timing cases alone          | Latency         |
|  [06]   | `bytes_per_second`    | Analytic bytes read and written over `gpu_ns`                       | Higher polarity |
|  [07]   | `mpix_per_sec`        | Output pixels over `gpu_ns`                                         | Higher polarity |
|  [08]   | `gpu_allocated_bytes` | Growth of `MTLDevice.currentAllocatedSize` across the measured loop | Ceiling         |

Sibling specs name GPU time 3 other ways (`gpu_execute_ms` in `cpp.md`, `.gpuTime` in `swift.md`, `MetalGpuMs` in `csharp.md`). Evidence for `gpu_ns`:
- Swift `Benchmark.measurement(_:_:)` takes an `Int`, so a millisecond value rounds away every sub-millisecond pass
- Swift custom metrics export as countable (label `#`), and the executor's `METRICS` holds no GPU row, so `.gpuTime` decodes untimed at HEAD
- C++ `decode.ts` maps suffixes `ns`, `us`, `ms`, and `s`, and `Suite` scales every timed unit to nanoseconds, so C++ reads either name
- C++ `gpu_execute_ms` is a `kAvgIterations` counter beside `real_time`, which under `UseManualTime` holds the same GPU time
- .NET `MetalGpuMs` reaches the gate as a one-sample ceiling, as `decode.ts` turns BenchmarkDotNet `Metrics` into single values

## [03]-[WORKLOADS]

Inputs are frames and scenes at production sizes, built in setup from seeded generators (`Deterministic_lcg`, `ProceduralFixtures`, `DeterministicInputs`):
- Resolutions cover 512x512 for fixed cost, 1920x1080, and 3840x2160, and `Complexity(oN)` over pixels separates fixed from per-pixel cost
- Data-dependent kernels sweep their driver: path count and fill rule for vector fill, radius for bokeh gather, particle count for `particle_step`
- Content distributions follow the kernel's sensitivity: a flat image puts every histogram atomic on one bin, sorted rows are a sort's best case
- Working sets span the system level cache size, so one case reads from cache and one from DRAM, and `bytes_per_second` shows which bound holds
- Function constants and uniforms take the values production passes, as pipeline creation folds constants and deletes branches

Compilation stays out of every timed region:
- Pipelines compile in setup through the production library, as `Renderer.submit` compiles a pass's pipeline on its first submission
- Metal keeps compiled libraries and pipelines in a system shader cache across processes, and a process reuses pipelines it created
- Cold compile cases pass a function constant value unique to the run, which forces specialization and back-end compilation past both caches
- Compile cost has its own cases (`PipelineLibrary.computePipeline`, `PipelineCacheBenchmarks`): cold, `MTL4Archive` lookup, and in-process hit
- `graphics-compiler-activity-intervals` rows inside a measured window of a trace mark a compile the setup missed

Residency stays out of every timed region:
- Setup commits the case's residency set, calls `requestResidency`, and adds it to the queue before warmup
- First use of a fresh allocation without `requestResidency` moves paging into host time of the first commit, leaving its GPU interval unchanged
- `encode_ns` and `wall_ns` cases read residency cost, so a missed `requestResidency` shows there and never in `gpu_ns`
- Memory pressure past `recommendedMaxWorkingSetSize` evicts residency, and `metal-residency-set-interval` rows show evictions during a run

GPU clock state decides `gpu_ns` as much as the kernel does:
- Apple GPUs drop their performance state within a sub-millisecond idle gap, and a case with host gaps measures a lower clock
- Commit-then-wait submission leaves the GPU idle across completion latency, which lowers the clock against 2 commits in flight
- Measured loops keep at least 2 commits in flight (`FrameRing` depth or a semaphore), with no host work between commits
- Ramp-up from idle ends within the first windows of continuous submission, and warmup runs until `gpu_ns` windows agree within `minDeltaRatio`
- Warmup and measurement run back to back, as a pause between them resets the clock state warmup reached
- Inputs a case consumes in place reset on the GPU in the timed command buffer, or the case alternates prebuilt input sets
- Pass graphs caching by content digest (`PassEncoder`) receive alternating inputs, and the oracle checks the run missed the cache

Dead work and correctness:
- GPU drivers run every encoded dispatch, so elimination risk sits in the encoding: a zero grid, an early return, a failed pipeline, or a cache hit
- Cases read output after the measured loop and require finite, non-uniform pixels matching the warmup digest (`DigestValidator`, `verify_oracle`)
- Command buffer status `Completed` or a nil feedback `error`, a nonzero start, and an end at or past the start hold for every sample

Statistics come from per-iteration GPU intervals:
- C++ cases take the executor's interleaved repetitions, each a sample of the iteration-mean GPU time
- Swift cases record one `gpu_ns` per iteration under `maxDuration` and `maxIterations`
- .NET cases take one `gpu_ns` per BenchmarkDotNet actual iteration, matching the count of the wall series
- Iterations span at least 1000 GPU timestamp ticks (`MTLDevice.queryTimestampFrequency`), which holds tick quantization under 0.1%

Host conditions a run records before and after each case:

| [INDEX] | [CONDITION]      | [SOURCE]                                        | [RULE]                                                              |
| :-----: | :--------------- | :---------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | GPU model        | `MTLDevice.name`, IORegistry `gpu-core-count`   | Baseline key, as one name spans core counts                         |
|  [02]   | Power source     | `pmset -g batt` (AC or battery)                 | Comparison across differing values refused                          |
|  [03]   | Power mode       | `pmset -g` `powermode`, `isLowPowerModeEnabled` | Low Power Mode refuses the run, a differing mode refuses comparison |
|  [04]   | Thermal state    | `ProcessInfo.thermalState`                      | Case fails when its state rose during the loop                      |
|  [05]   | Validation layer | `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION` set  | Measured run refused                                                |
|  [06]   | Capture          | `MTL_CAPTURE_ENABLED`, `MTL_HUD_ENABLED` set    | Measured run refused                                                |

Other noise sources on the measuring Mac:
- WindowServer, displays, and every app in the login session share the GPU with the self-hosted runner, and `powermetrics` shows their residency
- CPU work in the same process or system competes for DRAM bandwidth with bandwidth-bound kernels on unified memory
- Linux hosts hold no Metal device, and `Rasm.Metal` builds as an empty library off `osx-arm64`

## [04]-[MEASUREMENTS]

GPU time comes from the GPU's own completion record, never from host time around `commit` and a wait:

| [INDEX] | [SOURCE]                             | [INTERVAL]                                      | [USE]                                    |
| :-----: | :----------------------------------- | :---------------------------------------------- | :--------------------------------------- |
|  [01]   | `MTL4CommitFeedback`                 | `GPUEndTime - GPUStartTime` of one commit       | `gpu_ns` on `MTL4CommandQueue`           |
|  [02]   | `MTLCommandBuffer` `GPUStartTime`    | Latest end minus earliest start of a submission | `gpu_ns` on MPS, Core Image, OIDN queues |
|  [03]   | `MTLCommandBuffer` `kernelStartTime` | CPU scheduling of the command buffer            | `schedule_ns`                            |
|  [04]   | `MTL4CounterHeap` timestamp entries  | Ticks between 2 timestamp writes                | `pass_<label>_ns`                        |

Commit feedback rules:
- `GPUStartTime` and `GPUEndTime` hold host seconds, read in a feedback or completion handler, and return 0 before the GPU started or finished
- `MTL4CommitOptions.addFeedbackHandler:` reports one interval per `commit:count:options:`, which `FrameRing` returns as `GPUCommitMetrics`
- Feedback intervals match command buffer timestamps at the commit's first and last command within microseconds
- Metal 4 queues run consecutive commits concurrently unless a queue barrier (`barrierAfterQueueStages:beforeStages:`) orders them
- Overlapping commits stretch each feedback interval, and a case with commits in flight fails when a start precedes the previous end
- Throughput cases that let commits overlap report latest end minus earliest start over the batch, divided by its commit count
- Overlapping `MTLCommandBuffer`s of one submission take the span from earliest start to latest end, as a sum counts overlap twice
- `kernelStartTime` is the host time the CPU begins to schedule the command buffer, so `schedule_ns` names driver scheduling, not kernel execution

Counter heap rules:
- `MTL4CounterHeapDescriptor` of type `MTL4CounterHeapTypeTimestamp` creates the heap, and `sizeOfCounterHeapEntry:` sizes each resolved entry
- Heaps hold at most 4096 entries on M4 Max, and creation past the device limit fails with `MTLTimestampCounterHeapDomain` error 1
- `MTL4CommandBuffer.writeTimestampIntoHeap:atIndex:` writes after prior work in the command buffer completes, and later work can start before it
- `MTL4ComputeCommandEncoder.writeTimestampWithGranularity:intoHeap:atIndex:` and the render form `...afterStage:...` write inside an encoder
- Ticks divide by `queryTimestampFrequency`, and `invalidateCounterRange:` before reuse makes unwritten entries resolve to 0
- Bracketing timestamps record completion boundaries, so overlapping passes produce intervals that do not sum to `gpu_ns`

Timestamp granularity, read on M4 Max with 16 dispatches in one compute encoder and a timestamp before each:

| [INDEX] | [GRANULARITY]                     | [WRITTEN_ENTRIES]                                     | [COST]                          |
| :-----: | :-------------------------------- | :---------------------------------------------------- | :------------------------------ |
|  [01]   | `MTL4TimestampGranularityRelaxed` | Encoder start, then encoder end, later entries left 0 | No change to the encoder        |
|  [02]   | `MTL4TimestampGranularityPrecise` | One distinct tick per dispatch boundary               | Encoder splits, longer `gpu_ns` |
|  [03]   | Command buffer timestamp          | Completion of all prior work in the command buffer    | Ends the open encoder           |

Resolve rules:
- `resolveCounterRange:` copies resolved ticks on the CPU after completion into a new `NSData`, in about a microsecond up to the heap limit
- `resolveCounterHeap:withRange:intoBuffer:waitFence:updateFence:` encodes a resolve at `MTLStageBlit`, which adds a blit to the timed command buffer
- Timed cases resolve on the CPU after feedback arrives, keeping the resolve out of `gpu_ns`, and GPU resolves run in an untimed command buffer
- Heap creation costs microseconds of host time, so pass timing cases take heaps from `CounterHeapPool` in place of one heap per submission

Counter sampling granularity follows the GPU's rendering model:
- Apple GPUs render tile-based and defer fragments, and Apple documents stage boundary sampling for Apple silicon in place of command boundaries
- M4 Max (`Apple9`, `applegpu_g16s`) lists counter set `timestamp` alone, holding `GPUTimestamp`
- M4 Max answers `supportsCounterSampling:` true for `MTLCounterSamplingPointAtStageBoundary` alone
- Precise granularity reaches dispatch boundaries on Apple GPUs by splitting encoders at stage boundaries, which the cost column above shows
- Cases query `counterSets` and `supportsCounterSampling:` on the device they run on, and a case needing a missing counter set skips with a reason

Per-pass timing changes the work it measures, so it runs as its own case:
- `Renderer.submit(measurePasses: true)` encodes each pass alone between command buffer timestamps, and the unmeasured path batches dispatches
- Gated cases measure `gpu_ns` of the unmeasured graph, and pass timing cases (`pass_<label>_ns`) name the pass a regression sits in
- Relaxed timestamps that resolve to 0 or repeat mark a merged boundary, which `TimestampPrimer.deduplicatedTicks` drops
- Resolved values of 0 for a pass that ran fail the case in place of counting the sample

Derived throughput compares a kernel with the device:
- `bytes_per_second` divides the bytes a kernel must read and write once by `gpu_ns`, the `op_size` method of llama.cpp `test-backend-ops`
- `bandwidth/copy` measures a streaming copy over a working set past the system level cache, giving the attainable bandwidth of the same device
- Compute-bound kernels report `items_per_second` over their operation count, the `op_flops` method of `test-backend-ops`

Occupancy and register pressure come from the compiled pipeline and the GPU tools, outside the gate:
- `maxTotalThreadsPerThreadgroup` of a compute pipeline drops when its registers exceed the budget, beside `staticThreadgroupMemoryLength`
- Cases write both values into run context (`AddCustomContext`, tags, a BenchmarkDotNet column), where a change explains a `gpu_ns` regression
- `graphics-compiler-spill-events` rows name kernels the compiler spilled, and `xcrun metal-tt` with `metal-objdump` shows the lowered code

Hardware counters exist in Instruments and Xcode alone, outside the Metal API on Apple GPUs:

| [INDEX] | [COUNTER]                                                  | [QUESTION]                                 |
| :-----: | :--------------------------------------------------------- | :----------------------------------------- |
|  [01]   | `Kernel Occupancy`, `Compute Occupancy`                    | Resident SIMD-groups against the maximum   |
|  [02]   | `ALU Limiter`, `ALU Utilization`                           | Arithmetic bound                           |
|  [03]   | `Buffer Load Limiter`, `Buffer Store Limiter`              | Device memory access bound                 |
|  [04]   | `Threadgroup Load Limiter`, `Threadgroup Store Limiter`    | Threadgroup memory bound                   |
|  [05]   | `Texture Read Limiter`, `Texture Cache Miss Rate`          | Sampling bound                             |
|  [06]   | `Last Level Cache Bandwidth`, `Last Level Cache Miss Rate` | Working set against the system level cache |
|  [07]   | `MMU TLB Miss Rate`, `MMU Limiter`                         | Address translation from scattered access  |
|  [08]   | `GPU Peak Read Bandwidth`, `GPU Peak Write Bandwidth`      | DRAM traffic                               |

Memory and host cost:
- `gpu_allocated_bytes` reads `MTLDevice.currentAllocatedSize` before and after the measured loop, and steady-state cases hold it at 0
- Host allocation during encoding takes each runner's measure: `MemoryDiagnoser`, `mallocCountTotal`, or the `rasm-bench` interposer
- `encode_ns` isolates argument table, residency, and barrier encoding, which grows with pass count where `gpu_ns` does not

Diagnosis traces explain a regression the gate found and never feed it, as instrumentation changes timing:
- `xcrun xctrace record --template 'Metal System Trace' --output <trace> --launch -- <benchmark> <filter>` records one case
- `xctrace export --input <trace> --xpath '/trace-toc/run[@number="1"]/data/table[@schema="<schema>"]'` reads one table as XML
- `metal-gpu-intervals` holds per-encoder GPU intervals, and `gpu-performance-state-intervals` the GPU performance state across the run
- `device-thermal-state-intervals`, `metal-current-allocated-size`, and `metal-residency-set-interval` show the host conditions above
- `--instrument 'Metal GPU Counters'` records `gpu-counter-value` rows for the counters above
- `sudo powermetrics --samplers gpu_power -i <ms>` prints GPU active frequency residency and software performance state per interval
- Xcode GPU capture of one iteration (`MTLCaptureDestinationGPUTraceDocument`, `GPUCapture.swift`) shows shader cost per line and pipeline statistics

## [05]-[INTEGRATION]

Each host's Nx executor runs its runner, decodes the raw export into one `Suite`, and applies the shared gate (`libs/typescript/developer/nx/benchmark`):

| [INDEX] | [HOST] | [COMMAND]                     | [EXPORT]                                            | [GPU_SERIES]                            |
| :-----: | :----- | :---------------------------- | :-------------------------------------------------- | :-------------------------------------- |
|  [01]   | C++    | `nx bench <project> -c xcode` | Google Benchmark JSON, one row per repetition       | `real_time` under `UseManualTime`       |
|  [02]   | Swift  | `nx bench <target project>`   | `histogramSamples` TSV per metric                   | Custom metric `gpu_ns`                  |
|  [03]   | .NET   | `nx bench <project>`          | BenchmarkDotNet full JSON, `Actual` `Workload` rows | `gpu_ns` samples of `MetalGpuDiagnoser` |

Host selection:
- Metal benchmark projects take tag `bench:host` and `metadata.host = "metal"` from a shader target, `BenchHost`, or a hosted executable
- `BenchHost` `metal` sets `BENCH_PROFILE=metal`, selecting `MetalInProcess`: same-thread in-process toolchain and `MetalGpuDiagnoser`
- Cases require `supportsFamily(MTLGPUFamilyMetal4)` before creating a queue, and a device lacking it skips the case, which the gate refuses

Hosted CI never measures Metal:
- GitHub's arm64 macOS runners expose `Apple Paravirtual device`, supporting `Mac2` and `Common3`, not `Apple6` to `Apple10` or `Metal4`
- That device has no `MTL4CommandQueue` or counter heap, and its timing reflects a virtual GPU shared through the hypervisor
- Projects with `metadata.host` stay out of `ci.yml` lanes, and `host-tests.yml` job `metal` builds `bench:host` projects on the self-hosted Mac
- Measured runs happen on that Mac in the owner's login session, one project at a time, with no other GPU benchmark or capture running

Ledger and baselines:
- Ledger `tests/benchmarks/ledger/decision.tsv` stores one row per compared metric, with `decision` `keep`, `revert`, or `unchanged`
- `Suite.resolvePath` keys a baseline by platform, architecture, and `gpu`, and Metal executors fill `gpu` from `MTLDevice.name` with `gpu-core-count`
- `Suite.host` holds no power or thermal field at HEAD, and the gate owner adds the power and thermal rows of the host conditions table

Gate thresholds each executor sets, read by `policy.ts`:

| [INDEX] | [THRESHOLD]      |  [C]  | [SWIFT] | [NET] | [APPLIES]                                                     |
| :-----: | :--------------- | :---: | :-----: | :---: | :------------------------------------------------------------ |
|  [01]   | `alpha`          | 0.05  |  0.01   | 0.05  | Mann-Whitney U test, Benjamini-Hochberg past 10 timed metrics |
|  [02]   | `minDeltaRatio`  | 0.05  |  0.05   | 0.05  | Median shift a timed regression must exceed                   |
|  [03]   | `noiseFloorNs`   |  50   |   50    |  50   | Absolute shift below which a timed change counts as none      |
|  [04]   | `tailRatio`      |  0.1  |   0.1   |  0.1  | P90 shift with a bootstrap interval above 0                   |
|  [05]   | `allocTolerance` | Unset |  0.01   | 0.01  | Relative slack on ceiling metrics                             |

Metal gate facts:
- Feedback times and counter heap ticks both quantize to the 24 MHz timebase on M4 Max, so Metal suites set `noiseFloorNs` to at least 2 ticks
- `gpu_ns` decodes as timed through its `_ns` suffix in C++, and the Swift executor maps custom metrics ending `_ns` to unit `ns`
- BenchmarkDotNet `Metric` values hold one number per case, so GPU time reaches the gate as raw samples beside the wall series

## [06]-[PATTERNS]

C++ cases pass the GPU interval of each iteration to the timer, alternate prebuilt frames, and check the output once after the loop:

```cpp
auto convolution(benchmark::State& state) -> void {
    const auto extent = Extent{static_cast<std::uint32_t>(state.range(0)), static_cast<std::uint32_t>(state.range(1))};
    auto opened = Gpu_case::open("convolution", extent, frame_seeds).and_then(&Gpu_case::warmed);
    const auto digest = opened.transform([&](Gpu_case& gpu) {
        return rasm::bench::measure_gpu(state, [&] { return gpu.submit(gpu.frame(state.iterations() % frame_seeds.size())); });
    });
    rasm::bench::verify_oracle(state, opened && digest == opened->warm_digest(), "convolution output differs from its warm digest");
    state.SetBytesProcessed(state.iterations() * extent.bytes(2));
    state.SetComplexityN(extent.pixels());
}
```

`Gpu_case::open` creates the queue, pipeline, residency set, and frames, `warmed` submits until `gpu_ns` windows agree, `submit` commits one command buffer behind its predecessor and returns its `std::expected<double, std::string>` GPU seconds, and `measure_gpu` calls `SetIterationTime` with each value and `SkipWithError` on the first error. The case registers with `UseManualTime()`.

Swift cases record `gpu_ns` from the commit feedback of each iteration, keep 2 commits in flight, and warm in setup:

```swift
private let gpuNs: BenchmarkMetric = .custom("gpu_ns")

Benchmark("ComputeEffect.encode", configuration: .init(metrics: [.wallClock, .cpuTotal, .mallocCountTotal, gpuNs], tags: ["effect": label, "resolution": resolution], warmupIterations: 0)) { benchmark, surface in
    let metrics = try await surface.render(effect, frame: surface.next())
    benchmark.measurement(gpuNs, metrics.gpuNanoseconds)
} setup: {
    try await Surface.warmed(effect, width: width, height: height)
} teardown: { surface in
    try surface.verify()
}
```

`Surface.warmed` compiles pipelines, requests residency, builds alternating source frames, and submits until `gpu_ns` windows agree; `render` submits through `FrameRing` and awaits the `GPUCommitMetrics` of the commit before it, `next` alternates frames, and `gpuNanoseconds` is the `TestSupport` extension rounding `(gpuEndTime - gpuStartTime) * 1e9`.

.NET cases pick their input inside the benchmark body, keeping BenchmarkDotNet's pilot stage and back-to-back invocations:

```csharp
[BenchmarkCategory("Metal", "Denoiser")]
public class DenoiserBenchmarks : MetalFixtureBenchmarks {
    [ParamsAllValues] public DenoiseWorkload Workload { get; init; }

    [GlobalSetup] public void PrepareAovs() => Prepare(MetalPassFixture.Alternating(Workload.Extent(), Workload.Pass(), seeds: [231u, 232u]));

    [Benchmark] public MTLCommandBufferStatus DenoiseGuidedHdr() => Fixture.RunNext();

    [GlobalCleanup] public void Cleanup() => VerifyAndDispose();
}
```

`MetalPassFixture.Alternating` builds one frame per seed, warms the pass, and records each digest, `RunNext` runs the next frame and reports its command buffers to `MetalGpuDiagnoser`, and `Extent` and `Pass` map a workload to its frame size and `PixelPass`.

Anti-patterns:

| [INDEX] | [ANTI_PATTERN]                                                  | [FIX]                                                                 |
| :-----: | :-------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Host time around `commit` and `waitUntilCompleted` as GPU time  | `GPUEndTime - GPUStartTime` or commit feedback into `gpu_ns`          |
|  [02]   | One warm run before measuring                                   | Back-to-back submission until `gpu_ns` windows agree                  |
|  [03]   | Commit, wait, commit per iteration                              | 2 commits in flight with ordered, non-overlapping intervals           |
|  [04]   | Unordered Metal 4 commits in flight timed one by one            | Queue barrier per commit, or batch span over commit count             |
|  [05]   | `[IterationSetup]` or a paused CPU reset between GPU iterations | Alternating prebuilt inputs or a GPU reset in the same command buffer |
|  [06]   | Sum of `GPUEndTime - GPUStartTime` over overlapping buffers     | Latest end minus earliest start of the submission                     |
|  [07]   | `kernelStartTime` interval named kernel or submit time          | `schedule_ns`                                                         |
|  [08]   | Precise per-pass timestamps inside the gated case               | Separate pass timing case, gated case unmeasured                      |
|  [09]   | GPU resolve of a counter heap inside the timed command buffer   | CPU `resolveCounterRange:` after feedback                             |
|  [10]   | Same input every iteration through a digest-keyed pass cache    | Alternating inputs and a cache miss assertion                         |
|  [11]   | GPU time as a mean-only diagnoser metric                        | One raw `gpu_ns` sample per actual iteration                          |
|  [12]   | Compile or residency paging in the timed region                 | Setup compile and `requestResidency`, cold compile cases apart        |
|  [13]   | Cold compile case reusing one constant value across runs        | Function constant value unique to the run                             |
|  [14]   | One resolution or one path count                                | Sweep with a small size and `Complexity(oN)`                          |
|  [15]   | Baseline keyed by `MTLDevice.name` alone                        | `gpu` from `MTLDevice.name` with `gpu-core-count`                     |
|  [16]   | Measured run with validation, capture, or HUD variables set     | Executor refuses the run                                              |
|  [17]   | Metal case run on a hosted runner                               | `metadata.host = "metal"` and a `MTLGPUFamilyMetal4` check            |

## [07]-[RASM_TARGETS]

Existing suites and libraries hold defects the rebuild removes, at paths under `tests/`, `libs/`, and `products/developer/nx/`:

| [INDEX] | [FILE]                                | [DEFECT]                                                                           |
| :-----: | :------------------------------------ | :--------------------------------------------------------------------------------- |
|  [01]   | `cpp/graphics/denoising/main.mm`      | Paused CPU copy of each input between cold-commit iterations idles the GPU         |
|  [02]   | `cpp/graphics/denoising/main.mm`      | `kernel_submit_ms` names scheduling, and GPU seconds sum over overlapping buffers  |
|  [03]   | `cpp/metal/compute_harness.mm`        | `MTLCommandQueue` alone, timing Swift's Metal 4 kernels on another queue           |
|  [04]   | `MetalBenchmarks.swift`               | `gpuTime` exports untimed, so the gate reads a count without the noise floor       |
|  [05]   | `MetalBenchmarks.swift`               | Default `warmupIterations` of 1 and one input frame per surface                    |
|  [06]   | `MetalGpuDiagnoser.cs`                | Mean GPU and kernel ms per case reach the gate as one-sample ceilings              |
|  [07]   | `MetalGpuDiagnoser.cs`                | `MetalKernelMs` legend says kernel execution for `kernelEndTime - kernelStartTime` |
|  [08]   | `DenoiserBenchmarks.cs`               | `[IterationSetup]` forces one invocation per iteration with host work between      |
|  [09]   | `ReadBackAndBakeBenchmarks.cs`        | `[IterationSetup]` forces one invocation per iteration with host work between      |
|  [10]   | `BenchmarkConfigs.cs`                 | `MetalInProcess` inherits warmup count 0, with a fixture warmed by one pass        |
|  [11]   | `Rendering/TimestampPrimer.swift`     | `PassMeasurements` creates a heap per measured submit, bypassing `CounterHeapPool` |
|  [12]   | `{cpp,swift,dotnet}/executors/bench/` | No executor passes `gpu` to `BenchGate.open`, so baselines key without the GPU     |
|  [13]   | Same executors                        | No executor refuses validation or capture variables in a measured run              |

C++ cases in `tests/benchmarks/cpp/graphics/`:

| [INDEX] | [FILE]                   | [CASE]                                   | [MEASURES]                                                        |
| :-----: | :----------------------- | :--------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | `bandwidth/copy.mm`      | `bandwidth/copy`                         | Attainable `bytes_per_second` past the system level cache         |
|  [02]   | `denoising/execute.mm`   | `denoising/execute/{fast,balanced}`      | `rasm_metal_denoiser_execute` `gpu_ns` per resolution             |
|  [03]   | `denoising/execute.mm`   | `denoising/commit/{fast,balanced}`       | `encode_ns` and `schedule_ns` of the same request                 |
|  [04]   | `denoising/frames.mm`    | `denoising/pipelined/frames:2`           | `wall_ns` with 2 frames in flight                                 |
|  [05]   | `imaging/convolution.mm` | `imaging/convolution/{3x3,5x5,9x9}`      | `convolution` kernel, direct reads against threadgroup tile loads |
|  [06]   | `imaging/statistics.mm`  | `imaging/histogram/{natural,flat}`       | `histogram_accumulate` under atomic contention                    |
|  [07]   | `imaging/statistics.mm`  | `imaging/luminance_samples`              | Reduction `bytes_per_second` against `bandwidth/copy`             |
|  [08]   | `imaging/sorting.mm`     | `imaging/spans/{random,sorted,reversed}` | `spans` and `normal_scores` over row orders                       |
|  [09]   | `imaging/bokeh.mm`       | `imaging/bokeh_gather/radius:{4,16,48}`  | Gather cost against radius                                        |
|  [10]   | `imaging/kuwahara.mm`    | `imaging/kuwahara/{quadrants,sectors}`   | Anisotropic `kuwahara_sectors` against `kuwahara_quadrants`       |
|  [11]   | `imaging/bloom.mm`       | `imaging/bloom/levels:{4,8}`             | `bloom_downsample` and `bloom_merge` pyramid depth                |

Swift cases:

| [INDEX] | [TARGET]              | [CASE]                                | [MEASURES]                                                             |
| :-----: | :-------------------- | :------------------------------------ | :--------------------------------------------------------------------- |
|  [01]   | `RenderingBenchmarks` | `Renderer.run` with `Pass.vector`     | Vector pass `gpu_ns` by path count, fill rule, resolution              |
|  [02]   | `RenderingBenchmarks` | `VectorGeometry.buildScene`           | CPU scene build by path count                                          |
|  [03]   | `RenderingBenchmarks` | `PipelineLibrary.computePipeline`     | Cold compile, `MTL4Archive` lookup, and in-process hit as tagged cases |
|  [04]   | `RenderingBenchmarks` | `FrameRing.submit`                    | `encode_ns` of a fixed graph by pass count                             |
|  [05]   | `RenderingBenchmarks` | `Renderer.submit`                     | `pass_<label>_ns` with `measurePasses: true`, pass timing case         |
|  [06]   | `RenderingBenchmarks` | `Pass.upscale`                        | MetalFX spatial and temporal scaler `gpu_ns` by input and output size  |
|  [07]   | `RenderingBenchmarks` | `Pass.model`                          | Machine learning pass `gpu_ns` by tensor size                          |
|  [08]   | `EffectsBenchmarks`   | `ComputeEffect.encode`                | `GlassEffect` and blurs by resolution, Gaussian against dual Kawase    |
|  [09]   | `EffectsBenchmarks`   | `FieldImageEffect.signedDistance`     | `field_jump_flood` passes, logarithmic in resolution                   |
|  [10]   | `EffectsBenchmarks`   | `FieldImageEffect.radiance`           | `field_radiance_trace`, `merge`, `resolve` by `maximumLevels`          |
|  [11]   | `EffectsBenchmarks`   | `FieldSimulation.fluid`               | `field_fluid_pressure` iterations per frame                            |
|  [12]   | `EffectsBenchmarks`   | `FieldEffect.reactionDiffusion`       | `field_reaction_diffusion` steps per frame                             |
|  [13]   | `EffectsBenchmarks`   | `ParticleEffect.simulation`           | `particle_step` and `SpatialCellIndex` sort by particle count          |
|  [14]   | `EffectsBenchmarks`   | `ViewportSplats.draw`                 | `viewport_splat_keys` and `descending_key_sort` by splat count         |
|  [15]   | `EffectsBenchmarks`   | `ViewportVisibility.ambientOcclusion` | `viewport_ambient_occlusion` and `viewport_occlusion_filter`           |
|  [16]   | `EffectsBenchmarks`   | `SurfaceLumaSensor.measureLuminance`  | `wall_ns` of the luma reduction and readback a surface waits on        |

.NET cases in the `Rasm.Metal` benchmark project:

| [INDEX] | [FILE]                           | [CASE]                                          | [MEASURES]                                      |
| :-----: | :------------------------------- | :---------------------------------------------- | :---------------------------------------------- |
|  [01]   | `PassGraphBenchmarks.cs`         | `EncodeAndRunDag`, `ReuseCachedTextures`        | `TexturePool` reuse, `gpu_allocated_bytes` at 0 |
|  [02]   | `ComputeFusionBenchmarks.cs`     | `RunFusedColorPipeline`                         | Fused color passes against their unfused graph  |
|  [03]   | `ComputeFusionBenchmarks.cs`     | `MeasureHistogramAndWhiteLevel`                 | Histogram and white level passes with readback  |
|  [04]   | `ComputeFusionBenchmarks.cs`     | `ComparePsnrAndNrmse`                           | Image comparison passes with readback           |
|  [05]   | `FourierAndSortingBenchmarks.cs` | `FourierConvolution`, `SortRowsByChannel`       | Convolution by kernel size, sorts by row order  |
|  [06]   | `OpticalFilterBenchmarks.cs`     | `EncodeAndRunFilter`                            | MPS optical filters by resolution               |
|  [07]   | `DenoiserBenchmarks.cs`          | `DenoiseGuidedHdr`                              | OIDN denoise by resolution and quality          |
|  [08]   | `MetalFxBenchmarks.cs`           | `SpatialUpscale`, `TemporalUpscale`             | MetalFX scalers through `ScalerCache`           |
|  [09]   | `PipelineCacheBenchmarks.cs`     | `CompileCold`, `LookupCached`                   | `PipelineCache` and `GraphCache` creation       |
|  [10]   | `ReadBackAndBakeBenchmarks.cs`   | `ReadBackCachedRenderedFrame`, `Bake3dLutOnGpu` | Readback, LUT bake by lattice size              |

Reasons the set holds:
- Kernel cases in C++ locate a regression in one shader, and pass graph cases in Swift and .NET catch encoding, barrier, and residency cost
- `bandwidth/copy` gives every `bytes_per_second` a device ceiling, so a bandwidth-bound kernel reports its fraction of attainable bandwidth
- Field, particle, and splat effects run every frame of interactive surfaces, and their iteration counts scale cost linearly
- Compile cases keep compile cost visible after setup removes it from every other case
- `SurfaceLumaSensor` blocks a surface on a GPU readback, so its host latency decides frame pacing where `gpu_ns` stays small

## [08]-[SOURCES]

Rasm:
- `libs/swift/graphics/Rendering/{FrameRing,TimestampPrimer,Renderer,PassGraph,PipelineLibrary,ResidencyLedger,GPUCapture}.swift`
- `libs/dotnet/graphics/Rasm.Metal/PassEncoder.cs`, `tests/support/dotnet/Rasm.Benchmarking/{MetalGpuDiagnoser,BenchmarkConfigs}.cs`
- `cpp/graphics/denoising/main.mm`, `tests/support/cpp/bench/runner.hpp`, `cpp/metal/compute_harness.mm`
- `{cpp,swift,dotnet}/executors/bench/`, `libs/typescript/developer/nx/benchmark/{gate,policy,suite}.ts`
- `.github/workflows/host-tests.yml`, `.github/ci.jq`, `tests/Directory.Build.targets`

Metal SDK headers (`MacOSX.sdk/System/Library/Frameworks/Metal.framework/Headers`):
- `MTL4Counters.h`, `MTL4CommandBuffer.h`, `MTL4CommandEncoder.h`, `MTL4ComputeCommandEncoder.h`, `MTL4RenderCommandEncoder.h`
- `MTL4CommitFeedback.h`, `MTL4CommandQueue.h`, `MTL4Compiler.h`, `MTL4Archive.h`, `MTLResidencySet.h`
- `MTLCounters.h`, `MTLCommandBuffer.h`, `MTLDevice.h`, `MTLCaptureManager.h`, Foundation `NSProcessInfo.h`

Apple documentation:
- `MTL4CounterHeap`: https://developer.apple.com/documentation/metal/mtl4counterheap
- `MTL4TimestampGranularity`: https://developer.apple.com/documentation/metal/mtl4timestampgranularity
- `MTL4CommitFeedback`: https://developer.apple.com/documentation/metal/mtl4commitfeedback
- Sampling GPU data into counter sample buffers: https://developer.apple.com/documentation/metal/sampling-gpu-data-into-counter-sample-buffers
- GPU counters and counter sample buffers: https://developer.apple.com/documentation/metal/gpu-counters-and-counter-sample-buffers

Projects:
- `ml-explore/mlx` `benchmarks/cpp/time_utils.h`, `benchmarks/python/time_utils.py`
- `ggml-org/llama.cpp` `tests/test-backend-ops.cpp`, `tools/llama-bench/llama-bench.cpp`, `.github/workflows/build-apple.yml`
- `google/filament` `filament/backend/src/metal/MetalTimerQuery.mm`, `filament/benchmark/`
- `bkaradzic/bgfx` `src/renderer_mtl.cpp` (`TimerQueryMtl`)
- `Tencent/ncnn` `benchmark/benchncnn.cpp`
- `philipturner/metal-benchmarks` `InstructionThroughput/MainFile.swift`
- `ordo-one/package-benchmark` `Sources/Benchmark/{Benchmark,BenchmarkMetric,BenchmarkResult,Statistics}.swift`, `BenchmarkTool+Export.swift`
- `kornia/kornia` issue 6390 with its paravirtual family probe, `JuliaGNI/GeometricSolvers.jl` issue 34
