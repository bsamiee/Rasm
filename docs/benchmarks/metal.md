# [METAL_BENCHMARKS]

Guide to benchmarks of GPU work Rasm encodes through Metal on Apple silicon, in the C++, Swift, and .NET suites.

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

Cases that compare hosts run the same work in each: the color-grade case applies one chain, `unpremultiply` -> `primary` -> `gamut_compression` -> `aces_fitted` -> `transfer_gamma` -> `premultiply`, in C++, Swift, and .NET alike

Runner members the GPU cases use:
- Google Benchmark: `UseManualTime` with `State::SetIterationTime(seconds)`, so `real_time`, rates, and `MinTime` read GPU time
- Google Benchmark: `ArgNames` for width and height, `Complexity(oN)` over pixels, `SkipWithError` for a refused device or buffer
- Swift: `BenchmarkMetric.custom(name, polarity:, useScalingFactor:)` in `Configuration.metrics`, filled by `benchmark.measurement(metric, Int)`
- Swift: `setup` and `teardown` closures run once around warmup and iterations, and `startMeasurement` excludes a preamble
- Swift: `--format histogramSamples` exports an HDR histogram of 3 significant digits per metric, sorted by value
- BenchmarkDotNet: `InProcessEmitToolchain` with `ExecuteOnSeparateThread = false`, keeping Metal objects in the benchmark process
- BenchmarkDotNet: `IInProcessDiagnoser` with `BenchmarkSignal.BeforeActualRun` and `AfterActualRun`, which bracket the actual stage the gate reads

Rejected:

| [INDEX] | [CANDIDATE]                                 | [REASON]                                                                         |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------------------- |
|  [01]   | Hand-written timing loops                   | Mean or min of a fixed count after a fixed warmup, no samples for a rank test    |
|  [02]   | Project-specific benchmark runners          | Restates repetitions, statistics, and export a host runner supplies              |
|  [03]   | `MTLCounterSampleBuffer`                    | MPS, Core Image, and OIDN encode their own passes, Rasm passes use counter heaps |
|  [04]   | Counter sets beyond `timestamp`             | Apple GPUs list `timestamp` alone, with one counter `GPUTimestamp`               |
|  [05]   | `metal-cpp`                                 | Manual reference counting over the API Objective-C++ calls under ARC             |
|  [06]   | XCTest `measure(metrics:)`                  | No GPU metric and no raw sample export for the gate                              |
|  [07]   | `package-benchmark` baselines               | Second baseline store beside `tests/benchmarks/baselines/`                       |
|  [08]   | `MTL_HUD_ENABLED=1`, `powermetrics` samples | Interactive or root-only sampling per interval, no per-iteration sample          |

## [02]-[LAYOUT]

Metal cases sit in the suite of the host language encoding the work, at the path its spec gives, and reach shaders through the dispatching library:

| [INDEX] | [HOST] | [SUITE]                                           | [GPU_SUPPORT]                                                    |
| :-----: | :----- | :------------------------------------------------ | :--------------------------------------------------------------- |
|  [01]   | C++    | `tests/benchmarks/cpp/graphics/<suite>/`          | `tests/support/cpp/metal/` harness, `bench::measure_gpu`         |
|  [02]   | Swift  | `tests/benchmarks/swift/metal/` `MetalBenchmarks` | `tests/support/swift/BenchmarkSupport/`, `BenchmarkMetric.gpuNs` |
|  [03]   | .NET   | `Rasm.Metal` benchmark project                    | `tests/support/dotnet/Rasm.Benchmarking/MetalGpuDiagnoser.cs`    |

Layout rules:
- Swift GPU suites share one executable target, which warms one renderer, and each suite file holds one area of the libraries
- C++ suites name the library area (`imaging`, `denoising`), and each `.mm` file holds the cases of one kernel family
- .NET files take the name of the type under test, and categories hold `Metal` with the subject
- C++ kernel cases encode on the queue type their production caller uses, `MTL4CommandQueue` or `MTLCommandQueue`

Case names state the subject and its variant, parameters stay parameters:

