# Runtime benchmarks

Timing targets (`telemetry`, `cli`, `process`) run without allocation hooks. The `alloc` and `counters` targets run the same workloads and use the same case identifiers. Inputs and reference digests are prepared outside the measurements; observed output is independently checked before and after each measured series.

| Case | Easy / Hard dimensions | Verified output |
| --- | --- | --- |
| Disabled span/event | 10,000 / 1,000,000 pairs | Every span disabled; neither event nor span evaluates the supplied field |
| Structured JSON | 128 / 2,048 events; plain INFO vs WARN inside spans with escaped Unicode fields | Decoded record body, scope, severity, resource and typed fields |
| Batched OTLP protobuf | 512 / 10,000 spans; 128-span vs 1,024-span bursts, plain vs warning-bearing spans | Decoded protobuf resource, span IDs/times, sequence, route, span event and byte count |
| Augmented CLI | 8 / 128 repeated sheet and definition arguments; simple vs complex Unicode arguments with 2 / 8 settings paths | Typed subcommand, global arguments, paths and repeated values |
| Layered settings | 8 / 128 jobs; 2 / 8 files with sparse vs repeated nested overrides | Decoded, recursively merged settings, including preserved and replaced fields |
| Spawn, reap, echo | 1 / 8 parallel children; 4 KiB / 256 KiB transfers through a 4 KiB buffer | Successful exit, complete drained output and original payload digest |

Native allocation accounting rejects every retained allocation and enforces zero allocations on the disabled tracing hot path. Counters use the support crate's host counters (process counters do not include child CPU work); timing measures the full spawn/reap round trip. The macOS interactive QoS request is a scheduling hint, not a P-core residency assertion.

Telemetry's OTLP workload uses the production `Providers::new` batch processor, tracing layer, and OpenTelemetry's OTLP resource/scope transformation and protobuf encoder. Its exporter terminates at an in-memory sink, not a remote collector; a bounded flush at each burst prevents dropped spans from being interpreted as speedup. Timing excludes fixture construction, provider setup, and digest decoding. The CLI benchmarks declare environment-backed arguments and use explicit command-line values to keep parsing deterministic independent of the invoking shell; they do not benchmark environment-only precedence in isolation. The settings workload includes real file reads; fixtures are removed on drop.
