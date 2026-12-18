# [EXTERNAL]

Work done by a device, another process, or a server starts and ends where the caller's clock cannot see it.

## [01]-[COMMANDS]

- Start-up time is its own case, an empty command or a version flag, and bounds what any short command can gain
- Checks read a command's real output and exit status in a separate call, as a command that fails early is the fastest one
- Output goes where its caller sends it (pipe, file, terminal), as programs change buffering and formatting by destination
- Input trees are generated or copied once, and a command writing into its tree takes a fresh copy per run, made outside the clock
- Caches a command keeps (compile cache, daemon, index) make cold, warm, and unchanged-input runs separate cases
- Daemons outlive a run and hold the previous build's code, so each build starts its own and stops it
- Child time and peak memory reach the parent only for children that were waited for, and detached helpers go missing

## [02]-[SERVERS]

Servers have a latency at each load and a load that fits inside a latency limit, and a run at one load shows neither:
- Clients that wait for each reply slow down with the server and stop sending during a stall, so requests due to queue never appear
- Requests leave on a schedule fixed beforehand, and latency counts from scheduled time, which puts queueing into the result
- Load steps rise to the production rate and past it, with latency quantiles read at each step, as delay climbs steeply near capacity
- Client and server run on separate cores or hosts, and a client near its own limit measures itself
- Connection reuse, request mix, body sizes, and key popularity follow production logs
- Errors, timeouts, and shed requests count beside latency, as a server refusing work answers fast
- In-process handler cases measure own code, and a loopback case adds sockets and encoding, each as its own case

## [03]-[DATABASES]

Engine internals belong to their vendor, and cases measure own schema, query, index, and access pattern:
- Data holds production row counts, skew, and correlation between columns, with statistics gathered after loading, as a planner picks by them
- Plan is part of the oracle: a case for an index asserts its use in the plan, beside row count and a digest of rows
- Results are fetched whole, as a caller fetches them, as an engine can return its first row before doing most work
- Process start, connection, first run, and repeated run are separate cases, as each warms a different cache
- Prepared statements can switch to a generic plan after repeated runs, so a series covers both sides of the switch
- Writes run against a durable store with production commit settings, and start from the same state each round
- Thread count is stated, with one thread showing work and the production count showing contention
- Engine profiling slows a query, so plan timings explain and never judge

## [04]-[DEVICES]

Device time comes from the device's own completion record, as host time around submit and wait adds scheduling and wake-up:
- Submission, device work, and end-to-end latency are separate quantities, each its own metric
- Overlapping command buffers of one operation take latest end minus earliest start, as their sum counts shared time twice
- Clocks drop within a short idle gap, so one submission stays queued behind the running one, and warmup lasts until windows agree
- Samples span enough device clock ticks to keep one tick under the error their case allows
- Pipelines, buffers, and residency are ready before the clock, and cold compilation is a case with input unique to each run, past every cache
- Caches keyed by content return old frames, so inputs alternate and a check confirms the pass ran
- Driver validation, capture, and overlays change submission and shader code, and stay off
- Timestamps between passes split or reorder work, so pass breakdown is a case apart from the total
- Cases at more than one resolution separate fixed cost from cost per pixel, and one past cache size shows the memory limit
- Displays and other applications share a device, and their load shows in device counters alone
- Output is read back after a series and compared with a computed image or value, within the precision its format holds
- Memory shared between host and device makes host traffic a cause of device slowdown