| [INDEX] | [HOST] | [NAME]                                 | [PARAMETERS]                             |
| :-----: | :----- | :------------------------------------- | :--------------------------------------- |
|  [01]   | C++    | `imaging/optics/convolution_tiled/5x5` | `ArgNames({"width", "height"})`          |
|  [02]   | Swift  | `GlassEffect.encode`                   | Tags `variant`, `resolution`             |
|  [03]   | .NET   | `DenoiserBenchmarks.DenoiseGuidedHdr`  | `[ParamsAllValues]` over a workload enum |

Metal metrics take `docs/benchmarks/gate.md` names and classes in every host:

| [INDEX] | [METRIC]                              | [QUANTITY]                                                           | [CLASS] |
| :-----: | :------------------------------------ | :------------------------------------------------------------------- | :------ |
|  [01]   | `gpu_ns`                              | GPU interval of one iteration's submission, `real_time` in C++       | Timing  |
|  [02]   | `encode_ns`                           | Host time from the first encode call to the return of `commit`       | Timing  |
|  [03]   | `schedule_ns`                         | `kernelEndTime - kernelStartTime` of `MTLCommandBuffer`              | Timing  |
|  [04]   | `wall_ns`                             | Host time from encode to observed completion                         | Timing  |
|  [05]   | `cpu_wait_ns`                         | Host time blocked from the return of `commit` to observed completion | Timing  |
|  [06]   | `gpu_stall_ns`                        | GPU idle time between consecutive command buffers or commits         | Timing  |
|  [07]   | `pass_<label>_ns`, `stage_<label>_ns` | Counter heap interval of one pass or stage, timing cases alone       | Timing  |
|  [08]   | `gpu_allocated_bytes`                 | Growth of `MTLDevice.currentAllocatedSize` across the measured loop  | Exact   |

Rates go to run context and never gate: `bytes_per_second` divides analytic bytes read and written by `gpu_ns`, and `mpix_per_sec` divides output pixels by it.

## [03]-[WORKLOADS]

Inputs are frames and scenes at production sizes, built in setup from seeded generators (`Deterministic_lcg`, `ProceduralFixtures`, `DeterministicInputs`):
- Resolutions cover 512x512 for fixed cost, 1920x1080, and 3840x2160, and `Complexity(oN)` over pixels separates fixed from per-pixel cost
- Data-dependent kernels sweep their driver: path count and fill rule for vector fill, radius for bokeh gather, particle count for `particle_step`
- Content distributions follow the kernel's sensitivity: a flat image puts every histogram atomic on one bin, sorted rows are a sort's best case
- Working sets span the system level cache size, so one case reads from cache and one from DRAM, and `bytes_per_second` shows which bound holds
- Function constants and uniforms take the values production passes, as pipeline creation folds constants and deletes branches

Compilation stays out of every timed region:
- Pipelines compile in setup through the production library, as a renderer compiling on first submission otherwise times the compile
- Metal keeps compiled libraries and pipelines in a system shader cache across processes, and a process reuses pipelines it created
- Compile cost cases live in the Swift suite beside `PipelineLibrary`, the production compile path, starting with `Pipeline.compileCold`
- Cold compile cases pass a function constant value unique to the run, which forces specialization and back-end compilation past both caches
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
- Pass graphs caching by content digest receive alternating inputs, and the oracle checks the run missed the cache

Dead work and correctness:
- GPU drivers run every encoded dispatch, so elimination risk sits in the encoding: a zero grid, an early return, a failed pipeline, or a cache hit
- After timing, use `DigestValidator` or `verify_oracle` to require finite, non-uniform pixels matching the warmup digest
- .NET local tone checks alpha exactly and each RGB channel with `abs(actual - expected) <= 1e-5 * max(1, abs(expected))`
- Parallel sums in the tone grid can round differently
- Command buffer status `Completed` or a nil feedback `error`, a nonzero start, and an end at or past the start hold for every sample
- Folds whose self call stays a recursion in AIR take a GPU stack frame per element, so a case passes at small sizes
- Their largest size fails within a second with `MTL4CommandQueueErrorDomain` 1 (timeout), and `MTL_SHADER_VALIDATION=1` names the function

