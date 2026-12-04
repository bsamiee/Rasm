# [UNREAL_INSIGHTS]

Covers trace recording and reading with no window. Traces answer when and how long, never why a value is wrong, and replace breakpoints where a stop changes timing.

## [01]-[RECORDING]

Engines record from start through command-line flags, or from a console command in a running one:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" <arguments> -trace=<channels> -tracefile=<file.utrace>
```

- Running engines take console `Trace.File <file.utrace> <channels>`, then `Trace.Stop`, sent through Python remote execution of `SKILL.md`
- `Trace.File` answers `Enabled channels: <list>`, which can hold more channels than asked, as some are on by default
- Channel presets: `default` is `cpu,gpu,frame,log,bookmark,screenshot,region`, `memory` is `memtag,memalloc,callstack,module`, `memory_light` is `memtag,memalloc`
- Memory channels start at launch alone, as the engine wraps its allocator only when the command line asks, so a memory trace takes `-trace=memory`

## [02]-[READING]

Timing tables export as CSV with no window through the executable inside the app bundle, as the loose `UnrealInsights` binary ends at launch on a missing library:

```bash
"<engine>/Binaries/Mac/UnrealInsights.app/Contents/MacOS/UnrealInsights" -OpenTraceFile=<file.utrace> -AutoQuit -NoUI -nullrhi -unattended -ABSLOG=<file.log> -ExecOnAnalysisCompleteCmd="TimingInsights.ExportTimerStatistics <file.csv>"
```

- `TimingInsights.ExportTimerStatistics` writes one row per timer: `Name`, `Count`, and inclusive and exclusive time columns
- Other export commands: `TimingInsights.ExportThreads`, `ExportTimers`, `ExportTimingEvents`, `ExportTimerCallees`, `ExportCounters`, `ExportCounterValues`
- `"<engine>/Binaries/Mac/zen" trace inspect <file.utrace>` prints the recording's application, build, command line, and event, thread, and type counts
- `zen trace analyze <file.utrace> --html-report <file.html>` reports live allocations and churn of a memory trace by call stack
