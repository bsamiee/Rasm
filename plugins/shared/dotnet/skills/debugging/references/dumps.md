# [DOTNET_DUMPS]

Post-mortem reads of a .NET process: unhandled exception text first, crash report next, dump last, native frames when interop is suspect.

## [01]-[WRITE]

Crash runs write a dump into a folder made first, as `createdump` makes none and prints `Could not create output file '<path>': No such file or directory`:

```bash
mkdir -p <folder>
DOTNET_DbgEnableMiniDump=1 DOTNET_DbgMiniDumpType=1 DOTNET_EnableCrashReport=1 DOTNET_DbgMiniDumpName='<folder>/%e-%p.dmp' <command>
```

- Types are `1` Mini (stacks, exception), `2` Heap (managed heap too), `3` Triage, `4` Full (module images too)
- Names take `%e` executable, `%p` pid, `%h` host, `%t` time, and `%e` of `dotnet <dll>` is `dotnet`
- Variables stand on the program's own command, as every .NET process under them, the CLI included, dumps on its crash
- `EnableCrashReport` writes `<dump>.crashreport.json` beside the dump

Hang of a live process, kept for reads `dotnet-stack` lacks (monitors, heap, async state):

```bash
dotnet-dump collect -p <pid> --type Mini --crashreport -o <file>.dmp
```

- `Complete` -> dump written
- `--type Heap` -> managed heap added, which monitors, async state machines, and object reads need
- `task_for_pid(<pid>) FAILED` -> hardened process lacking `get-task-allow`: `dotnet-stack` and an attach read it

Hang options of `dotnet test` (VSTest) and of the test assembly (platform) dump a host that outlives the timeout:

| [INDEX] | [RUNNER]                   | [OPTIONS]                                                   | [DUMP]                                  |
| :-----: | :------------------------- | :---------------------------------------------------------- | :-------------------------------------- |
|  [01]   | VSTest                     | `--blame-hang-timeout <time> --blame-hang-dump-type mini`   | `TestResults/<guid>/*_hangdump.dmp`     |
|  [02]   | Microsoft.Testing.Platform | `--hangdump --hangdump-timeout <time> --hangdump-type Mini` | `TestResults/<assembly>_<pid>_hang.dmp` |

- VSTest prints the test running when the host ended, and `Sequence_*.xml` beside the dump lists tests in start order
- Platform runners take `--hangdump` once the project references `Microsoft.Testing.Extensions.HangDump`, which writes a `_hang.log` beside the dump
- Debugged runs leave hang options off, as a stop outlasts the timeout

## [02]-[REPORT]

Unhandled exceptions print `Unhandled exception. <type>: <message>` and every frame from the throw site to stderr, the first evidence read.

Crash report of the crashing thread, its exception type, then its managed frames:

```bash
jq -r '.payload.threads[] | select(.crashed == "true") | .managed_exception_type, (.stack_frames[] | select(.is_managed == "true") | .method_name)' <dump>.crashreport.json
```

- Frames end at a rethrow (`ExceptionDispatchInfo.Throw`) where an `await` carried the exception, and `pe -nested` of the dump holds the throw site
- Crash reports macOS writes for a .NET abort hold native runtime frames alone (`PROCAbort`, `DispatchManagedException`)

## [03]-[MANAGED]

Managed state of a dump, read on the OS that wrote it:

```bash
dotnet-dump analyze <file>.dmp -c 'pe -nested' -c clrthreads -c 'clrstack -all' -c parallelstacks -c exit
dotnet-dump analyze <heap>.dmp -c syncblk -c dumpasync -c 'dumpheap -stat -type <Namespace>' -c 'gcroot <address>' -c exit
```

- `pe -nested` prints the exception of the current thread with its throw frames and inner exceptions
- `parallelstacks` merges threads sharing frames, and threads waiting at one call read as one stack
- `syncblk` names the thread owning each held monitor, whose stack in `clrstack -all` shows what it waits on
- `Error requesting SyncBlk data`, or `dumpasync` printing nothing -> Mini dump: collect `Heap`
- `dumpasync` misses runtime-async frames on .NET 11 and later, and `clrstack -all` shows the running ones

## [04]-[NATIVE]

SOS bundled with `dotnet-dump` reads native and managed frames. Forge installs it under `lib/dotnet-dump/.store` in the Nix package. A .NET global tool install keeps it under `~/.dotnet/tools/.store`.

```bash
plugin=${ fd --hidden --full-path '<rid>/libsosplugin[.]dylib$' '<tool-root>';}
xcrun lldb --batch -c <file>.dmp -o "plugin load ${plugin}" -o 'clrstack -f' -o 'thread backtrace all'
xcrun lldb --batch -p <pid> -o "plugin load ${plugin}" -o clrthreads -o 'clrstack -all' -o detach
```

- Run `command -v dotnet-dump` in the Rasm development shell to locate the wrapper. The Nix package root holds its deployed tool files
- Match the plug-in to the LLDB process architecture. On Linux use `lldb` and the matching `libsosplugin.so`
- `clrstack -f` interleaves native frames with managed ones, the read for a fault inside interop
- `-p` needs `get-task-allow` on a hardened process: the `dotnet` host holds it, and `dotnet build` apphosts carry no hardening
- Attached processes run on after `detach`

Use `tool:debugging` for LLDB outside SOS.
