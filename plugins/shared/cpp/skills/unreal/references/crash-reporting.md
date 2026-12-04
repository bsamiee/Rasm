# [CRASH_REPORTING]

Covers what an engine process leaves when an assertion fails or it crashes on a Mac: its log, its exit code, the crash folder, and module symbols.

## [01]-[LOGS]

- Editor logs sit at `~/Library/Logs/Unreal Engine/<Project>Editor/<Project>.log`, and UnrealBuildTool's at `~/Library/Application Support/Epic/UnrealBuildTool/Log.txt`
- `-abslog=<file> -stdout` gives a reproduction its own log, and `-abslog` takes a name ending `.log` or `.txt` alone
- Commandlets exit with the value `Main` returns, or 1 when any error was logged, which `Failure - <n> error(s), <n> warning(s)` at the log's end counts

## [02]-[ASSERTIONS]

Log lines of each failure, with `-unattended` and no debugger:

| [INDEX] | [FAILURE]         | [LOG]                                                                                      | [RUN]     |
| :-----: | :---------------- | :----------------------------------------------------------------------------------------- | :-------- |
|  [01]   | `ensure`          | `LogOutputDevice: Error: Ensure condition failed: <expression> [File:<path>] [Line: <n>]`  | Continues |
|  [02]   | `check`, `checkf` | `LogMac: Error: appError called: Assertion failed: <expression> [File:<path>] [Line: <n>]` | Ends      |
|  [03]   | `TArray` index    | Row [02] naming `Array.h`, then `Array index out of bounds: <i> into an array of size <n>` | Ends      |
|  [04]   | Memory fault      | `=== Critical error: ===`, `SIGSEGV: invalid attempt to access memory at address <a>`      | Ends      |

- Rows [02] and [03] continue as row [04] at address `0x3`, which the engine raises itself to enter its crash handler, so `0x3` marks an assertion
- `checkf` and `ensureMsgf` messages follow on the next line, and `Script Stack (<n> frames)` follows each ensure
- Stacks under `Critical error` name `<module>!<function>` with `[UnknownFile]` and no line, and can omit the faulting frame, so a rerun under the attach of `SKILL.md` stops at it

Use after free reads stale memory through the engine's binned allocator and runs on. `-stompmalloc` puts each allocation against a protected page, which the log confirms as `LogInit: Allocator: Stomp`, so the access faults as row [04].

## [03]-[CRASH_FOLDERS]

Engines handle their own crashes, exit with code 1, and leave no `.ips` in `~/Library/Logs/DiagnosticReports`. CrashReportClient gets a folder when it starts:
- Mac -> `CrashReport-UE-<app>-pid-<pid>-<run>`, or `EnsureReport-UE-...`, under `Saved/Crashes` of `~/Library/Application Support/Epic/UnrealEngine/<major.minor>` for a Launcher engine
- Linux -> `crashinfo-<project>-pid-<pid>-<guid>`, `ensureinfo-...`, or `stallinfo-...` under the project's `Saved/Crashes`
- Unattended runs (`-unattended`, an automation test, or an ensure with no prompt) start it only while `bSendUnattendedBugReports` of `[/Script/UnrealEd.CrashReportsPrivacySettings]` holds `True`, its default, which also sends the report
- `"-ini:EditorSettings:[/Script/UnrealEd.CrashReportsPrivacySettings]:bSendUnattendedBugReports=False"` keeps a reproduction from sending one, leaving the log alone
- Runs without `-unattended`, commandlets included, open CrashReportClient's window on a crash

## [04]-[SYMBOLS]

Project modules carry a debug map naming their objects under `<project>/Intermediate`, which LLDB and `atos -o <dylib>` read while they exist. `bUseDSYMFiles` in `BuildConfiguration.xml`, or `-EnableDSYM`, adds a dSYM:
- UnrealBuildTool writes it as a flat file, `lib<target>-<module>-Mac-<configuration>.dSYM`, beside the dylib
- `atos` refuses a flat dSYM with `The file “DWARF” couldn’t be opened`, and `llvm-symbolizer --obj=<flat dSYM> <address>` reads it
- Rebuilds can relink the dylib and keep the dSYM of an earlier link, which then names wrong lines with no error, so `dwarfdump --uuid` of both match before it is read
