# [INSTRUMENTS]

Headless `xcrun xctrace` recording/triage, Release (`-O`) SIL/OSSA inspection for optimizer verification, and SwiftUI redraw diagnostics. Use `../SKILL.md` for live LLDB breakpoints and sanitizers.

## [01]-[RECORD_AND_READ]

Record traces headlessly with `--time-limit`, then inspect from `toc` down to filtered call trees:

```bash
xcrun xctrace record --template 'Swift Concurrency' --no-prompt --time-limit 10s --output <dir>/<name>.trace --launch -- <bin>/<product> <args>
xcrun xctrace record --template 'Time Profiler' --no-prompt --time-limit 10s --output <dir>/<name>.trace --attach <pid>
```

| [INDEX] | [QUESTION]                                | [TEMPLATE]                     |
| :-----: | :---------------------------------------- | :----------------------------- |
|  [01]   | Task states, actors, executor queues      | `Swift Concurrency`            |
|  [02]   | Where time goes, busy hang                | `Time Profiler`                |
|  [03]   | Blocked thread, system calls, scheduling  | `System Trace`                 |
|  [04]   | Heap allocations and retain stacks        | `Allocations`                  |
|  [05]   | SwiftUI body invalidations, frame hitches | `SwiftUI`, `Animation Hitches` |

- Run `xcrun xctrace toc <trace> --format markdown` for tracks, then `xcrun xctrace show <trace> --track 'Time Profiler' --calltree 'Profile'`
- Pass `--include-source-info` to `show` for the file and line of each call tree symbol
- Pass `--function invert-calltree` to rank hot leaf functions first, and `xcrun xctrace symbolicate --input <trace> --dsym <dSYM>` for symbols
- Run `xcrun xctrace triage <trace> --style hangs --format markdown` for main-thread hangs (`High CPU` -> profiler; `Low CPU` -> System Trace)
- `triage` reads traces holding the Hangs and Time Profiler instruments, which the `Time Profiler` template records together

## [02]-[SWIFTUI_REDRAW_DIAGNOSTICS]

Verify AttributeGraph stability without altering view architecture by combining environment launch flags with `Self._printChanges()`:
- Launch under `-LogForEachSlowPath YES` to catch non-unary `ForEach` builders that disable row templating
- Insert `let _ = Self._printChanges()` temporarily inside `View.body` to print exact `@State` / `@Observable` / `@Environment` triggers per redraw
- Pair `SwiftUI` and `Animation Hitches` Instruments templates to correlate invalidation bursts against missed vsync deadlines

## [03]-[RELEASE_SIL_AND_OSSA_INSPECTION]

Inspect Release SIL (`-O`) rather than `-Onone` SIL when verifying whether the optimizer removed ARC traffic, existential boxes, or closures:

```bash
swiftc -O -emit-sil -module-name Engine Sources/*.swift -o optimized.sil
swiftc -O -emit-sil Sources/Parser.swift -Xllvm -sil-print-function='$s6Engine6ParserV5parseySiAA7RawSpanVF'
swift-demangle '$s6Engine6ParserV5parseySiAA7RawSpanVF'
```

| [INDEX] | [SIL_INSTRUCTION]                | [OPTIMIZER_SIGNAL]                       |
| :-----: | :------------------------------- | :--------------------------------------- |
|  [01]   | `alloc_ref` / `alloc_box`        | Heap object or mutable capture survived  |
|  [02]   | `partial_apply`                  | Escaping closure context allocation      |
|  [03]   | `strong_retain`/`strong_release` | Retain-release pair uneliminated in loop |
|  [04]   | `init_existential_*`             | Unspecialized existential boxing         |
|  [05]   | `hop_to_executor`                | Executor boundary switch in async frame  |

- Match module boundaries, SDK, `-O`, and whole-module flags; single-file `swiftc` runs miss cross-file devirtualization
- Inspect `specialized ...` clones and witness thunks before concluding an optimization failed, then confirm gains via `swift:testing` benchmarks
