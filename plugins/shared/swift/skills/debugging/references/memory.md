# [MEMORY]

Covers leaks, retain cycles, growth, and allocation stacks of a Swift process. Full heap reads need `get-task-allow` on the process, and one without it answers `Process <pid> is not debuggable`.

## [01]-[LEAKS]

Leak runs launch the program and read its heap as it exits, with no session:

```bash
MallocStackLogging=1 leaks --quiet --atExit -- <bin>/<product> <args>
```

- `Process <pid>: 0 leaks for 0 total leaked bytes.` and exit status 0 -> nothing unreachable at exit
- Leaks exit with status 1, each root under a `STACK OF <n> INSTANCE OF 'ROOT CYCLE: <Class>'` block whose program frame allocated it
- Cycle trees name each strong property on the loop (`__strong next --> CYCLE BACK TO <Class 0x...>`), and one becomes `weak` or `unowned`
- `ROOT LEAK: <Class>` with no cycle tree can be a closure stored on the instance that captures it, which takes `[weak self]`
- Memory that grows with `0 leaks` -> references still held, read by the graph difference below

## [02]-[GROWTH]

Growth shows as the difference of memory graphs taken around one operation of a live process:
1. `leaks --outputGraph=<before>.memgraph <pid>`
2. Run the operation twice, confirming growth repeats
3. `leaks --outputGraph=<after>.memgraph <pid>`
4. `leaks --diffFrom=<before>.memgraph <after>.memgraph` compares unreachable allocations
5. `heap -s -H --diffFrom=<before>.memgraph <after>.memgraph` names the class that grew
6. `malloc_history <after>.memgraph -callTree '<Class>'` prints allocation stacks of `<Class>`
7. `leaks --traceTree=<address> <after>.memgraph` prints what still holds `<address>`

- Stacks exist only for allocations made after launch under `MallocStackLogging=1`
- `MallocStackLoggingNoCompact=1` records the full mode that `malloc_history -highWaterMark` needs
- Set `OBJC_DEBUG_MISSING_POOLS=YES` to flag Objective-C-bridged allocations escaping missing `autoreleasepool` scopes inside tight loops
- Objects reachable by design (a cache, an observer list) are no cycle, and the holder `--traceTree` names decides between them

## [03]-[LIVE]

Reads of a running process:

| [INDEX] | [QUESTION]               | [COMMAND]                        |
| :-----: | :----------------------- | :------------------------------- |
|  [01]   | Unreachable objects      | `leaks <pid>`                    |
|  [02]   | Classes and counts       | `heap -s -H <pid>`               |
|  [03]   | Regions                  | `vmmap --summary <pid>`          |
|  [04]   | Footprint                | `footprint <pid>`                |
|  [05]   | Who allocated an address | `malloc_history <pid> <address>` |
