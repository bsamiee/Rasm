# [LITTER]

Litter is a path or job a process left behind, stale once no live process can own it. Deletes name each path, run in one call right after its test, and the producer of each family gets a `fixed` row or a `held` row naming the upstream defect.

## [01]-[TESTS]

Each kind takes its liveness test, and a path failing every live condition is stale:

| [INDEX] | [KIND]         | [LIVE_WHEN]                                                                         |
| :-----: | :------------- | :---------------------------------------------------------------------------------- |
|  [01]   | Socket         | `netstat -anv -f unix` lists its path, its `process:pid` column naming the binder   |
|  [02]   | PID-named path | `kill -0 <pid>` succeeds or answers EPERM, and that process started before the path |
|  [03]   | Pipe           | `lsof <path>` prints a row, or its PID and start parts match a live process         |
|  [04]   | Lock           | `lsof <path>` prints a row, or the PID it names answers `kill -0`                   |
|  [05]   | Temp folder    | Path inside it held by a process, or its newest change after a live producer start  |
|  [06]   | VM socket      | Its VM tool lists the VM running                                                    |

Tests read these facts:
- Age, name shape, and an empty `lsof` each prove nothing alone, and every test pairs a holder read with a producer read
- Own UID alone qualifies, and type, owner, inode, and birth time are read again right before removal
- CoreCLR debugger pipes stay out of `lsof`, and their names hold the PID and start time to match
- VM and hypervisor control sockets go with their VM stopped through its tool, as a connect to a Lima `_fd.sock` crashed its network proxy
- Holders of a tree print as PIDs from one `lsof` read, faster than `lsof +D <dir>`, and `sudo -n` adds other accounts' holders
- Producer start comes from `ps -o lstart=`, which `fd` takes once `date` rewrites it, and the second read prints a change after it

```bash
lsof -nP -w -Fpn | jq -sRr --arg dir "${dir}" 'split("\np") | map(split("\n") | select(any(.[1:][]; startswith("n" + $dir + "/"))) | .[0] | ltrimstr("p")) | unique[]'
fd -H -I --changed-after "$(LC_ALL=C date -j -f '%c' "$(LC_ALL=C ps -o lstart= -p "${pid}" | xargs)" '+%F %T')" . "${dir}" --max-results 1
```

Unbound socket files list as socket paths outside the kernel's bound set, its paths read whole as they can hold spaces:

```bash
comm -23 <(fd -t s -d 1 -o "$(id -un)" . /private/tmp "$(realpath "${TMPDIR}")" | sort) \
    <(netstat -anv -f unix | rg -o ' (/.+)$' -r '$1' | sed -E 's#^/(tmp|var)/#/private/\1/#' | sort -u)
```

| [INDEX] | [FORM]                       | [FAULT]                                         | [USE]                  |
| :-----: | :--------------------------- | :---------------------------------------------- | :--------------------- |
|  [01]   | `nc -U -z <path>`            | Exits 1 on live sockets on macOS                | Kernel bound set above |
|  [02]   | Connect probe on a VM socket | Crashes the VM's network proxy                  | VM tool's own listing  |
|  [03]   | Prune by age or name alone   | Removes live endpoints and other sessions' work | Tests above, paired    |

## [02]-[SOCKETS]

Sockets pile up when a server never unlinks its path or dies by KILL, in `/private/tmp` (`/tmp` links to it), `$TMPDIR`, `~/.local/state/<tool>`, and repository roots:

