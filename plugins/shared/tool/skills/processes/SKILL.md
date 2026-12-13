---
name: processes
description: "Use when machines run slow, hot, or short of memory, or work leaves processes behind, covering owners, reaping, sockets, temp folders, and launch jobs"
argument-hint: "[reap|analyze] [targets] [classes]"
---

# [TOOL_PROCESSES]

Arguments `$ARGUMENTS` name a mode (`reap` by default, or `analyze`), targets, and classes in any order, each told by its form:
- Mode `analyze` reads and changes nothing, and a request to show, list, or explain takes it whatever else the request names
- Targets: PIDs, program names, paths, or SSH hosts, this machine when absent
- Classes (`nx`, `clang-tidy`, language servers) name programs `reap` ends whole, busy or idle, held processes aside

Targets naming an SSH host or a Linux machine send your next call to Read `references/hosts.md`, its reads replacing the load-time reads and [01]. Rows naming a socket, pipe, lock, pid file, temp folder, launch job, or VM send a Read of `references/litter.md` before any delete, and rows matching a known producer send a Read of `references/causes.md`. Read each again after a compaction.

[REFERENCES]:
- [01]-[CAUSES](references/causes.md): Producers of load, memory pressure, heat, and spawn failures, agent command forms, apps, and normal counts
- [02]-[LITTER](references/litter.md): Liveness tests, socket and temp families, locks, harness temp roots, launch jobs, VMs, and stale environments
- [03]-[HOSTS](references/hosts.md): Linux machines, local or over SSH

Use `tool:storage` for bytes on disk, `tool:debugging` for the cause of one program's hang or crash, and `terminal:history` for what a session ran.

Machine reads run as Claude Code loads this skill, and a Read of this file sends each line as its own parallel call first. Lines give load and limits, CPU from the second `top` sample (the first reads zero), per-program totals of CPU, MiB, and copies, stuck states, and PID 1 user processes that no launch job, system path, or app bundle explains:

```!
uptime; sysctl hw.ncpu hw.memsize kern.maxprocperuid vm.swapusage vm.compressor_bytes_used kern.memorystatus_vm_pressure_level; pmset -g therm
top -l 2 -s 1 -n 15 -o cpu -stats pid,ppid,command,cpu,mem,cmprs,time,state | tail -16
ps -Ao pcpu=,rss=,comm= | jq -nrR '[inputs | capture("^ *(?<cpu>[0-9.]+) +(?<rss>[0-9]+) (?<comm>.*)$") | .comm |= sub(".*/"; "")] | group_by(.comm)[] | "\(map(.cpu | tonumber) | add | round) \(map(.rss | tonumber) | add / 1024 | floor) \(length) \(.[0].comm)"' | sort -rn | head -20
ps -Ao stat=,pid=,ppid=,etime=,comm= | rg '^[ZUT]'
ps -U "$(id -u)" -o pid=,ppid=,pgid=,etime=,rss=,args= | jq -nrR --arg jobs "$(launchctl list | cut -f 1)" '($jobs | split("\n")) as $j | inputs | select(capture("^ *(?<pid>[0-9]+) +(?<ppid>[0-9]+) +[0-9]+ +[^ ]+ +[0-9]+ (?<args>.*)$") | .ppid == "1" and (.pid | IN($j[]) | not) and (.args | test("^(/(System|usr|Library/(Apple|Developer))/|ssh:)|\\.(app|appex|xpc)/Contents/") | not)) | .[:200]'
ps -U "$(id -u)" -o pid= | wc -l
```

[STEPS]:
1. Read: rows that stand out take [01] reads, every independent read a parallel call in one message
2. Own: each row takes its class by [02] from its parent chain, environment, and pane, as a name or idle CPU proves no owner
3. Tabulate: each stuck, hot, or orphaned row gets its class, cost, and producer before any signal
4. Reap: mode `reap` alone, each row by [03], stuck agent work and agent litter without asking
5. Fix: each producer at its config, flags, or code, a rerun of the same work leaving no new row
6. Confirm: load-time reads run again once stopped processes exit, each number beside its first read
7. Report: the form below alone, each row one item

