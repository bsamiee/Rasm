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

- `__builtin_verbose_trap` traps, libc++ hardening's `FAST` and `EXTENSIVE` included, name their message in frame 0's `symbol` of row [06]
- `assert`, uncaught C++ exceptions, and libc++ `DEBUG` mode leave `abort() called` in `.asi` at most, so a reproduction keeps their standard error

## [02]-[READING]

Commands piped into `crashlog` run on the crashed thread, after it loads the report and symbols:

```bash
printf 'frame variable\nregister read x0 x1\nimage lookup -a $pc\n' | xcrun crashlog -t <binary> <report>.ips
```

- Register reads use saved state. Locals can read as `<unavailable>` even when registers are present
- LLVM's LLDB loads the command through `command script import lldb.macosx.crashlog`, as `xcrun crashlog` runs Xcode's

## [03]-[ADDRESSES]

Addresses outside a report (a log line, a MetricKit frame with a binary UUID and an offset into its text segment) resolve by `atos`:

```bash
atos -i -arch arm64 -o <program>.dSYM/Contents/Resources/DWARF/<program> -offset 0x<hex offset>
atos -i -arch arm64 -o <program>.dSYM/Contents/Resources/DWARF/<program> -l 0x<load address> 0x<address>
```

- `atos` treats an offset as hexadecimal. Convert a report's decimal `imageOffset` with `printf '0x%x' <imageOffset>`
- `-i` prints each inlined frame on its own line
- Compare `dwarfdump --uuid <program>.dSYM` with the report's image UUID before calling `atos`. A different build can resolve to an unrelated symbol
