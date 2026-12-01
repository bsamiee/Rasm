# [EVIDENCE]

Covers logs, crash folders, symbolication, and traces an engine process leaves, read before a rerun replaces them.

## [01]-[LOGS]

- Editor logs sit at `~/Library/Logs/Unreal Engine/<Project>Editor/<Project>.log`, and UnrealBuildTool's at `~/Library/Application Support/Epic/UnrealBuildTool/Log.txt`
- `-abslog=<file> -stdout` fixes a reproduction's log, read from its first error or assert and matched by PID, project, changelist, module, and test
- `-abslog` takes a file ending `.log` or `.txt` and creates its folder, and any other name falls back to the default log
- Running editors serve their log through `GetLogEntries` over `unreal-mcp` (`references/mcp.md`), else `tail -n 200 <file>` reads it

## [02]-[CRASHES]

Engines handle their own crashes and write a crash folder only where they start CrashReportClient:
- Mac runs write `CrashReport-UE-<app>-pid-<pid>-<run>` under `Saved/Crashes` of `~/Library/Application Support/Epic/UnrealEngine/<major.minor>/` for a Launcher engine, `<engine>/` for a source tree
- Linux runs write `crashinfo-<project>-pid-<pid>-<guid>` under the project's `Saved/Crashes`
- Crash folders hold `CrashContext.runtime-xml`, a log copy, `info.txt`, and `minidump.dmp`, a PLCrashReporter report in Apple crash log form that LLDB loads as no core
- `-unattended` runs start CrashReportClient only while `bSendUnattendedBugReports` of `[/Script/UnrealEd.CrashReportsPrivacySettings]` holds `True`, its default, which also sends the report
- `bSendUnattendedBugReports` at `False` leaves no crash folder, and the log holds the critical error and call stack alone
- Engine-handled crashes end in `_Exit(1)`, so `~/Library/Logs/DiagnosticReports` holds `.ips` files of the other crashes alone
- Attended editors open `CrashReportClientEditor.app` on a crash, which can raise a window over the owner's work
- Crash context XML, the log, and the crashed thread are read, and nothing is sent

Crash addresses resolve through the engine's own tool:

```bash
"<engine>/Binaries/Mac/UnrealAtoS" "<binary-image>" [-s <binary-signature>] [-d <usymbol-path>] [-l <module-load-address>] <program-counter>
```

- `-s` and `-d` are optional where matching symbol files are found
- Modules carry no dSYM unless `bUseDSYMFiles` is set in `BuildConfiguration.xml` or the build passes `-EnableDSYM`
- UBT writes a module's dSYM as a flat file named without `.dylib`, which LLDB never finds beside its binary, and `atos -o <dsym-file> -l <load-address> <pc>` reads it directly
- Exact binaries of a crash and their symbols are kept, numbered Hot Reload dylibs included, and no claim rests on mismatched symbols

## [03]-[TRACES]

Traces answer when and how long, never why a value is wrong, and are recorded where breakpoints change timing:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" <args> -trace=cpu,task,frame,bookmark,log -tracefile=<file.utrace> -statnamedevents
```

- Preset `default` is `cpu,gpu,frame,log,bookmark,screenshot,region`, preset `memory` is `memtag,memalloc,callstack,module`, and memory channels start at launch alone
- Running editors take console `Trace.File <file> <channels>`, `Trace.Status`, and `Trace.Stop` while their game thread runs
- CSV with no window comes from the binary inside the app bundle, as the loose `UnrealInsights` fails to load its messaging library:

    ```bash
    "<engine>/Binaries/Mac/UnrealInsights.app/Contents/MacOS/UnrealInsights" -OpenTraceFile=<file.utrace> -unattended -autoquit -noui -nullrhi -ExecOnAnalysisCompleteCmd="TimingInsights.ExportTimerStatistics <csv>"
    ```

- Export commands are `TimingInsights.ExportThreads`, `ExportTimers`, `ExportTimingEvents`, `ExportTimerStatistics`, `ExportTimerCallees`, `ExportCounters`, and `ExportCounterValues`
- `"<engine>/Binaries/Mac/zen" trace inspect <file>` prints event schemas, and `zen trace analyze <file> --html-report <html>` reports live allocations
- Game-thread and task events are matched by thread, and the same reproduction is traced before and after a fix
