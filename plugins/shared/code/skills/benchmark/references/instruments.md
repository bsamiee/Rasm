# [INSTRUMENTS]

Costs outside one thread's time need an instrument that reaches them, and each instrument leaves part of a cost unseen.

## [01]-[MEMORY]

Memory quantities move apart, so a result names one of them:

| [INDEX] | [QUANTITY]       | [ANSWERS]                              | [CLASS]                            | [MISSES]                                |
| :-----: | :--------------- | :------------------------------------- | :--------------------------------- | :-------------------------------------- |
|  [01]   | Allocation count | Calls into the allocator per operation | Exact in native code on one thread | Size, mapped pages, pools               |
|  [02]   | Allocated bytes  | Pressure on allocator and collector    | Exact or sampled by runtime        | Lifetime                                |
|  [03]   | Live bytes       | What an operation leaves behind        | Exact after a full collection      | Peak during the call                    |
|  [04]   | Peak heap        | Highest live amount inside a call      | Sampled, moved by collections      | Memory outside instrumented heap        |
|  [05]   | Resident peak    | Highest physical memory of a process   | Sampled                            | Swapped, compressed, and released pages |

- Heap instruments see their own heap, and buffers, mapped files, device memory, and native libraries need a process-wide reading beside them
- Resident memory rises by whole pages and allocator arenas and falls late, so small operations read zero or one arena
- Lifetime peak of a process never falls, so cases sharing a process all read their largest, and larger setup hides an operation
- Units of one system call differ across systems (bytes, kibibytes), and a reader converts at the boundary
- Runtime and process readings that part by a growing amount locate memory outside the runtime's heap, and both stay in the record
- Operations spawning processes are read over their whole tree

### [01.1]-[ALLOCATION]

- Counted calls run after a warm call, as caches, pools, and lazy tables fill once
- Process-wide counters include runtime, JIT, and pool threads, and an empty case measured alike gives the part to subtract
- Sampling profilers record one allocation per interval of bytes, so an interval of one byte is what makes a small operation visible
- Compilers remove allocations that never escape, so a result reaches a sink in the form its caller keeps
- Reallocation counts as one call and copies everything, so growth shows in bytes copied and time before it shows in count
- Totals over many calls show an allocation made once in a hundred, where a count per call rounds to zero

### [01.2]-[RETENTION]

Retention is a slope: live bytes after a full collection, read at batches of rising call counts, divided by added calls.
- One reading mixes retention with caches, compiled code, and interned values, and a difference between batch sizes removes every fixed part
- Slope of zero with a high fixed part is a cache, and a slope equal to one entry's size is an entry kept per call
- Bounded caches rise and then level, so batches reach past the bound
- Collections run until live bytes repeat, as finalizers and weak references free memory one cycle later
- Results of measured calls are released before the reading, and a frame, closure, or last-value slot can hold one
- Worst observation judges a leak, as a median passes over rounds that leak now and then
- Live count of one class names what stayed, where bytes state only that something did

### [01.3]-[PEAK]

- Peak belongs to an interval: reset its high-water mark, run the operation once, read it
- Runtimes with no reset take one process per case, with a process running setup alone giving the part to subtract
- Streaming operations hold peak level across input sizes, and growth of peak with size shows a hidden full copy
- Parallel operations peak with worker count, so worker count is part of the case
- Low memory limits change collector behavior, so a container's limit matches its event's limit in production

### [01.4]-[RUNTIMES]

| [INDEX] | [RUNTIME]    | [TRAP]                                        | [FORM]                                            |
| :-----: | :----------- | :-------------------------------------------- | :------------------------------------------------ |
|  [01]   | V8           | Heap profile samples by a wide byte interval  | Interval of one byte, collected objects included  |
|  [02]   | V8           | Buffers sit outside the heap                  | External and array buffer memory read beside heap |
|  [03]   | .NET         | Process allocation counter advances in steps  | Large batch, or per-thread counter                |
|  [04]   | CPython      | Small objects come from memory already held   | Tracer reading interpreter allocators             |
|  [05]   | CPython      | `tracemalloc` sees allocator hooks alone      | Native tracer for extension buffers               |
|  [06]   | Swift        | Copy-on-write copies with no visible call     | Allocation and retain counts per operation        |
|  [07]   | JVM          | Thread buffers hide from used-heap difference | Allocated bytes from the collector profiler       |
|  [08]   | Rust and C++ | Counting allocator replaces a faster one      | Counting binary apart from timing binary          |

## [02]-[COUNTERS]

