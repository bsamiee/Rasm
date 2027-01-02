# [CRASH_REPORTS]

Use `tool:tool-debugging` to locate crash reports.

## [01]-[FIELDS]

Read the JSON body of a macOS crash report with `tail -n +2 "<report>.ips" | jq '<path>'`.

| [INDEX] | [PATH]                              | [HOLDS]                                                             |
| :-----: | :---------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `.exception`                        | Type, signal, subtype with the faulting address                     |
|  [02]   | `.exception.message`                | `Thread stack size exceeded due to excessive recursion` and others  |
|  [03]   | `.asi`                              | `BUG IN CLIENT OF <LIBRARY>` messages of malloc, dispatch, platform |
|  [04]   | `.vmRegionInfo`                     | Region of the faulting address, `Stack Guard` for a stack overflow  |
|  [05]   | `.threads[] \| select(.triggered)`  | Crashed thread's frames, `imageIndex` and decimal `imageOffset`     |
|  [06]   | `.threads[].recursionInfoArray`     | Recursion depth and the repeating frame, frames elided between      |
|  [07]   | `.usedImages[<imageIndex>]`         | Image `name`, `arch`, `uuid`, and load address `base`               |
|  [08]   | `.lastExceptionBacktrace`           | Throw stack of an uncaught Objective-C exception                    |
|  [09]   | `.exceptionReason.composed_message` | Reason of an uncaught Objective-C exception                         |

- On arm64, read `.threadState.esr.description` on the triggered thread for trap diagnostics such as `UBSAN AddOverflow`
- Look for `__clang_trap_msg$...` in symbolicated frames. Capture standard error if `.asi` only says `abort() called`

## [02]-[READING]

Load the report and matching build in interactive crashlog to inspect the crashed thread's saved PC and symbol.

```bash
printf 'register read pc\nimage lookup -a $pc\n' |
    xcrun crashlog --mode interactive -t "<binary>" "<report>.ips"
```

- Register reads depend on saved thread state. Reports lack the full memory snapshot needed to recover arbitrary locals

## [03]-[ADDRESSES]

Match the image UUID and architecture with `dwarfdump --uuid "<binary>.dSYM"`. Pass the dSYM to `atos` with a relative offset or a runtime address.

```bash
atos -i -arch "<arch>" -o "<binary>.dSYM" -offset "<hex-offset>"
atos -i -arch "<arch>" -o "<binary>.dSYM" -l "<hex-base>" "<hex-address>"
```

- Convert a report's decimal offset or load address with `printf '0x%x' "<decimal>"`. The runtime address is `base + imageOffset`
- Use `-i` for inlined frames and `-dedup` to resolve candidates behind `<deduplicated_symbol>`