```text
processes <mode> <targets>
  before: load=<1m>/<cores> idle=<cpu%> pressure=<level> swap=<bytes> compressor=<bytes> heat=<level> procs=<n>/<limit>
  after: load=<1m>/<cores> idle=<cpu%> pressure=<level> swap=<bytes> compressor=<bytes> heat=<level> procs=<n>/<limit>
reaped:
  <pid> <program> class=<class> producer=<command or program> by=<tool stop | quit | TERM | KILL>
deleted:
  <path> test=<liveness test> producer=<program>
fixed:
  <file:line or setting> producer=<program> change=<before> -> <after>
held:
  <pid or path> <program> class=<class> cost=<cpu%> <footprint> reason=<owner, clients, upstream defect, or reboot>
```

## [01]-[READ]

Reads come from installed tools, each one call that settles its question:
- Memory holders -> `top -l 1 -o mem -n 15 -stats pid,ppid,command,mem,cmprs`, and `-o cmprs` ranks compressed and swapped pages
- Footprint -> `footprint <pid>`, or `sudo -n footprint -a --minFootprint <MiB> -f bytes -j <file>` for every process past a floor
- Footprint file -> `jq -r '.processes[] | "\(.footprint) \(.pid) \(.name)"' <file> | sort -rn`, as root cannot write the JSON to `/dev/stdout`
- Heat and power -> `pmset -g therm`, `sudo -n powermetrics --samplers tasks,thermal,cpu_power,gpu_power --show-process-energy -n 1`
- Sleep holders and disk waits -> `pmset -g assertions`, and the second row of `iostat -d -w 1 -c 2`
- Ranking -> `ps -Aww -o pid=,ppid=,pgid=,lstart=,stat=,pcpu=,rss=,args= -r`, and `-m` ranks memory
- Descriptors -> the first read below, ranking processes by open descriptors
- One process -> `ps -ww -o pid,ppid,pgid,lstart,time,%cpu,stat,args -p <pid>`, `pgrep -P <pid>`, and `lsof -nP -p <pid>`
- Busy or idle -> `top -l 2 -s 2 -pid <pid> -stats pid,cpu,time,state | rg '^ *[0-9]+ '`, a rising `time` marking work
- Wait site -> `sample <pid> 1 -mayDie -file /dev/stdout`, and `dotnet-stack report -p <pid>` for a .NET process
- Kernel waits -> `sudo -n spindump <pid> 1 10 -onlyTarget -noFile -noBinary`
- File waits -> `sudo -n timeout <s> fs_usage -w -f filesys <pid>`
- Wait loop -> `ps -ww -o command= -p <pid> | sed 's/\\012/\n/g' | rg -o '(until|while) .{0,200}'` names the files a loop awaits
- Starter of a PID 1 or XPC process -> the `responsible path` line of `sudo -n launchctl procinfo <pid>`, and `program path` for a relative `args`
- Crashes, GPU resets, and memory kills -> `~/Library/Logs/DiagnosticReports` and `/Library/Logs/DiagnosticReports` (`gpuEvent-*`, `JetsamEvent-*`)
- Repeat crashes -> `ls ~/Library/Logs/DiagnosticReports | sed -E 's/[-_][0-9].*//' | sort | uniq -c | sort -rn | head`
- Logs -> `log show --last <n>m --predicate 'process == "<name>"'`, a short window, as `log show` scans every record in its window
- Spawn failures -> `log show --last <n>m --predicate 'sender == "kernel" AND eventMessage CONTAINS "task_create_internal failed"'`
- Writer of a new file or socket -> the second read below, counting each writer of a path holding `${name}`
- Signals to launch jobs -> the third read below, naming each sender other than `mds` and `launchd` itself
- Commands behind a row -> `terminal:history` over the window since the row's `lstart`, each command form counted

```bash
lsof -nP -w +c 0 -F pc | jq -sRr 'split("\np") | map(split("\n") | {pid: (.[0] | ltrimstr("p")), cmd: (.[1] | ltrimstr("c")), n: (map(select(startswith("f"))) | length)}) | sort_by(-.n)[:20][] | "\(.n) \(.pid) \(.cmd)"'
sudo -n timeout "${seconds}" eslogger create uipc_bind | rg -F "${name}" | jq -r '"\(.process.audit_token.pid) \(.process.executable.path)"' | sort | uniq -c
log show --last "${minutes}m" --predicate 'process == "launchd" AND eventMessage CONTAINS "sent by" AND NOT eventMessage MATCHES ".*sent by (mds|launchd)\\[.*"'
```

