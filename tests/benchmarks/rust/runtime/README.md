# [RUNTIME_BENCHMARKS]

Timing targets (`telemetry`, `cli`, `process`) run without allocation hooks. The `alloc` and `counters` targets run the same workloads and use the same case identifiers. Inputs and reference digests are prepared outside the measurements; observed output is independently checked before and after each measured series.

| [INDEX] | [CASE]                | [DIMENSIONS]                                                                                                   |
| :-----: | :-------------------- | :------------------------------------------------------------------------------------------------------------- |
|  [01]   | Disabled span/event   | 10,000 / 1,000,000 pairs                                                                                       |
|  [02]   | Structured JSON       | 128 / 2,048 events; plain INFO vs WARN inside spans with escaped Unicode fields                                |
|  [03]   | Batched OTLP protobuf | 512 / 10,000 spans; 128-span vs 1,024-span bursts, plain vs warning-bearing spans                              |
|  [04]   | Augmented CLI         | 8 / 128 repeated sheet and definition arguments; simple vs complex Unicode arguments with 2 / 8 settings paths |
|  [05]   | Layered settings      | 8 / 128 jobs; 2 / 8 files with sparse vs repeated nested overrides                                             |
|  [06]   | Spawn, reap, echo     | 1 / 8 parallel children; 4 KiB / 256 KiB transfers through a 4 KiB buffer                                      |

[VERIFIED_OUTPUT]:
- Disabled span/event: every span disabled under an installed JSON logging subscriber with an INFO filter
  - Neither event nor span evaluates the supplied field
- Structured JSON: decoded record body, scope, severity, resource and typed fields
- Batched OTLP protobuf: decoded protobuf resource and instrumentation scope, span IDs/times, sequence, route, span event and byte count
- Augmented CLI: typed subcommand, global arguments, paths and repeated values
- Layered settings: decoded, recursively merged settings, including preserved and replaced fields
- Spawn, reap, echo: successful exit, complete drained output and distinct deterministic payload digest for each child

Native allocation accounting rejects every retained allocation and enforces zero allocations on the disabled tracing hot path. Each process and layered-settings fixture owns a Tokio runtime prepared outside the timed and native measurement scopes. Process allocation runs warm the selected concurrency matrix before sampling, so initial process-wide runtime state is established outside the measurements; subsequent allocation changes remain gated. Counter measurements include the parent runtime but not child CPU work. The macOS interactive QoS request is a scheduling hint, not a P-core residency assertion.

Telemetry's OTLP workload uses the production `Providers::new` batch processor, tracing layer, and OpenTelemetry's OTLP resource/scope transformation and protobuf encoder. Its exporter terminates at an in-memory sink, not a remote collector; a bounded flush at each burst prevents dropped spans from being interpreted as speedup. Each batch session owns and shuts down its provider, joining the exporter worker inside the measurement rather than allowing its asynchronous allocations to cross sample boundaries. Timing excludes fixture construction and digest decoding. The CLI benchmarks declare environment-backed arguments and use explicit command-line values to keep parsing deterministic independent of the invoking shell; they do not benchmark environment-only precedence in isolation. The settings workload includes real file reads; fixtures are removed on drop.
