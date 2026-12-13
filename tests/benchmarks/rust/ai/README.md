# [AI_BENCHMARKS]

The workload registry is shared by Criterion, the dedicated counting allocator, and native counters.

| [INDEX] | [TARGET] | [REGIMES]                                                                                                                       | [MEASURED_OPERATION]                                                                                             |
| :-----: | :------- | :------------------------------------------------------------------------------------------------------------------------------ | :--------------------------------------------------------------------------------------------------------------- |
|  [01]   | `mcp`    | `1` / `64` concurrent clients; 1 KiB / 1 MiB synthetic text; `tools/call` / `resources/read`; idle / busy workers at 64 clients | Loopback HTTP/2 Streamable HTTP traffic through the public `rasm-mcp` routed hub                                 |
|  [02]   | `muxer`  | `1` / `16` uniquely tagged stdio upstreams, 1,000 interleaved calls with at most 64 in flight                                   | Public CLI of the Cargo-built `mcp-muxer` binary, with the isolated echo fixture                                 |
|  [03]   | `derang` | `100` / `1,000` interleaved breakpoint, stack-frame, and variable requests                                                      | Public MCP stdio interface of the Cargo-built `derang` binary, talking to an inert DAP fixture bound to loopback |

Each sample includes runtime and transport setup, all requests, response validation, and teardown. It measures complete batches rather than warmed steady-state per-call latency. Timing reports carry Criterion throughput in completed requests per batch. The oracle independently derives expected bytes or result markers from the deterministic inputs; raw JSON-RPC IDs, client-specific echo payloads, exact resource bytes, tagged upstream identities and DAP sequences must agree.

Both native suites warm every selected workload before measuring any of them, then verify each case again before taking ten samples. This initializes process-wide library state outside the allocation and counter boundaries; every measured allocation sample still must retain zero bytes.

`mcp` runs both client and service in one benchmark process. The `muxer/driver/...` and `derang/driver/...` allocation and hardware-counter reports measure only the benchmark driver and in-process mock, not the executable artifacts or their child processes. Criterion wall time includes the actual executable's work. Do not interpret the instrumented metrics as muxer or derang server-side allocations or instructions.

The product workload requires supported local child-process execution and is tagged `bench:host`. The mock adapter represents synthetic state only; it starts or attaches to no application process. The echo fixture accepts and returns text without executing commands. The muxer is asked only for the Cargo-built fixture's fixed executable and tag argument, bound to loopback. Child exits and runtime tasks are joined; temporary files live under Cargo's benchmark scratch directory.
