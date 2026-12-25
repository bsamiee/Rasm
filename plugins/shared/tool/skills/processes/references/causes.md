# [CAUSES]

Producers of load, memory pressure, heat, and spawn failures, each with its signature and the fix at its source. Agent work is the first suspect, and each cause comes from a live read, a log, or its source, as first answers and agent counts mislead.

## [01]-[LOAD]

| [INDEX] | [PRODUCER]           | [SIGNATURE]                                              | [FIX]                                           |
| :-----: | :------------------- | :------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Build fan-out        | Compilers and checkers past the core count across agents | Shared jobserver, one check runner              |
|  [02]   | Task runners         | Forced daemon, dead children, hung runs at zero CPU      | Daemon off, exact task inputs                   |
|  [03]   | Language servers     | Gigabytes per server, one per window or session          | On-demand loading, priming off, fewer workers   |
|  [04]   | System indexers      | `mds_stores`, `mdworker`, `fseventsd`, `suggestd` busy   | Generated folders excluded, unused features off |
|  [05]   | Per-session servers  | One stdio server per configured row per session          | One shared server per user                      |
|  [06]   | Idle VMs             | Guest memory held with no container or client            | VM tool's stop                                  |
|  [07]   | Runaway apps         | App near a core for hours, or memory growing             | Own quit, then its producer fixed               |
|  [08]   | Shell waits          | `tail -f /dev/null` orphans, `read -t` spinning a core   | Wait on harness or process events               |
|  [09]   | Tracers              | Tracer, recorder, or encoder outliving its run           | `timeout` on every trace, capture deleted       |
|  [10]   | History daemons      | Walks of large trees, hooks stalling each shell call     | Narrow discovery, hooks in the background       |
|  [11]   | Unbounded algorithms | One process growing past physical memory                 | Visited sets, bounded recursion                 |
|  [12]   | Heavy imports        | Startup spending hundreds of milliseconds in one import  | Subpath imports                                 |
|  [13]   | Idle agent sessions  | Gigabytes of memory and swap per idle agent CLI          | `held` row, the owner deciding a restart        |

Build fan-out comes from tools that each size jobs to the core count:
- GNU Make 4.4 and Ninja 1.13 onward share one token pool through `MAKEFLAGS=--jobserver-auth=fifo:<path>`, installed once for every harness
- Checkers run per translation unit through a compiler wrapper (`CMAKE_<LANG>_CLANG_TIDY`) take one run over the compile database
- Checker hooks that start a project-wide task run (`hk` starting `nx affected`) make a light check heavy
- Running trees yield with `renice -n 10 -p <pid>` or `taskpolicy -b -p <pid>`. Work started under `taskpolicy -c utility` stays on the efficiency cores with every child, and a second `taskpolicy` or `sudo` lifts nothing

Task runners load a machine through their daemon and graph:
- Daemons forced on by a variable (`NX_DAEMON=true`) -> `nx daemon --stop`, the daemon off in config, the variable dropped from commands
- Runs at zero CPU with no children -> reap, and wait loops of other agents behind them end
- Remote cache stalls -> `--skip-remote-cache` for the run, the endpoint fixed
- Broad inputs (a Markdown file, the workspace manifest) select every task, and exact inputs select the affected ones
- Plugins spawning processes on load take lazy imports, and agents sharing graph state take one workspace-data folder each

Language servers hold memory per workspace and per editor:
- `rust-analyzer` -> cache priming off, workspace `cargo clippy` on save off, one copy per editor
- Roslyn -> on-demand project loading, whole-solution loading off
- `clangd` -> fewer background index workers at background priority
- `sourcekit-lsp` -> one editor per workspace, as each session starts its own
- Java servers -> heap dumps and `workspaceStorage` deleted after an OOM, the extension uninstalled when unused
- Editor GPU canvas leaks -> the setting key deleted and the editor relaunched

System indexers react to what agents write:
- Build, cache, scratch, and agent folders take exclusions in machine config and `.metadata_never_index` in the folder
- Generated volumes take `.fseventsd/no_log`, and `.fseventsd/ignore` stays off, as fsmonitor and editor watchers read those events
- Spotlight stays on where a launcher searches through it, and intelligence features nobody uses go off
- Core Spotlight donations are API calls no folder exclusion stops
- Index state comes from `mdutil -s <volume>` and `mdls <path>`, as `mdfind -onlyin <dir>` reads hidden folders from disk
- File Provider loops updating the same items take the provider's own setting or an account fix

Apps and servers carry their own producers:
- MCP servers -> one shared HTTP server per user for every session, and each leak fixed in its server
- Runaway apps -> watch a file's folder in place of the disk root, write rows only on change, use the terminal's built-in status bar
- Tracers -> `timeout <s>` on `eslogger`, `xctrace`, `fs_usage`, and recorders, and an encoder service left by a killed recorder quits
- History daemons -> discovery narrowed to the paths they read, hooks in the background, tool output capture off where nobody reads it

## [02]-[MEMORY]

Readings decide what each memory number means:
- Pressure level 1 is normal, 2 warning, and 4 critical, and swap or compressor growth marks pressure before the level moves
- `footprint` counts dirty, compressed, and swapped pages of one process, the figure the kernel acts on
- `kernel_task` holds wired memory, and a VM guest shows its whole guest memory as one process
- Swap falls slowly as pages return, and freed memory shows first in compressor bytes and footprint totals
- Idle processes holding swap free it on exit alone, a `held` row reporting it for panes

