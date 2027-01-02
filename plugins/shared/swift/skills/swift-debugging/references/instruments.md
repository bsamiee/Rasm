# [INSTRUMENTS]

Covers traces that `xcrun xctrace` records and reads without opening Instruments: processor time, waits, tasks and actors, hangs of an app, and SwiftUI updates. One sample of a process that hangs now comes sooner from `sample <pid>`.

## [01]-[RECORDING]

Templates answer different questions, and some record less than their name promises:

| [INDEX] | [TEMPLATE]          | [ANSWERS]                                       | [LIMIT]                                                       |
| :-----: | :------------------ | :---------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `Time Profiler`     | Lines that use processor time, hangs of an app  | Blocked threads need `recordWaitingThreads`                   |
|  [02]   | `Swift Concurrency` | Actor contention, enqueued time, task lifetimes | Actors made before the recording print an address for a class |
|  [03]   | `SwiftUI`           | Updates per view and what caused each           | Views made before the recording read `[unknown view]`         |
|  [04]   | `Allocations`       | Counts and bytes per type, freed ones included  | Needs `get-task-allow`, read by `export` alone                |

```bash
xcrun xctrace record --template 'Swift Concurrency' --no-prompt --time-limit 10s --output <trace> --launch -- <binary> <args>
xcrun xctrace record --template 'Time Profiler' --no-prompt --time-limit 10s --output <trace> --attach <pid>
```

- `--launch` kills its program at the time limit, and `--attach` leaves it running
- Hangs of an app's main thread record under `--launch` and `--attach` alike
- `--env <NAME>=<value>`, `--target-stdout -`, and `--target-stdin <file>` belong to `--launch`
- Recording starts seconds after the command, so `notifyutil -1 <name>` waits for `--notify-tracing-started <name>` before a script triggers work

Instrument options come from a JSON file that must hold every key of each instrument it names, so write it from the template's own:

```bash
xcrun xctrace record --template 'Time Profiler' --show-recording-options | jq '."Time Profiler".recordWaitingThreads = true' > <options>.json
xcrun xctrace record --template 'Time Profiler' --recording-options <options>.json --no-prompt --time-limit 10s --output <trace> --attach <pid>
```

`recordWaitingThreads` samples blocked threads as well, so a call tree weighs time spent waiting in `DispatchSemaphore.wait` or a lock beside time spent running. Allocations, Leaks, and VM Tracker take options the same way.

## [02]-[READING]

`xcrun xctrace toc <trace>` prints each track with its details, and `show` takes both names as printed:

```bash
xcrun xctrace show <trace> --track 'Time Profiler' --calltree Profile --function invert-calltree --function hide-system-libraries
xcrun xctrace show <trace> --track 'Time Profiler' --calltree Profile --top-functions --hide-heaviest-stack
xcrun xctrace triage <trace> --style hangs --limit 3
```

- `invert-calltree` puts the function that uses time first with its callers under it, and `--include-source-info` adds files and lines
- `triage` prints each hang's start and duration, then the `show` command of its time range, which holds frames a short summary leaves out
- `--time-start 6.4s --duration 900ms` limits any detail to one range and refuses the `00:06.397` form that tables print
- `--format json` gives a detail to `jq`, and `--format markdown` writes call trees, summaries, and annotated source as a document
- `--focus <id>` follows a printed row into its samples, tasks, or updates, and repeats
- `--overview` in place of a detail's rows prints its columns, functions, and filters
- `list tracks --type 'Process/Thread' <trace>` prints thread tracks, as `toc` shows only their shape

`show` refuses Allocations, whose tables leave through `export`:

```bash
xcrun xctrace export <trace> --xpath '/trace-toc/run[@number="1"]/tracks/track[@name="Allocations"]/details/detail[@name="Statistics"]'
```

Rows hold `category`, `count-persistent`, and `count-transient`, where a high transient count is work per operation that a memory graph never shows.

## [03]-[TASKS_AND_ACTORS]

Async code that is slow with idle processors waits for an executor, which these details separate:

| [INDEX] | [TRACK_AND_DETAIL]                                            | [PROVES]                                                    |
| :-----: | :------------------------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | `Swift Tasks`, `--summary 'Summary: Task States'`             | Time `Enqueued`, `Running`, and `Suspended` over every task |
|  [02]   | `Swift Actors`, `--list 'Actor Execution' --sort Duration`    | Longest hold of one actor, with its task and thread         |
|  [03]   | `Swift Actors/<actor>`, `--summary 'Summary: Enqueued Tasks'` | Tasks that waited for that actor and how long each did      |
|  [04]   | `Swift Executors`, `--summary 'Summary: Enqueued Tasks'`      | Wait for a pool thread, every actor aside                   |
|  [05]   | `Swift Tasks`, `--calltree 'Task Creation Calltree'`          | Line that creates most tasks                                |

- High `Enqueued` time beside long holds of one actor is synchronous work inside it, so move that work to a `@concurrent` function
- Long main actor rows in `Actor Execution` are stalls of the interface, hung or not
- `addTask(name:)` names rows of every table, where unnamed tasks of one function differ by a number alone
- `--track 'Swift Tasks' --object-graph 'Task Forest' --format markdown` draws the task tree, and `--seed <id> --depth <n>` narrows it

## [04]-[SWIFTUI_UPDATES]

View that updates too often names its cause through a change log or a trace:

```swift
var body: some View {
    let _ = Self._logChanges()
    Text(model.title)
}
```

`_logChanges()` writes `info` messages to the unified log, which drops them within minutes, and `_printChanges()` writes to standard output. A `SwiftUI` trace adds counts and causes:

```bash
log show --last 5m --info --style compact --predicate 'subsystem == "com.apple.SwiftUI" AND category == "Changed Body Properties"'
xcrun xctrace show <trace> --track SwiftUI --summary 'Summary: All Updates' --function 'string-matching:description=<View>' --arrange-columns 'Count|Duration|...'
xcrun xctrace show <trace> --track SwiftUI --summary 'Summary: All Updates' --focus <id> --object-graph 'Cause & Effect Graph' --depth 1
```

- `@self` means a parent passed another value or made the view, and `\Model.count` a property that `body` read
- `@identity` marks a view created anew, for views with `@State` or another dynamic property alone
- `@self` at each parent update names a value SwiftUI cannot compare (a closure property), so pass the data it captures
- Summary rows count updates of `<View>.body`, and their graph prints each cause as an edge (`<- @Observable Model.count`)
- Views with unchanged values add no row, so compare a fix by the `Update` count under `<View>.body` and leave out `Creation`
