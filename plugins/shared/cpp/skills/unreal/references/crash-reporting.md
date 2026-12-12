# [CRASH_REPORTING]

## [01]-[ASSERTIONS]

Read the first failure in an unattended run's log:

| [INDEX] | [FAILURE]         | [LOG]                                                                                      | [RUN]     |
| :-----: | :---------------- | :----------------------------------------------------------------------------------------- | :-------- |
|  [01]   | `ensure`          | `LogOutputDevice: Error: Ensure condition failed: <expression> [File:<path>] [Line: <n>]`  | Continues |
|  [02]   | `check`, `checkf` | `LogMac: Error: appError called: Assertion failed: <expression> [File:<path>] [Line: <n>]` | Ends      |
|  [03]   | `TArray` index    | Row [02] naming `Array.h`, then `Array index out of bounds: <i> into an array of size <n>` | Ends      |
|  [04]   | Memory fault      | `=== Critical error: ===`, `SIGSEGV: invalid attempt to access memory at address <a>`      | Ends      |

- `RaiseException` writes to address `0x3` to enter the crash handler. Look above that fault for the assertion or explicit error that caused it
- Read the message following failed `checkf` and `ensureMsgf` expressions and any `Script Stack (<n> frames)` that follows
- Attach LLDB and reproduce when the `Critical error` stack omits the faulting frame or only resolves it to `<module>!<function>`

Reproduce suspected use-after-free with `-stompmalloc` where built with `WITH_MALLOC_STOMP`. Allocator Stomp unmaps freed allocations, which can fault on later access. Confirm `LogInit: Allocator: Stomp` in the log.

## [02]-[CRASH_FOLDERS]

For installed macOS editors, look under `~/Library/Application Support/Epic/UnrealEngine/<major.minor>/Saved/Crashes` for `CrashReport-UE-<app>-pid-<pid>-<run>` or `EnsureReport-UE-<app>-pid-<pid>-<run>`. Engine crash handling can finish without a macOS `.ips`.

For an unattended reproduction that needs only a local log, pass `"-ini:EditorSettings:[/Script/UnrealEd.CrashReportsPrivacySettings]:bSendUnattendedBugReports=False"`. This skips CrashReportClient and its report directory for unattended crashes and non-interactive ensures. It also adds `--no-sentry` when the editor starts its own Zen server.

## [03]-[SYMBOLS]

- Enable the Launcher's Editor symbols for debugging option when the engine's debug map names missing objects from `/Users/build/...`
- Keep project object files under `Intermediate` with the matching dylib when relying on its debug map, including numbered Hot Reload dylibs
- Use `-EnableDSYM` or `bUseDSYMFiles` in `BuildConfiguration.xml` to retain debug information independently of object files
- Compare the dylib and dSYM UUIDs with `dwarfdump --uuid` for the crashed architecture before symbolication

UnrealBuildTool writes a flat `.dSYM` for modular targets, beside the dylib with its extension replaced. If `atos` fails to open `DWARF`, use `llvm-symbolizer --obj="<flat dSYM>" <unslid address>`. Subtract the image's ASLR slide from a runtime address.
