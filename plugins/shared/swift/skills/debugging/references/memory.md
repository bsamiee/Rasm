# [MEMORY]

Covers memory a Swift process keeps: cycles nothing reaches, objects something still holds, and growth. Commands read a live process by pid or a memory graph file alike, and allocation stacks exist only in a process started under `MallocStackLogging=1`.

## [01]-[READINGS]

`leaks <pid>`, `heap -q -s -H <pid>`, and `footprint <pid>` together decide which cause holds:

| [INDEX] | [LEAKS]                       | [HEAP]                                | [CAUSE]                                                         |
| :-----: | :---------------------------- | :------------------------------------ | :-------------------------------------------------------------- |
|  [01]   | `ROOT CYCLE: <Class>`         | Class counted                         | Strong references in a loop that nothing outside reaches        |
|  [02]   | `ROOT LEAK: <Class>`, no loop | Class counted                         | Closure stored on an object it captures, or lone `passRetained` |
|  [03]   | `0 leaks`                     | Class count grows with each operation | Task, stream, cache, or observer list still holds each object   |
|  [04]   | `0 leaks`                     | `@autoreleasepool content` grows      | Loop calls Objective-C on a thread that never drains its pool   |
|  [05]   | `0 leaks`                     | `Closure context` grows by each call  | Closure in generic storage (`Mutex<Handler?>`) wrapped again    |
|  [06]   | `0 leaks`                     | Flat, while `footprint` grows         | Memory outside `malloc`, its category named by `footprint`      |

- Pools drain once per run loop turn or work item, so work calling Objective-C many times inside one wraps each step in `autoreleasepool { }`
- `IOAccelerator (graphics)` in `footprint` counts Metal buffers and textures, whose small wrapper objects are all `heap` shows
- Breakpoint on `<Type>.deinit` that stays unhit proves an object outlived its scope before any graph is read

## [02]-[LEAKS]

Programs that end give continuous integration a leak check, as each leak turns the exit status to 1:

```bash
MallocStackLogging=1 leaks --quiet --atExit -- <binary> <args>
```

- Blocks list an allocation stack, then its loop (`__strong next --> CYCLE BACK TO <Node 0x...>`), and one property named there becomes `weak`
- Closures name no property, so a `ROOT LEAK` takes its allocation stack, then a search of closures assigned to that object
- Programs that never exit keep `--atExit` waiting, so a server takes `leaks <pid>` after its operation
- `0 leaks` proves that something reaches each object and nothing about whether it is still needed

## [03]-[HELD_OBJECTS]

Reverse reference trees name what holds an object that `leaks` counts as reachable:

```bash
heap -q --addresses='.*<Class>' <pid>
leaks --quiet --traceTree=<address> <pid>
```

| [INDEX] | [TREE_HOLDS]                                   | [HOLDER]                                                           |
| :-----: | :--------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `<Task stack 0x...> [capture]`                 | Suspended task, named by `swift-inspect dump-concurrency <pid>`    |
|  [02]   | `AsyncStream<...>._Storage<>`, `state.pending` | Stream without a buffering limit, its producer ahead of its reader |
|  [03]   | `<Closure context 0x...>`                      | Escaping closure, its owner one line further down                  |
|  [04]   | `Region <binary> __DATA`, `'static <name>'`    | Static or global property of that name                             |

- `Task` created in a method holds `self` until it ends, and iterating a stream that never finishes never ends
- Unwrapping `self` once ahead of iterating a stream holds the object for the whole iteration in spite of `[weak self]`, so each element unwraps it
- `AsyncStream.makeStream(of:bufferingPolicy:)` with `.bufferingNewest(1)` fits readers of current state, and a late reader then sees no stale element

## [04]-[GROWTH]

Memory graphs around an operation name what it adds and which line allocates it:

```bash
leaks --outputGraph=<dir>/before.memgraph <pid>
leaks --outputGraph=<dir>/after.memgraph <pid>
heap -q -s -H --diffFrom=<dir>/before.memgraph <dir>/after.memgraph
malloc_history <dir>/after.memgraph -callTree -invert '<Class>'
```

1. Run the operation once before the first graph, so caches it fills do not count
2. Run it a known number of times between graphs, as a class that grew by a multiple of that number belongs to it
3. Read classes of `heap --diffFrom` by added bytes, where `_ContiguousArrayStorage<Element>` is an array's buffer and its owner a class beside it
4. Read the program line that allocates that class from `malloc_history`, then what keeps it from `--traceTree`

- `malloc_history -callTree` takes a class as `heap` prints it or a pattern (`'.*ContiguousArrayStorage.*'`), a partial name printing nothing
- `malloc_history <pid> -allBySize -highWaterMark` lists the stacks of a peak already gone, and needs `MallocStackLoggingNoCompact=1` at launch
- Graph files keep their answers after the process ends, so a run of hours writes one per hour with no debugger attached