Samples come from per-iteration GPU intervals:
- C++ cases record one iteration-mean GPU time per repetition, and each invocation's median is one round
- Swift cases record one `gpu_ns` per iteration under `maxDuration` and `maxIterations`
- .NET cases take one `gpu_ns` per BenchmarkDotNet actual iteration, matching the count of the wall series
- Iterations span at least 1000 GPU timestamp ticks (`MTLDevice.queryTimestampFrequency`), which holds tick quantization under 0.1%

Measured runs refuse validation (`MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION`) and capture (`MTL_CAPTURE_ENABLED`, `MTL_HUD_ENABLED`) variables. Power, thermal, and GPU identity conditions are gate.md's.

Other noise sources on the measuring Mac:
- WindowServer, displays, and every app in the login session share the GPU with the self-hosted runner, and `powermetrics` shows their residency
- CPU work in the same process or system competes for DRAM bandwidth with bandwidth-bound kernels on unified memory
- Linux hosts hold no Metal device, so Metal cases build and run on macOS alone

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
- `MTL4CommitOptions.addFeedbackHandler:` reports one interval per `commit:count:options:`
- Feedback intervals match command buffer timestamps at the commit's first and last command within microseconds
- Metal 4 queues run consecutive commits concurrently unless a queue barrier (`barrierAfterQueueStages:beforeStages:`) orders them
- Overlapping commits stretch each feedback interval, and a case with commits in flight fails when a start precedes the previous end
- Throughput cases that let commits overlap report latest end minus earliest start over the batch, divided by its commit count
- Overlapping `MTLCommandBuffer`s of one submission take the span from earliest start to latest end, as a sum counts overlap twice
- `kernelStartTime` is the host time the CPU begins to schedule the command buffer, so `schedule_ns` names driver scheduling, not kernel execution

Counter heap rules:
- `MTL4CounterHeapDescriptor` of type `MTL4CounterHeapTypeTimestamp` creates the heap, and `sizeOfCounterHeapEntry:` sizes each GPU-resolved entry
- Heaps hold a device-limited entry count, and creation past the limit fails with `MTLTimestampCounterHeapDomain` error 1
- `MTL4CommandBuffer.writeTimestampIntoHeap:atIndex:` writes after prior work in the command buffer completes, and later work can start before it
- `MTL4ComputeCommandEncoder.writeTimestampWithGranularity:intoHeap:atIndex:` and the render form `...afterStage:...` write inside an encoder
- Ticks divide by `queryTimestampFrequency`, and `invalidateCounterRange:` before reuse makes unwritten entries resolve to 0
- Bracketing timestamps record completion boundaries, so overlapping passes produce intervals that do not sum to `gpu_ns`

Timestamp granularity with a timestamp before each dispatch of one compute encoder:

| [INDEX] | [GRANULARITY]                     | [WRITTEN_ENTRIES]                                     | [COST]                          |
| :-----: | :-------------------------------- | :---------------------------------------------------- | :------------------------------ |
|  [01]   | `MTL4TimestampGranularityRelaxed` | Encoder start, then encoder end, later entries left 0 | No change to the encoder        |
|  [02]   | `MTL4TimestampGranularityPrecise` | One distinct tick per dispatch boundary               | Encoder splits, longer `gpu_ns` |
|  [03]   | Command buffer timestamp          | Completion of all prior work in the command buffer    | Ends the open encoder           |

Resolve rules:
- `resolveCounterRange:` resolves on the CPU after completion into a new `NSData` of tightly packed `MTL4TimestampHeapEntry` tick values
- `resolveCounterHeap:withRange:intoBuffer:waitFence:updateFence:` encodes a resolve at `MTLStageBlit`, which adds a blit to the timed command buffer
- Timed cases resolve on the CPU after waiting on an `MTLSharedEvent` signalled after the counter writes, keeping the resolve out of `gpu_ns`
- GPU resolves run in an untimed command buffer
- Heap creation costs microseconds of host time, so pass timing cases take heaps from a pool in place of one heap per submission

Counter sampling granularity follows the GPU's rendering model:
- Apple GPUs render tile-based and defer fragments, and Apple documents stage boundary sampling for Apple silicon in place of command boundaries
- `Apple9` GPUs list counter set `timestamp` alone, holding `GPUTimestamp`, and sample at `MTLCounterSamplingPointAtStageBoundary` alone
- Precise granularity reaches dispatch boundaries on Apple GPUs by splitting encoders at stage boundaries, which the cost column above shows
- Cases query `counterSets` and `supportsCounterSampling:` on the device they run on, and a case needing a missing counter set skips with a reason