| [INDEX] | [READ]                     | [FAULT]                                            | [USE]                                  |
| :-----: | :------------------------- | :------------------------------------------------- | :------------------------------------- |
|  [01]   | `pgrep`, `pkill`           | Skip their own ancestors, your harness included    | `pgrep -a`, then PIDs                  |
|  [02]   | `ps` RSS                   | Counts shared pages, misses compressed ones        | `footprint`, `top` MEM and CMPRS       |
|  [03]   | Free memory percent        | Stays high while swap grows                        | Swap, compressor, pressure level       |
|  [04]   | `ps -o etimes`, `ps -uxww` | Absent or failing on macOS                         | `lstart`, `ps -ww -U "$(id -u)"`       |
|  [05]   | Working folder `$HOME`     | Every detached harness helper reports it           | Parent chain and environment by [02]   |
|  [06]   | Idle CPU of a pane         | Holds an unsent prompt no store keeps              | Owner's account of each session        |
|  [07]   | Load as hang proof         | Accessibility and app reads slow down under load   | Load against cores, then a stack       |
|  [08]   | Activity Monitor, probes   | Screen reads and one-off scripts settle nothing    | Reads above                            |
|  [09]   | `top` COMMAND              | Shows a process title, a version or a wrapper name | `ps -o comm=`, its executable path     |
|  [10]   | Relative `args`            | Launch jobs started in their bundle hide the app   | `program path` of `launchctl procinfo` |
|  [11]   | `sample`, `spindump` alone | Write a report file into `/tmp` on every run       | `-file /dev/stdout`, `-noFile`         |

## [02]-[OWNERS]

Owners come from a process's parent chain and start environment, both read before any signal. The environment names the session that started a detached process (`CLAUDE_PID`, `ZELLIJ_PANE_ID`, `TMUX_PANE`):

```bash
p=${pid}; while (( p > 1 )); do ps -o pid=,ppid=,tty=,lstart=,comm= -p "${p}"; p=$(ps -o ppid= -p "${p}" | tr -d ' '); done
ps -E -ww -o command= -p "${pid}" | tr ' ' '\n' | rg '^(CLAUDE_PID|CLAUDE_CODE_SESSION_ID|ZELLIJ_PANE_ID|TMUX_PANE|PWD)='
```

Own work is every descendant of your session root, the first agent CLI (`claude`, `codex`, `agy`) in the parent chain of `$$`, and this read prints the root, then each descendant:

```bash
ps -Ao pid=,ppid=,comm= | jq -nrR --argjson self "$$" '[inputs | capture("^ *(?<pid>[0-9]+) +(?<ppid>[0-9]+) (?<comm>.*)$") | .pid |= tonumber | .ppid |= tonumber] | INDEX(.pid) as $t
    | def chain: recurse($t[tostring].ppid // empty | select(. > 0));
    first($self | chain | select($t[tostring].comm | test("(^|/)(claude|codex|agy)$"))) as $root | $root, ($t[] | .pid | select(. != $root and any(chain; . == $root)))'
```

Panes list read-only through `zellij --session <name> action list-panes -a -j` for each name `zellij list-sessions -n -s` prints, or `tmux list-panes -a -F '#{pane_pid} #{pane_tty} #{pane_current_command}'`. Zellij rows carry no PID, so `ZELLIJ_PANE_ID` in a process's environment ties it to its pane. Each row takes the class of the first test it passes:

| [INDEX] | [CLASS]             | [TEST]                                                                   | [ACTION]                          |
| :-----: | :------------------ | :----------------------------------------------------------------------- | :-------------------------------- |
|  [01]   | Own work            | Descendant of your session root                                          | Stop when done, stuck, or closing |
|  [02]   | Held                | Terminal, multiplexer, pty proxy, agent CLI, owner's pane command        | `held` row with PID and cost      |
|  [03]   | Agent work          | Shell call, check, build, compiler, or server under another agent CLI    | Stop when stuck, queued, or named |
|  [04]   | Shared service      | Serves live clients (bound fsmonitor socket, shared MCP or build server) | `held` row naming clients         |
|  [05]   | Supervised          | PID in `launchctl list`, or a process in a systemd unit's cgroup         | Stop through its supervisor       |
|  [06]   | Detached            | Starter variable names a session                                         | Held while that session lives     |
|  [07]   | Watchdog shell      | PID 1 `sh -c` holding `trap '' HUP INT TERM; read -r line`               | Held while its group leader lives |
|  [08]   | Zombie              | State `Z`                                                                | Stop its parent                   |
|  [09]   | Normal count        | One per account, app, site, or role by design                            | `held` row naming its unit        |
|  [10]   | System              | Under `/System`, `/usr/libexec`, or an XPC service                       | Fix the setting driving it        |
|  [11]   | Deleted-file holder | Row of `sudo -n lsof -nP +L1`                                            | Restart through its owner         |
|  [12]   | Orphan              | PID 1 parent, own UID, no test above passing                             | Stop                              |