## [03]-[SPAWNS]

Full process tables fail spawns before memory runs out:
- Signature: `fork: retry`, `Cannot allocate memory`, or `task_create_internal failed` while memory sits free
- Read: user process count against `kern.maxprocperuid`, and `ps -Ao ucomm= | sort | uniq -c | sort -rn | head` names the multiplying program
- Cause: one process per file (`fd … -x <cmd>`, `find -exec … \;`), or a shell function named after a command it calls
- Fix: batch forms (`fd … -X <cmd>`, `find -exec … {} +`), and function names distinct from commands

## [04]-[AGENT_FORMS]

Agent command forms that leak, spin, or spawn take their replacement:

| [INDEX] | [FORM]                                | [REPLACEMENT]                                         |
| :-----: | :------------------------------------ | :---------------------------------------------------- |
|  [01]   | `read -t <n> < <(tail -f /dev/null)`  | Wait on the job or the process exit event             |
|  [02]   | `read -t <n> < /dev/zero`             | Wait on the job or the process exit event             |
|  [03]   | `until <test>; do sleep <n>; done`    | Harness wait on the producing job                     |
|  [04]   | `caffeinate -w <pid>`                 | Harness wait on the producing job                     |
|  [05]   | `fd … -x <cmd>` over many files       | `fd … -X <cmd>`, one batched process                  |
|  [06]   | `<command> \| tail`, trailing `echo`  | `set -o pipefail`, the command's own exit code        |
|  [07]   | Background CLI from a shell call      | Harness task or a service with a named owner and exit |
|  [08]   | Debugger launch in a tool shell       | Attach to a running process                           |
|  [09]   | Heavy check per edit or per agent     | One check run per finished unit by one runner         |
|  [10]   | Many heavy workflows launched at once | Scoped units run in order, each after the last ends   |
|  [11]   | `cd <dir>; <command that writes>`     | Absolute paths in the command                         |
|  [12]   | Chained build, filter, and heredoc    | One command per call, the tool's `--help` read first  |
|  [13]   | Rebuild of another agent's output     | Reuse of the built output                             |

Agent runs behave in these ways:
- For each child, name the owner that waits for its exit and the event that ends its work
- Cancellation needs a bounded wait for the process group even when the job has no deadline, and a killed owner cannot run its finalizers
- Debugger launches take the terminal's foreground group, and a stdio adapter belongs to the debug session that holds its state
- Concurrent git operations contend on `index.lock`, and a commit by path takes other sessions' hunks in the same file
- Your own hunks of a shared file stage alone through `git apply --cached --unidiff-zero` of those hunks from `git diff -U0`
- Builds sharing a database or graph cache collide, and isolated output paths trade the collision for scratch growth
- Account switches in an agent client end every running agent, each resuming by id after
- Logouts from a stale session after an account switch remove the login every session shares
- Agents running for hours or holding others up stop, and a fresh agent or the main session finishes their work
- Bloated or stalled workflows stop, and a fresh one starts with a scoped unit

Hooks run on every call, and a slow hook stalls each one:
- Timing: `hyperfine -S none '<hook command>'`, and a shell call taking seconds names its hook
- Hook processes alive after their call get an exit on every path
- Hooks past the harness time limit unload their plugin, and faster logic replaces any cap
- Rules mine real commands, rewrite a bad form, extend to the workaround an agent tries next, and keep agent-facing text under 10 words
- Claude Code's `pkill` guard reads `/proc`, which macOS lacks

Unsent drafts of a killed pane come back in fragments from the agent CLI's own logs, shell output capture, and clipboard history.

## [05]-[APPS_AND_PROBES]

Apps and windows agents open stay behind the owner's work:
- Probe apps run one instance at a time, take no focus, and quit through their own quit when the probe ends
- Owner apps take their app-automation server by reference, and an outage of that server gets fixed before the work goes on
- Tests that paint the screen or drive the GPU run in a test harness, as a probe on the live desktop can reset the GPU
- Browser automation attaches and detaches cleanly, leaving no daemon, tab, or profile
- Input helper apps (mouse and keyboard tools) quit during automation work and reopen to inspect
- Crash dialogs, autosave prompts, and crash reports of launched apps reach the agent, which clears each dialog

Editor kill requests take every window, instance, helper, language server, extension host, compiler, and hung `dotnet` process:
- Language servers of the project's own plugin and of other sessions stay
- Editor caches clear and project caches stay
- Agents reopen the editor through its usual launch

## [06]-[NORMAL]

Counts that look high hold by design, and each takes a `held` row naming its unit:
- `distnoted` -> one per user account with a running process, build users (`_nixbld<n>`) included
- `SetStoreUpdateService` -> one idle XPC instance per app donating to Core Spotlight
- Browser renderers -> one per site under site isolation
- Editor helpers -> one per role (renderer, GPU, extension host, file watcher, shared process, agent host, pty host)
- `caffeinate -i -t <s>` under an agent CLI -> the harness keeping the machine awake through a turn
- `ssh: <socket> [mux]` at PID 1 -> SSH control masters, exiting after `ControlPersist`
- Stdio servers under each agent CLI -> one per configured row per session
- `git fsmonitor--daemon` under a live agent with working folder `$HOME` -> the harness's own watcher, gone with its session
- `VBCSCompiler` -> a compiler server shared by one user's builds, exiting on its idle timeout
- Simulator and WebKit XPC services with nothing booted -> launchd ends them on demand