Hardware counters explain a time shift and serve as metrics where a host exposes them:
- Events past the number of counters rotate through them and come back as scaled estimates, so a group fits its hardware
- Instruction counts repeat within a fraction of a percent, and vary through system calls, interrupts, spin waits, and run-time dispatch
- Dispatch reads processor features, so counts from different hosts compare only under equal features
- Process counters include runtime threads, and a thread-scoped group leaves them out
- Counter reads cost a system call or a serializing instruction, and an empty region gives the part to subtract
- Virtual machines can report zero or nothing, meaning unavailable

| [INDEX] | [TIME] | [INSTRUCTIONS] | [READING]                                         |
| :-----: | :----- | :------------- | :------------------------------------------------ |
|  [01]   | Up     | Up             | More work: algorithm, inlining, or added checks   |
|  [02]   | Up     | Level          | Stalls: cache, branch, layout, or clock           |
|  [03]   | Level  | Up             | Work hidden in spare width, paid on a loaded core |
|  [04]   | Down   | Up             | Vector or parallel gain, or prediction improved   |

## [03]-[CONTENTION]

Parallel cost is a curve over thread count, read against one thread doing the same work:
- Thread counts run from 1 past the production count, total work held fixed for speedup and work per thread held fixed for capacity
- One case shares its data and one gives each thread its own, the gap between them being the price of sharing
- Threads writing neighboring fields slow each other with no lock in sight, and padding the fields apart shows it
- Operations holding a lock, queue, device, or main thread take a second client's worst wait as their metric
- Threads start together behind a barrier and stop on a shared end, as uneven starts leave stretches with one thread running
- Parallel cases leave cores for system and runner, as a worker on each core measures the scheduler
- Memory on a far socket costs more, so threads and their data start on one node
- Cores run slower with more of them busy, so part of a missing speedup belongs to the clock

## [04]-[COMMANDS]

- Start-up time is its own case, an empty command or a version flag, and bounds what any short command can gain
- Checks read a command's real output and exit status in a separate call, as a command that fails early is the fastest one
- Output goes where its caller sends it (pipe, file, terminal), as programs change buffering and formatting by destination
- Input trees are generated or copied once, and a command writing into its tree takes a fresh copy per run, made outside the clock
- Caches a command keeps (compile cache, daemon, index) make cold, warm, and unchanged-input runs separate cases
- Daemons outlive a run and hold the previous build's code, so each build starts its own and stops it
- Child time and peak memory reach the parent only for children that were waited for, and detached helpers go missing

## [05]-[BROWSERS]

- Clocks are coarsened and frames are scheduled, so an interaction is read from input to next paint, over layout and paint its code causes
- Headless and background pages skip or slow frames, so paint cases run in a visible page of fixed size and scale
- Field timings from real visits state whether a wait is acceptable, and laboratory pairs state whether a change moved it
- Script loading separates transfer, compile, and first run, each served from its own cache on a second visit

## [06]-[SERVERS]

Servers have a latency at each load and a load that fits inside a latency limit, and a run at one load shows neither:
- Clients that wait for each reply slow down with the server and stop sending during a stall, so requests due to queue never appear
- Requests leave on a schedule fixed beforehand, and latency counts from scheduled time, which puts queueing into the result
- Load steps rise to the production rate and past it, with latency quantiles read at each step, as delay climbs steeply near capacity
- Client and server run on separate cores or hosts, and a client near its own limit measures itself
- Connection reuse, request mix, body sizes, and key popularity follow production logs
- Errors, timeouts, and shed requests count beside latency, as a server refusing work answers fast
- In-process handler cases measure own code, and a loopback case adds sockets and encoding, each as its own case

## [07]-[DATABASES]

Engine internals belong to their vendor, and cases measure own schema, query, index, and access pattern:
- Data holds production row counts, skew, and correlation between columns, with statistics gathered after loading, as a planner picks by them
- Plan is part of the check: a case for an index asserts its use in the plan, beside row count and a digest of rows
- Joins with no equality condition compare every pair of rows, so a nested loop over full scans in the plan is rewritten before a timing
- Results are fetched whole, as an engine can return its first row before doing most work, and `count(*)` around a query lets it skip columns
- Process start, connection, first run, and repeated run are separate cases, as each warms a different cache
- Prepared statements can switch to a generic plan after repeated runs, so a series covers both sides of the switch
- Writes run against a durable store with production commit settings, and start from the same state each round
- Thread count is stated, with one thread showing work and the production count showing contention
- Engine profiling adds a clock read per row and leaves out sending results, so plan timings explain and never judge
- Verdicts hold for one plan, and a run where it changed partway is reported as a change of plan, its halves kept apart

## [08]-[DEVICES]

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
- Submission and pass counts are judged before time, as an added pass shows there on any device
- Timestamps of zero, or never resolved, mean the pass was not timed
- Submission status is read for each sample, as a device that refused or aborted work finishes early