| [INDEX] | [FAMILY]                                   | [PRODUCER]                                | [FIX]                                  |
| :-----: | :----------------------------------------- | :---------------------------------------- | :------------------------------------- |
|  [01]   | `/private/tmp/<uuid>`                      | Roslyn BuildHost when it owns the socket  | Dispose the host after project loading |
|  [02]   | `CONTROLTOHOST_*`                          | Microsoft.Testing.Platform hosts          | Let the host dispose its pipe stream   |
|  [03]   | `dotnet-diagnostic-*`, `clr-debug-pipe-*`  | CoreCLR diagnostic port and debugger     | Choose diagnostics at target startup   |
|  [04]   | `MSBuild<pid>`, `MSBuildServer-*`          | MSBuild workers and server               | Worker reuse and server idle exit      |
|  [05]   | `vscd-session-*.sock`, `vscode-git-*.sock` | Editor extension hosts killed before exit | Editor quit in place of a kill         |
|  [06]   | `lsp-*.sock`, `metal-analyzer-<pid>`       | Language servers ended without cleanup    | Server exit path unlinking it          |
|  [07]   | `ibtoold-<pid>` pipes                      | Interface Builder compiles                | Let the owning compile finish          |
|  [08]   | `lima-psl-*`                               | Lima port forwarder                       | Colima `portForwarder: grpc`           |
|  [09]   | UUID sockets, `<UUID>_{IN,OUT}` pipes      | Unattributed                              | `eslogger uipc_bind` names the binder  |

Identify the binder before attributing a UUID or hex name. Keep live endpoints for fsmonitor, jobservers, shell history, password managers, SSH agents, harnesses and VMs.

- Microsoft.Testing.Platform creates the shared folder named by `TESTINGPLATFORM_PIPE_DIRECTORY` on Unix. A forced exit can still leave a socket. Windows ignores the setting
- Forge defaults `DOTNET_EnableDiagnostics` to `0` for the CodeLens and binlog MCP servers. Set it to `1` on the target before launch to attach a debugger, `dotnet-trace`, `dotnet-counters` or `dotnet-dump`. Children inherit the setting
- `-nodeReuse:false` ends MSBuild workers with the build. `UseSharedCompilation=false` bypasses the Roslyn compiler server. `dotnet build-server shutdown` stops existing servers once

## [03]-[TEMP]

Families under `$TMPDIR` (`getconf DARWIN_USER_TEMP_DIR`) count by name shape. Digit and hex runs fold to `#`, and random `mktemp` parts holding a capital or digit fold to `*`:

```bash
fd -H -d 1 . "${TMPDIR}" --format '{/}' | sed -E 's/[0-9A-Fa-f]{6,}|[0-9]+/#/g; s/([._-])[A-Za-z#]*[A-Z#][A-Za-z#]*$/\1*/; s/^[A-Za-z#]*[A-Z#][A-Za-z#]*$/*/' |
    sort | uniq -c | sort -rn | head -30
```

| [INDEX] | [FAMILY]                                 | [PRODUCER]                                     | [FIX]                                   |
| :-----: | :--------------------------------------- | :--------------------------------------------- | :-------------------------------------- |
|  [01]   | `TemporaryDirectory.*`                   | Single-job `swift-driver` calls, SwiftPM reads | Direct `swift-frontend`, cached results |
|  [02]   | `TemporaryDirectory.*` with `main.swift` | `swift -e`, whose driver keeps it by design    | Source file, Rasad for window reads     |
|  [03]   | `*.air`                                  | One-shot `xcrun metal -o <library>`            | `-c` per source into the work folder    |
|  [04]   | `cargo-mutants-*.tmp`                    | Mutation runs copying ignored folders          | `gitignore = true`, finished runs       |
|  [05]   | `.tmp<chars>` empty folders              | Rust `tempfile` users killed before drop       | Clean exits                             |
|  [06]   | `nix-shell.*`                            | `nix-shell` runs killed before cleanup         | Clean exits                             |
|  [07]   | `playwright_*_profile-*`                 | Playwright allocates before launch             | Cover preparation failures and aborts   |
|  [08]   | `ResultBundle_*.xcresult`, `*.ktrace`    | `xcodebuild`, `xctrace`                        | Output path in the work folder          |
|  [09]   | `nx-workspace-*`, `pytest-of-<user>`     | Test workspaces                                | Test-owned temp space                   |
|  [10]   | `atuin-hook-*`, `pklr-pkg-*`, `shtmp.*`  | Shell hooks, package readers, scripts          | Producer cleanup on exit                |
|  [11]   | `<pid>.port`, `<pid>.listening`          | Debug adapters                                 | Adapter releases records on exit        |
|  [12]   | Empty `TemporaryItems` folders           | Apps saving through file coordination          | Empty-folder removal                    |
|  [13]   | Empty folders of six random characters   | Unattributed                                   | `eslogger create` names the writer      |
|  [14]   | `/tmp/<name>_<date>_<rand>.sample.txt`   | `sample` without `-file`                       | `-file /dev/stdout`                     |
|  [15]   | `/tmp/<name>_<pid>.spindump.txt`         | `spindump` without `-noFile`                   | `-noFile -noBinary`                     |

