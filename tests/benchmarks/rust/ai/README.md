# [AI_BENCHMARKS]

Criterion, the dedicated counting allocator, and native counters share one workload registry:

| [INDEX] | [TARGET] | [MEASURED_OPERATION]                                                                                        |
| :-----: | :------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | `mcp`    | Loopback HTTP/2 Streamable HTTP traffic through the public `rasm-mcp` routed hub                            |
|  [02]   | `muxer`  | Public CLI of the Cargo-built `mcp-muxer` binary, with the isolated echo fixture                            |
|  [03]   | `derang` | Public MCP stdio interface of the Cargo-built `derang` binary, against a mock DAP fixture bound to loopback |

[REGIMES]:
- `mcp`: `1` / `64` concurrent clients, 1 KiB / 1 MiB synthetic text, `tools/call` / `resources/read`, idle / busy workers at 64 clients
- `muxer`: `1` / `16` uniquely tagged stdio upstreams, 1,000 interleaved calls with at most 64 in flight
- `derang`: `100` / `1,000` interleaved breakpoint, stack-frame, and variable requests

Each sample includes runtime and transport setup, all requests, response validation, and teardown. It measures complete batches rather than warmed steady-state per-call latency. Timing reports carry Criterion throughput in completed requests per batch. The oracle independently derives expected bytes or result markers from the deterministic inputs; raw JSON-RPC IDs, client-specific echo payloads, exact resource bytes, tagged upstream identities and DAP sequences must agree.

Both native suites warm every selected workload before measuring any of them, then verify each case again before taking ten samples. This initializes process-wide library state outside the allocation and counter boundaries; every measured allocation sample still must retain zero bytes.

`mcp` runs both client and service in one benchmark process. The `muxer/driver/...` and `derang/driver/...` allocation and hardware-counter reports measure only the benchmark driver and in-process mock, not the executable artifacts or their child processes. Criterion wall time includes the actual executable's work. Do not interpret the instrumented metrics as muxer or derang server-side allocations or instructions.

Product workloads require supported local child-process execution and carry tag `bench:host`. Mock adapter represents synthetic state only and starts or attaches to no application process. Echo fixture accepts and returns text without executing commands. Muxer receives only the Cargo-built fixture's fixed executable and tag argument, bound to loopback. Benchmarks join child exits and runtime tasks, and temporary files sit under Cargo's benchmark scratch directory.