Per-pass timing changes the work it measures, so it runs as its own case:
- Pass timing encodes each pass alone between command buffer timestamps, and the unmeasured path batches dispatches
- Gated cases measure `gpu_ns` of the unmeasured graph, and pass timing cases (`pass_<label>_ns`) name the pass a regression sits in
- Relaxed timestamps that resolve to 0 or repeat mark a merged boundary, which the tick reader drops
- Resolved values of 0 for a pass that ran fail the case in place of counting the sample

Derived throughput, recorded as run context, compares a kernel with the device:
- `bytes_per_second` divides the bytes a kernel must read and write once by `gpu_ns`
- `imaging/copy` measures a streaming copy over a working set past the system level cache, giving the attainable bandwidth of the same device
- Compute-bound kernels report `items_per_second` over their operation count

Occupancy and register pressure come from the compiled pipeline and the GPU tools, outside the gate:
- `maxTotalThreadsPerThreadgroup` of a compute pipeline drops when its registers exceed the budget, beside `staticThreadgroupMemoryLength`
- Cases write both values into run context (`AddCustomContext`, tags, a BenchmarkDotNet column), where a change explains a `gpu_ns` regression
- `pipeline_binary_bytes` gates native code size per unspecialized kernel and visible function of a built Swift library, with no GPU run
- Code size shows a merged algorithm or a precise math routine, never iteration counts, reads per pixel, formats, or work per thread
- Faster kernels can grow (sorts over SIMD-groups, tiled reads), so a size finding asks for a timing before its baseline update
- `graphics-compiler-spill-events` rows name kernels the compiler spilled, and `xcrun metal-tt` with `metal-objdump` shows the lowered code
- C++ cases report `max_threads_per_threadgroup` and `occupancy_ratio` as the lowest over the pipelines of their graph
- Kernels declaring `required_threads_per_threadgroup(32, 1, 1)` (vector tile bins) set both for every case encoding them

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
- Encoding allocations read `alloc_count` and `alloc_bytes` from `MemoryDiagnoser`, Swift mode `counted`, or the `rasm-bench` interposer
- `encode_ns` isolates argument table, residency, and barrier encoding, which grows with pass count where `gpu_ns` does not

Diagnosis traces explain a regression the gate found and never feed it, as instrumentation changes timing:
- `xcrun xctrace record --template 'Metal System Trace' --output <trace> --launch -- <benchmark> <filter>` records one case
- `xctrace export --input <trace> --xpath '/trace-toc/run[@number="1"]/data/table[@schema="<schema>"]'` reads one table as XML
- `metal-gpu-intervals` holds per-encoder GPU intervals, and `gpu-performance-state-intervals` the GPU performance state across the run
- `device-thermal-state-intervals`, `metal-current-allocated-size`, and `metal-residency-set-interval` show thermal state, allocation, and residency
- `--instrument 'Metal GPU Counters'` records `gpu-counter-value` rows for the counters above
- `sudo powermetrics --samplers gpu_power -i <ms>` prints GPU active frequency residency and software performance state per interval
- Xcode GPU capture of one iteration (`MTLCaptureDestinationGPUTraceDocument`) shows shader cost per line and pipeline statistics

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

Each host's Nx executor runs its runner, decodes the raw export into one `Suite`, and applies the shared gate, and `nx bench <project> -c paired` decides every Metal timing series:

| [INDEX] | [HOST] | [EXPORT]                              | [GPU_SERIES]                                    | [ROUND]                       |
| :-----: | :----- | :------------------------------------ | :---------------------------------------------- | :---------------------------- |
|  [01]   | C++    | Google Benchmark JSON repetition rows | `real_time` of a `/manual_time` run -> `gpu_ns` | Invocation, repetition median |
|  [02]   | Swift  | `histogramSamples` TSV per metric     | Custom metric `gpu_ns`, decoded as nanoseconds  | One `timed` process per side  |
|  [03]   | .NET   | Full JSON `Actual` `Workload` rows    | `MetalGpuDiagnoser` raw samples -> `gpu_ns`     | One host session per side     |

