# [UNREAL_INSIGHTS]

Covers trace recording and reading with no window. Traces answer when and how long, never why a value is wrong, and replace breakpoints where a stop changes timing.

## [01]-[RECORDING]

Engines record from start through command-line flags, or from a console command in a running one:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" <arguments> -trace=<channels> -tracefile=<file.utrace>
```

- Running engines take console `Trace.File <file.utrace> <channels>`, then `Trace.Stop`, sent through Python remote execution of `SKILL.md`
- `Trace.File` answers `Enabled channels: <list>`, which can hold more channels than asked, as some are on by default
- Memory channels start at launch alone, as engines wrap their allocator only when the command line asks, so a memory trace takes `-trace=memory`

`-trace` takes channel names or these presets:

| [INDEX] | [PRESET]       | [CHANNELS]                                     |
| :-----: | :------------- | :--------------------------------------------- |
|  [01]   | `default`      | `cpu,gpu,frame,log,bookmark,screenshot,region` |
|  [02]   | `memory`       | `memtag,memalloc,callstack,module`             |
|  [03]   | `memory_light` | `memtag,memalloc`                              |

## [02]-[READING]

Timing tables export as CSV with no window through the executable inside `UnrealInsights.app`, as the loose `UnrealInsights` binary ends at launch on a missing library:

```bash
"<engine>/Binaries/Mac/UnrealInsights.app/Contents/MacOS/UnrealInsights" -OpenTraceFile=<file.utrace> -AutoQuit -NoUI -nullrhi -unattended -ABSLOG=<file.log> -ExecOnAnalysisCompleteCmd="TimingInsights.ExportTimerStatistics <file.csv>"
```

- `TimingInsights.ExportTimerStatistics` writes one row per timer: `Name`, `Count`, and inclusive and exclusive time columns
- `TimingInsights.ExportTimingEvents`, `ExportTimerCallees`, `ExportThreads`, `ExportCounters`, and `ExportCounterValues` export other tables
- `<engine>/Binaries/Mac/zen trace inspect <file.utrace>` prints a recording's build, command line, and event, thread, and type counts
- `zen trace analyze <file.utrace> --html-report <file.html>` reports live allocations and churn of a memory trace by call stack
