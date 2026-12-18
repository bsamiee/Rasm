# [MEMORY]

Memory quantities move apart, and each needs its own instrument, process, and oracle.

## [01]-[QUANTITIES]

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

## [02]-[ALLOCATION]

- Counted calls run after a warm call, as caches, pools, and lazy tables fill once
- Counting hooks run in a process apart from timing, as they add a header, a lock, or a stack walk to every call
- Process-wide counters include runtime, JIT, and pool threads, and an empty case measured alike gives the part to subtract
- Sampling profilers record one allocation per interval of bytes, so an interval of one byte is what makes a small operation visible
- Compilers remove allocations that never escape, so a result reaches a sink in the form its caller keeps
- Reallocation counts as one call and copies everything, so growth shows in bytes copied and time before it shows in count

## [03]-[RETENTION]

Retention is a slope: live bytes after a full collection, read at batches of rising call counts, divided by added calls.
- One reading mixes retention with caches, compiled code, and interned values, and a difference between batch sizes removes every fixed part
- Slope of zero with a high fixed part is a cache, and a slope equal to one entry's size is an entry kept per call
- Bounded caches rise and then level, so batches reach past the bound
- Collections run until live bytes repeat, as finalizers and weak references free memory one cycle later
- Results of measured calls are released before the reading, and a frame, closure, or last-value slot can hold one
- Worst observation judges a leak, as a median passes over rounds that leak now and then

## [04]-[PEAK]

- Peak belongs to an interval: reset its high-water mark, run the operation once, read it
- Runtimes with no reset take one process per case, with a process running setup alone giving the part to subtract
- Streaming operations hold peak level across input sizes, and growth of peak with size shows a hidden full copy
- Parallel operations peak with worker count, so worker count is part of the case
- Low memory limits change collector behavior, so a container's limit matches its event's limit in production

## [05]-[RUNTIMES]

| [INDEX] | [RUNTIME]    | [TRAP]                                        | [FORM]                                            |
| :-----: | :----------- | :-------------------------------------------- | :------------------------------------------------ |
|  [01]   | V8           | Heap profile samples by byte interval         | Interval of one byte, collected objects included  |
|  [02]   | V8           | Buffers sit outside the heap                  | External and array buffer memory read beside heap |
|  [03]   | .NET         | Process allocation counter advances in steps  | Large batch, or per-thread counter                |
|  [04]   | CPython      | `tracemalloc` sees allocator hooks alone      | Native tracer for extension buffers               |
|  [05]   | Swift        | Copy-on-write copies with no visible call     | Allocation and retain counts per operation        |
|  [06]   | JVM          | Thread buffers hide from used-heap difference | Allocated bytes from the collector profiler       |
|  [07]   | Rust and C++ | Counting allocator replaces a faster one      | Counting binary apart from timing binary          |
