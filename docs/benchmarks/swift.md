# [SWIFT_BENCHMARKS]

Swift suites under `tests/benchmarks/swift/` run `ordo-one/package-benchmark` through `BenchmarkSupport`. Use `docs/benchmarks/gate.md` for configurations, baselines, and metric names, and `docs/Swift.md` for manifests.

## [01]-[PACKAGES]

`ordo-one/malloc-interposer` counts allocations in the counted build alone. Rejected packages:

| [INDEX] | [PACKAGE]                           | [REASON]                                                   |
| :-----: | :---------------------------------- | :--------------------------------------------------------- |
|  [01]   | `apple/swift-collections-benchmark` | Time alone, no counts                                      |
|  [02]   | `XCTMetric`                         | Test plan refuses XCTest, and no metric counts allocations |
|  [03]   | Native thresholds and baselines     | Second baseline store                                      |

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

`@rasm/nx-swift` infers a project per benchmark executable, hosted on `metal` where it links Metal, and targets without `BenchmarkPlugin` run ungated:

| [INDEX] | [CONFIGURATION]   | [PHASES]                             |
| :-----: | :---------------- | :----------------------------------- |
|  [01]   | Default, `update` | `instructions`, then `counted`       |
|  [02]   | `paired`          | `timed`                              |
|  [03]   | `stacks`          | `counted` with `--allocation-stacks` |

| [INDEX] | [NATIVE]                                            | [METRIC]                                                | [PHASE]        |
| :-----: | :-------------------------------------------------- | :------------------------------------------------------ | :------------- |
|  [01]   | `instructions`                                      | Same name                                               | `instructions` |
|  [02]   | `mallocCountTotal`, `mallocBytesCount`              | `alloc_count`, `alloc_bytes`                            | `counted`      |
|  [03]   | `memoryLeakedBytes`                                 | `live_bytes`, with no growth tolerated                  | `counted`      |
|  [04]   | `retainCount`, `releaseCount`, `retainReleaseDelta` | `retain_count`, `release_count`, `retain_release_delta` | `counted`      |
|  [05]   | `wallClock`, `cpuTotal`                             | `wall_ns`, `cpu_ns`                                     | `timed`        |
|  [06]   | Custom GPU metrics                                  | `gpu_ns`, `encode_ns`, `gpu_*`, `pass_<label>_ns`       | Every phase    |

- Nx fails a run on a scaled export header, a missing or repeated metric, or a failure the benchmark output reports behind a clean exit
- `@rasm/nx-metal` infers `bench` for shader targets, gating `pipeline_binary_bytes` of each entry point in a built `.metallib` without a GPU run
- Profilers attach to a built executable started directly with `BENCHMARK_MODE` and `--filter`
