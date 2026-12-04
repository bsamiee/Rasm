# [CRASH_REPORTS]

Covers reading a macOS crash report (`.ips`) of native code, and resolving addresses outside one. Use `tool:debugging` for finding reports and the `crashlog` command.

## [01]-[FIELDS]

`.ips` files hold a JSON header line and a JSON body, read by `tail -n +2 <report>.ips | jq '<path>'`:

| [INDEX] | [PATH]                              | [HOLDS]                                                             |
| :-----: | :---------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `.exception`                        | Type, signal, subtype with the faulting address                     |
|  [02]   | `.exception.message`                | `Thread stack size exceeded due to excessive recursion` and others  |
|  [03]   | `.esr.description`                  | Trap of `brk`, naming a trapping UBSan check (`UBSAN AddOverflow`)  |
|  [04]   | `.asi`                              | `BUG IN CLIENT OF <LIBRARY>` messages of malloc, dispatch, platform |
|  [05]   | `.vmRegionInfo`                     | Region of the faulting address, `Stack Guard` for a stack overflow  |
|  [06]   | `.threads[] \| select(.triggered)`  | Crashed thread's frames, `imageIndex` and decimal `imageOffset`     |
|  [07]   | `.threads[].recursionInfoArray`     | Recursion depth and the repeating frame, frames elided between      |
|  [08]   | `.usedImages[<imageIndex>]`         | Image `name`, `uuid`, and load address `base`                       |
|  [09]   | `.lastExceptionBacktrace`           | Throw stack of an uncaught Objective-C exception                    |
|  [10]   | `.exceptionReason.composed_message` | Reason of an uncaught Objective-C exception                         |

Reports hold no message of `assert`, `abort`, an uncaught C++ exception's `what()`, or libc++'s debug mode, which go to standard error alone, so a reproduction keeps its standard error.

## [02]-[READING]

Commands piped into `crashlog` run on the crashed thread, after it loads the report and symbols:

```bash
printf 'frame variable\nregister read x0 x1\nimage lookup -a $pc\n' | xcrun crashlog -t <binary> <report>.ips
```

- Frame 0 reads its locals from the saved registers, optimized code included
- `error: error reading data from section __TEXT` and frames without source -> `-t` names another build than the report's UUID
- LLVM's LLDB loads the command through `command script import lldb.macosx.crashlog`, as `xcrun crashlog` runs Xcode's

## [03]-[ADDRESSES]

Addresses outside a report (a log line, a MetricKit frame with a binary UUID and an offset into its text segment) resolve by `atos`:

```bash
atos -i -arch arm64 -o <program>.dSYM/Contents/Resources/DWARF/<program> -offset 0x<hex offset>
atos -i -arch arm64 -o <program>.dSYM/Contents/Resources/DWARF/<program> -l 0x<load address> 0x<address>
```

- `atos` reads every number as hex, so `printf '0x%x' <imageOffset>` converts a report's decimal offset, and a decimal one prints back unresolved
- `-i` prints each inlined frame on its own line
- `dwarfdump --uuid` of the dSYM matches the report's `uuid`, as a dSYM of another build prints nothing