Playwright's launch preparation owns each profile and artifact directory until the browser launcher assumes cleanup. Resolve the executable before allocation where possible and release both directories on failure or cancellation. An empty profile alone tells nothing about launch success.

Repeated SwiftPM `describe`, `dump-package` and `build --show-bin-path` calls multiply temporary folders across a build graph. For unknown paths, `sudo -n timeout <s> eslogger create` names the writer and `log show --predicate 'process == "DesktopServicesHelper"'` names Trash senders.

## [04]-[LOCKS]

Locks and pid files go once no process holds them and the PID they name is gone:
- Places: `.git/*.lock`, `.build/.lock`, `Singleton*` browser profile locks, `*.pid`, tool `_*.lock` files, app template locks
- Debug records: browser `DevToolsActivePort` files naming a dead port, and endpoint records naming a dead PID
- `index.lock` held by a live git process clears on that process's exit
- Daemons start outside `lockf`, as its children inherit the lock and hold it for life

## [05]-[HARNESS_TEMP]

Harness temp roots hold every session's scratch and task output (`/tmp/claude-<uid>`, moved by `CLAUDE_CODE_TMPDIR`, and Codex's `.com.openai.codex.*`):
- Deletes name each path your session made, and another session's folder goes on the owner's word that it finished
- Scratch folders go once nothing holds them and their newest change predates every live producer
- Probe folders at the root and crash reports of probe programs belong to the agent that made them
- Mutating commands take absolute paths, as a failed `cd` leaves the command in the folder before it
- Tests write inside their own temp space, with no output folder and no real Trash

| [INDEX] | [FORM]                                       | [USE]                                    |
| :-----: | :------------------------------------------- | :--------------------------------------- |
|  [01]   | Deletion of a shared root except a keep list | Deletion of named paths the session made |
|  [02]   | Replay of an earlier session's cleanup       | Tests above on current state             |

## [06]-[LAUNCH_JOBS]

Always-on and scheduled jobs justify themselves by a reader (a client on their port, a log someone reads, work their tool lacks), and a job agents made is junk until it names one:
- Inventory -> `launchctl list | rg -v '\t(com\.apple|application)\.'`, `sudo -n` in front for system daemons
- Plist folders -> `~/Library/LaunchAgents`, `/Library/LaunchAgents`, and `/Library/LaunchDaemons`
- Plist -> `plutil -convert json -o - <plist> | jq -c '{Label, ProgramArguments, RunAtLoad, KeepAlive, StartInterval, StartCalendarInterval}'`
- State -> `launchctl print gui/$(id -u)/<label> | rg '^\t(state|runs|last exit code) ='`, `launchctl print-disabled gui/$(id -u)`, `sfltool dumpbtm`
- Config-managed job -> `readlink <plist>` pointing into a store, removed through its config and a switch
- Remove -> `launchctl bootout gui/$(id -u)/<label>` (or `system/<label>`), then the plist deleted, `launchctl print` exit 113 confirming it
- Restart with an unchanged plist -> `launchctl kickstart -k gui/$(id -u)/<label>`, and `launchctl bootstrap` restores a vendor job
- App helpers -> `SMAppService` unregister and register inside the app, as an outside `kickstart` lacks the entitlement

Jobs behave in these ways:
- Status column of `launchctl list` holds the last exit code, and a negative status names the signal that ended the last run
- Rows starting `application.` are app instances the GUI launched, which quit through their app
- `Label` names the job, as a plist file name can differ from its label
- Jobs that fork and exit show `not running` and exit 0 while their daemon runs at PID 1, matched by `ProgramArguments[0]`
- Socket-activated `KeepAlive` jobs exiting at start respawn thousands of times a day, their clients seeing `ECONNRESET` alone
- Renamed jobs leave old labels loaded beside the new ones, and both run until the old label boots out
- Login Items named `sh` or `bash` come from wrappers putting the shell first, fixed by a named executable as `ProgramArguments[0]`
- Disabled lists keep retired labels, and no command deletes them
- `SMAppService.status` called from a build copy repoints the login item to that copy, and `sfltool dumpbtm` shows its target
- Ad-hoc signed probe apps raise privacy prompts again and leave duplicate rows in System Settings