Held processes keep running, idle or busy, and the owner decides from their row. Load from another session comes down by stopping the checks and builds under it, while the session, its agents, and its workflows keep running. Owner apps outside panes keep running through their load. They open, quit, and restart freely when work needs it or they hang, through their own quit and a force after a refusal, saving named documents and discarding untitled or probe documents once a look shows no work in them. Your own session keeps running to the end of its work.

## [03]-[REAP]

Each row takes the first stop its owner offers, and the next form follows a refusal alone:
1. Tool stop -> the owning tool's command (`dotnet build-server shutdown` under the same `DOTNET_ROOT`, `colima stop`, `launchctl bootout`)
2. Quit -> the app's own quit, named documents saved
3. TERM -> `kill -TERM <pid>`, then one `ps -o pid=,stat= -p <pid>` read confirming the exit
4. KILL -> `kill -KILL <pid>` for a process that traps or ignores TERM (watchdog shells, preview servers)

Signals reach a PID under these conditions:
- Row and parent chain come from a read in this session, and `ps -o lstart= -p <pid>` matches right before the signal, as macOS reuses PIDs
- Hung rows give `sample <pid> 1 -mayDie` first, as a kill erases the stack naming the cause
- Resource holders take the signal in place of their wrapper function, and BSD `script` drops TERM, its direct child taking HUP
- Zombies go through their parent, and a zombie at PID 1 stays `held` until reboot, as even root gets `Operation not permitted`
- Daemons under launchd that hold deleted files take TERM and restart clean, and `killall <exact name>` restarts a singleton once its domain changed

Close-out and an owner's stop end every task, shell, check, server, probe, monitor, and recorder this session started, a long check included, and delete its scratch copies, worktrees, and probe outputs. Exit code 144 marks a shell call that TERM ended.

| [INDEX] | [FORM]                                 | [FAULT]                                            | [USE]                                     |
| :-----: | :------------------------------------- | :------------------------------------------------- | :---------------------------------------- |
|  [01]   | `pkill -f <text>`, `killall <name>`    | Hits every session, each shell call holds `pwd -P` | `kill <pid>` from rows you read           |
|  [02]   | `pkill -f <text> -P <pid>`             | Options after a pattern read as patterns           | `kill <pid>` from rows you read           |
|  [03]   | Kill or restart of a held process      | Loses unsent drafts and running agents             | `held` row with PID and cost              |
|  [04]   | Kill to cure an owner app's load       | Load returns with the behavior driving it          | Fix of the agent behavior or config       |
|  [05]   | Zombie, orphan, or dead server report  | Leaves the machine as found                        | Removal, or the reason no call removes it |
|  [06]   | Hook rule blocking a frozen app's kill | Keeps the hang                                     | Hang and crash facts reaching the agent   |
|  [07]   | Cap on agents, jobs, heap, or run time | Hides the producer                                 | Tool's own sharing setting                |
|  [08]   | Reaper, watchdog, lease, or timer job  | Adds a process to reap                             | Tool's own lifecycle setting              |

Producers take the fix, as a stop or delete returns with the next run:
- Fixes go into config, flags, logic, or install at the owning level: machine config for user homes and daemons, the project for its state
- Sizes derive from cores, memory, and the process limit, and concurrency from each tool's own sharing setting (a shared jobserver, one check runner)
- Lifecycles come from each tool's own setting (idle exit, Testcontainers Ryuk, BuildKit GC, a VM's stop), and agent-made jobs count as litter
- Producers fixed upstream alone get 2-3 adversarial agents searching for a config or project fix, and with none the row stays `held`
- Findings finish in this session, as a report, deferral, or delegated cleanup leaves the machine as found
- Hook rules rewrite a bad command into its right form, block a command with none, and start once the owner confirms each