Paired GPU runs:
- Each round starts a fresh process or host session, so warmup until `gpu_ns` windows agree runs in every round
- Pair counts follow gate.md [03], m counting every `*_ns` series of the project
- Default `nx bench` compares `gpu_allocated_bytes` alone against the stored baseline, as every other Metal series is timing

Host selection:
- Metal benchmark projects take tag `bench:host` and `metadata.host = "metal"` from a shader target, `BenchHost`, or a hosted executable
- `BenchHost` `metal` sets `BENCH_PROFILE=metal`, selecting `MetalInProcess`: same-thread in-process toolchain and `MetalGpuDiagnoser`
- Cases require `supportsFamily(MTLGPUFamilyMetal4)` before creating a queue, and a device lacking it skips the case, which the gate refuses
- Measured runs happen in the owner's login session, one project at a time, with no other GPU benchmark or capture running

Runners per configuration:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                               |
| :-----: | :---------------------------- | :------------------------------------------------------------- |
|  [01]   | Owner's Mac (`macbook-hosts`) | `paired` for timing series, default for `gpu_allocated_bytes`  |
|  [02]   | Hosted `xcode-27`             | None, as `Apple Paravirtual device` lacks `MTLGPUFamilyMetal4` |

## [06]-[PATTERNS]

C++ cases register through `sized`, which names width, height, and each parameter axis, and sets `UseManualTime()` and `Complexity(oN)`. Each case hands `run_workload` a `Gpu_workload` of alternating frames. `measure_frames` compiles every frame, checks bindings against pipeline reflection, and commits each command alone for a reference digest per frame, and frames must differ. `Gpu_session` then warms until consecutive GPU timing windows agree, groups short frames into submissions with 2 commits in flight, and records GPU seconds per frame. The last readback must match its frame's reference digest.

Swift cases register through `registerEffect` or `registerMetalWorkload` and record `gpu_ns` from the commit feedback of each iteration in the `timed` mode of `docs/benchmarks/swift.md`:

```swift
registerEffect("GlassEffect.encode", tags: variantTags(of: effect), resolutions: Resolution.sweep) { _ throws(RenderingError) in effect }
```

`PipelinedSession` opens a triple `FrameRing` on the shared renderer, requests residency of the case's allocations, and digests both frames, which must differ. It warms until medians of 8 samples agree within 5%, and each iteration submits the next frame before it awaits the commit before it. Iterations record `gpu_ns`, `encode_ns`, `gpu_allocated_bytes`, `gpu_bytes`, and `gpu_passes`, and teardown requires the last frame to match its warmup digest unless the case `evolves`. `prepareOnGPU` runs setup passes (pyramids, lookup tables, sorts) once outside the measured loop.

.NET cases prepare their inputs in `FramePassBenchmarks.Start`. The [frame ring](../../tests/benchmarks/dotnet/graphics/Rasm.Metal/FramePassBenchmarks.cs) primes the cache before recording each frame's output and command buffer segments. `Submit` advances the ring inside the benchmark body so BenchmarkDotNet can run consecutive invocations. `Verify` waits for the last submission and checks each output before releasing the textures.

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
|  [09]   | GPU resolve of a counter heap inside the timed command buffer   | CPU `resolveCounterRange:` after an `MTLSharedEvent` wait             |
|  [10]   | Same input every iteration through a digest-keyed pass cache    | Alternating inputs and a cache miss assertion                         |
|  [11]   | GPU time as a mean-only diagnoser metric                        | One raw `gpu_ns` sample per actual iteration                          |
|  [12]   | Compile or residency paging in the timed region                 | Setup compile and `requestResidency`, cold compile cases apart        |
|  [13]   | Cold compile case reusing one constant value across runs        | Function constant value unique to the run                             |
|  [14]   | One resolution or one path count                                | Sweep with a small size and `Complexity(oN)`                          |
|  [15]   | Measured run with validation, capture, or HUD variables set     | Executor refuses the run                                              |
|  [16]   | Metal case run on a hosted runner                               | `metadata.host = "metal"` and a `MTLGPUFamilyMetal4` check            |
