# [SERVICES_BENCHMARKS]

The HTTP suite binds an ephemeral localhost listener through `rasm-http::bind`, dispatches requests through `rasm-http::serve`, and verifies graceful shutdown. Each client opens one HTTP/2 connection and sends two concurrent echo requests. Payloads come from the shared seeded byte generator.

| [INDEX] | [REGIME] | [PAYLOAD_PER_STREAM] | [CONCURRENT_CONNECTIONS] |
| :-----: | :------- | :------------------- | :----------------------- |
|  [01]   | Idle     | 1 KiB / 1 MiB        | 1 / 64                   |
|  [02]   | Busy     | 1 KiB / 1 MiB        | 64                       |

The busy regime uses twice the runtime's worker count in background yielding tasks. Timing measures complete sessions, including runtime and transport setup, response validation, and teardown; throughput counts bytes in both directions. Fixture generation is outside the timing and native measurement boundaries.

Every response must be HTTP/2, have status 200, and match the exact input bytes. The aggregate digest comes from the ordered input payloads independently of the measured session. Each native case reports ten samples; measured allocation scopes use the moving allocator and reject any retained bytes. Hardware counters measure the benchmark process, which owns both sides of every connection.