| [INDEX] | [FORM]                                        | [USE]                                    |
| :-----: | :-------------------------------------------- | :--------------------------------------- |
|  [01]   | `sfltool resetbtm`                            | `launchctl bootout` of the one job       |
|  [02]   | Agent-made cleaner, timer, or maintenance job | Tool's own setting or one manual command |
|  [03]   | `/bin/sh` wrapper as `ProgramArguments[0]`    | Named executable                         |

## [07]-[VMS]

Distinguish a listening relay from a running guest before attributing memory or work to a VM.
- Inventory -> `colima list --json`, `limactl list --json`, `tart list`, `prlctl list -a`, `container system status`
- On the Mac, SSH to `linux-builder` or a request to `/var/run/docker.sock` can start the guest. vzvm waits for idle connections and postpones shutdown while the guest reports a running Docker scope
- Containers of a running Colima VM -> `docker -H "unix://${COLIMA_HOME:-${HOME}/.colima}/<profile>/docker.sock" ps -q`
- Engine VM with no container and no client -> its tool's stop (`colima stop`, `limactl stop <name>`, `tart stop <name>`)
- VM nothing names -> `colima delete --data --force`, removing its disk with it
- Desktop VMs the owner works in -> owner apps, a `held` row with their footprint
- Virtualization guests at PID 1 (`com.apple.Virtualization.VirtualMachine`) -> `sudo -n launchctl procinfo <pid>` names their starter
- Testcontainers uses `TESTCONTAINERS_HOST_OVERRIDE` for the host where clients reach mapped ports. On the Mac, Forge supplies the guest address
- `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE` names the socket path on the daemon host that helpers mount. Ryuk uses the daemon to remove resources labelled for the session
- Continuous VM tasks of a task runner -> shared within one runner process, a second run stopping them

Colima has no idle stop of its own. A Colima VM started for a test runs until stopped.

## [08]-[ENVIRONMENT]

Processes keep their start environment, and an environment switch leaves launch agents, Dock apps, hooks, tool servers, multiplexer servers, and session shells stale:
- Stale process -> `ps -E -ww -o command= -p <pid>` naming an old path or store generation
- Replaced binary -> a `sudo -n lsof -nP +L1 -p <pid>` row naming `<name>.<n>.old` or a collected store path, its blocks freed by a restart
- Daemon still running an old build after a reinstall -> the product's install target, which replaces and restarts its own processes in one step
- Restart -> its owner's native command (`launchctl kickstart -k`, a multiplexer's plugin reload, an app's own quit)
- MCP sessions share one process for each program, argument list, query environment and working directory. Each process keeps its launch environment. Omit `Mcp-Muxer-Directory` to run in the home folder when calls name their own files, accounts or application instances
- CodeLens discovers a solution from its working directory. Send the absolute checkout path in `Mcp-Muxer-Directory` from initialization onward. Claude Code expands `${CLAUDE_PROJECT_DIR}` in plugin headers. Codex runs `git rev-parse --show-toplevel` through `http_headers_helper` in its session directory. Antigravity reads `serverUrl` and `headers` from each checkout's local `.agents/mcp_config.json`. For a CodeLens process at `/`, trace which client supplied that directory
- CodeLens loads the solution before it answers MCP initialization. The client's startup deadline must cover the muxer's `--startup-timeout`. The muxer's `--idle` controls how long the server stays up after its last call
- Saved multiplexer layouts pin absolute store paths, and garbage collection of that generation breaks them
- Terminals started inside a multiplexer pane inherit its variables and fail to attach
- Launch agents starting before the GUI session exists get no XDG variables
- Harness shell settings take absolute paths (`CLAUDE_CODE_SHELL`), as a bare name breaks children resolving it
- Every shell call freezing at once points at a directory-environment hook waiting on a build, read from a fresh terminal window
