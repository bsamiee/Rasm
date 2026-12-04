# [CRASH_REPORTING]

Covers what an engine process leaves on a Mac when an assertion fails or it crashes: log lines, the crash folder, and module symbols.

## [01]-[ASSERTIONS]

Log lines of each failure, with `-unattended` and no debugger:

| [INDEX] | [FAILURE]         | [LOG]                                                                                      | [RUN]     |
| :-----: | :---------------- | :----------------------------------------------------------------------------------------- | :-------- |
|  [01]   | `ensure`          | `LogOutputDevice: Error: Ensure condition failed: <expression> [File:<path>] [Line: <n>]`  | Continues |
|  [02]   | `check`, `checkf` | `LogMac: Error: appError called: Assertion failed: <expression> [File:<path>] [Line: <n>]` | Ends      |
|  [03]   | `TArray` index    | Row [02] naming `Array.h`, then `Array index out of bounds: <i> into an array of size <n>` | Ends      |
|  [04]   | Memory fault      | `=== Critical error: ===`, `SIGSEGV: invalid attempt to access memory at address <a>`      | Ends      |

- Rows [02] and [03] continue as row [04] at address `0x3`, which the engine raises itself to enter its crash handler, so `0x3` marks an assertion
- `checkf` and `ensureMsgf` messages follow on the next line, and `Script Stack (<n> frames)` follows each ensure
- Stacks under `Critical error` name `<module>!<function>` with `[UnknownFile]` and no line, and can omit the faulting frame
- Faulting frames missing from that stack -> attach of `SKILL.md`, which stops at the faulting instruction

Use after free reads stale memory through the engine's binned allocator and runs on. `-stompmalloc` puts each allocation against a protected page, which logs confirm as `LogInit: Allocator: Stomp`, so a stale access faults as row [04].

## [02]-[CRASH_FOLDERS]

Engines handle their own crashes, exit with status 1, and leave no `.ips` in `~/Library/Logs/DiagnosticReports`. CrashReportClient of a Launcher engine gets a folder in `~/Library/Application Support/Epic/UnrealEngine/<major.minor>/Saved/Crashes` when it starts:
- `CrashReport-UE-<app>-pid-<pid>-<run>` names a crash's folder, and `EnsureReport-UE-<app>-pid-<pid>-<run>` an ensure's
- Runs under the report override of `SKILL.md` start no CrashReportClient and leave no folder, their log alone

## [03]-[SYMBOLS]

Project modules carry a debug map naming their objects under `<project>/Intermediate`, which LLDB and `atos -o <dylib>` read while they exist. `bUseDSYMFiles` in `BuildConfiguration.xml`, or `-EnableDSYM`, adds a dSYM:
- UnrealBuildTool writes it beside the dylib as a flat file, its name ending `.dSYM` in place of `.dylib`
- `atos` refuses a flat dSYM with `The file “DWARF” couldn’t be opened`, and `llvm-symbolizer --obj=<flat dSYM> <address>` reads it
- Rebuilds relink a dylib and can keep its dSYM of an earlier link, which names wrong lines with no error, so dylib and dSYM UUIDs match first
- Hot Reload's numbered dylibs get no dSYM, so their frames read through the debug map alone
