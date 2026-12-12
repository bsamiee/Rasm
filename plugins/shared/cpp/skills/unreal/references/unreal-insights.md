# [UNREAL_INSIGHTS]

## [01]-[RECORDING]

To capture startup or a timing-sensitive reproduction, launch with an explicit channel list and trace file:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" -trace=cpu,frame,bookmark -tracefile="<file.utrace>"
```

In the editor console, start with `Trace.File <file.utrace> <channels>`, check active channels with `Trace.Status`, and finish with `Trace.Stop`.

Start allocation tracing at launch so Unreal can instrument its allocator. Use `memory` when the analysis needs allocation call stacks.

`-trace` takes channel names or these presets:

| [INDEX] | [PRESET]       | [CHANNELS]                                     |
| :-----: | :------------- | :--------------------------------------------- |
|  [01]   | `default`      | `cpu,gpu,frame,log,bookmark,screenshot,region` |
|  [02]   | `memory`       | `memtag,memalloc,callstack,module`             |
|  [03]   | `memory_light` | `memtag,memalloc`                              |

## [02]-[READING]

Use the executable inside `UnrealInsights.app` for a headless export:

```bash
"<engine>/Binaries/Mac/UnrealInsights.app/Contents/MacOS/UnrealInsights" \
    -OpenTraceFile="<file.utrace>" -AutoQuit -NoUI -ABSLOG="<file.log>" \
    -ExecOnAnalysisCompleteCmd="TimingInsights.ExportTimerStatistics \"<file.csv>\""
```

`TimingInsights.ExportTimerStatistics` reports count, inclusive time, and exclusive time per timer. Filter with `-threads=`, `-timers=`, or `-startTime=` and `-endTime=`.

Prefix `ExportTimingEvents`, `ExportTimerCallees`, `ExportThreads`, `ExportCounters`, and `ExportCounterValues` with `TimingInsights.` to export other tables.

Use `<engine>/Binaries/Mac/zen trace inspect <file.utrace>` for the recorded build, command line, and event, thread, and type counts. For a memory trace, `zen trace analyze <file.utrace> --html-report <file.html>` reports live allocations and allocation churn by call stack.
