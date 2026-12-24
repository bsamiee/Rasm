# [COMPUTE]

Editors, agents and their logins stay on the machine holding a checkout, and builds, checks and tests of a worktree run in that worktree's own Boat sandbox through `boatparty`.

## [01]-[PARTS]

Each part has one declaration, in a repository file, in a Forge host row, or at Boat:

| [INDEX] | [PART]             | [HOLDS]                                                                 | [DECLARED_IN]                     |
| :-----: | :----------------- | :---------------------------------------------------------------------- | :-------------------------------- |
|  [01]   | Sandbox definition | Steps, variables, services, outputs, base and commit check of a sandbox | `boatparty.toml`                  |
|  [02]   | Program names      | Programs that run in a sandbox, each linked to `boatparty` by Forge     | `[commands]`                      |
|  [03]   | Clients            | `boatparty` and the Boat CLI                                            | Forge packages                    |
|  [04]   | Machine            | API key, machine identity, sandbox limits, CPU reserve                  | Forge host row                    |
|  [05]   | Start              | `boatparty start` at each worktree creation                             | Worktree policy, written by Forge |
|  [06]   | Base               | Saved snapshot `boatparty` creates new sandboxes from                   | `[base]`                          |
|  [07]   | Shared stores      | Nix paths, Nx results and compiler objects                              | Forge services, `[run.env]`       |
|  [08]   | Account state      | Environment values, telemetry endpoint, runner access, extra starts     | `infra/cloud.ts`                  |
|  [09]   | Commit check       | Check of one commit on a sandbox of its own                             | `[gate]`                          |
|  [10]   | Runner labels      | Runner and rerun fallback of each GitHub job                            | Forge, written to `CI_RUNNERS`    |
|  [11]   | Measures           | Panels and alerts for each machine and sandbox                          | Forge                             |

Commands cross from checkout to sandbox and back:

```mermaid
flowchart LR
    checkout(["Checkout<br/>edits, Git, logins"])
    client["boatparty<br/>called by a program name"]
    sandbox["Sandbox<br/>Nix shell, dependencies, outputs, Docker engine"]
    base[("Base<br/>saved snapshot")]
    stores[("Shared stores<br/>Nix paths, Nx results, compiler objects")]

    checkout -->|listed program name| client
    client -->|thin Git pack over SSH| sandbox
    sandbox -->|output, exit status, patch of tracked edits| client
    base -->|creation| sandbox
    sandbox <-->|equal keys| stores
```

## [02]-[PLACEMENT]

Programs that read or write installed dependencies, toolchains, build outputs or a container engine are names `[commands]` lists, and each call runs by where it is made:
- Listed name in a worktree created on a machine with sandboxes -> `boatparty` runs it in the worktree's sandbox with arguments unchanged
- Listed name in a main checkout, on a machine without sandboxes, or inside a sandbox -> next program so named on `PATH`, which `boatparty` becomes
- Any other program (`git`, `rg`, an editor, an inline script) -> machine holding the checkout
- `boatparty gate` -> sandbox of its own, where `[gate]` checks one commit apart from every working tree
- `boatparty serve --forward <port> -- <command>` -> dev server in the worktree's sandbox, reached on a local port
- `boatparty expose <port>` -> Boat URL of a sandbox port, opened by its token
- GitHub job -> runner its system's label names

Placement keeps cost and state where they belong:
- Sandboxes cap their commands: a whole-workspace run, a cache bypass or a repeated build fills one sandbox's vCPUs and no machine's
- No command is placed by machine load, as one place holds a worktree's dependencies and build state and no verdict depends on where it ran
- Worktrees with a sandbox hold sources alone, with dependencies and outputs in their sandbox, so a new worktree costs `git worktree add`
- Package managers and runners of installed dependencies (`pnpm`, `npx`, `uv`) are listed names, as such a worktree holds nothing for them to load
- Sandboxes belong to worktrees, so a lead agent and its subagents in one worktree run their commands in that worktree's sandboxes
- `boatparty` places overlapping commands of one worktree, and their callers pass no flag
- Machine-bound targets called in a sandbox fail naming the machine they need, and each run names selected targets its system cannot run
- Sandboxes are x86-64 Linux with no GPU, so Apple and arm64 outputs and GPU timings come from their own machines
- Results of Apple targets for a branch come from a Mac checkout of its pushed commits
- Agent harnesses stay on owned machines, as provider terms keep a subscription login off rented ones
- Whole agents in a sandbox run on an API key through `boat prompt`
- GitHub's runners keep macOS jobs and npm publishing, as npm's trusted publisher accepts no Boat runner
- Linux jobs stay on GitHub's runners, free for public repositories, until one needs more disk, cores or memory, or a base to start from

Work bound to a machine runs in a main checkout or on a Mac, prepared with `flakenv exec -- dev-setup`:

| [INDEX] | [WORK]                                              | [BOUND_BY]                               |
| :-----: | :-------------------------------------------------- | :--------------------------------------- |
|  [01]   | `install`                                           | Applications and services of one machine |
|  [02]   | `test-host` of a host Linux lacks                   | Host application installed there         |
|  [03]   | Swift, Metal and Xcode targets, benchmarks included | Apple toolchain and GPU of a Mac         |
|  [04]   | `deploy`, releases from a local session             | Credentials of its session               |

- Host suites of an application Linux runs (Blender) run in a sandbox, where drawing uses CPU and software Vulkan
- Benchmarks of suites that run on Linux run in a worktree's sandbox as any listed `nx` call does
- Instruction counts are exact in a sandbox, and wall times compare inside one sandbox alone, as sandboxes of one size differ in speed
- `git bisect run boatparty gate --commit BISECT_HEAD -- <command>` searches history with no checkout, and status 125 skips a commit

Forge writes the worktree policy of each machine. Worktree creation runs `boatparty start` in the background on a machine with sandboxes, so a sandbox restores while first edits happen. Creation on a Mac runs `flakenv exec -- dev-setup`, as Apple work builds there alone.

## [03]-[RUNS]

One command passes through `boatparty` in order:
1. `boatparty` commits the working tree through a private index, and Git's own index and files stay untouched
2. Objects its sandbox lacks travel as one thin Git pack, and a new sandbox fetches pushed commits from GitHub itself
3. Sandbox rewrites files with changed content alone, so unchanged files keep modification times and builds stay incremental
4. `[[setup]]` steps run once per boot of a sandbox's machine, `[[ensure]]` steps when their key files changed, and `autostart` services start
5. Command runs as its `[commands]` line states, with `[run.env]`, and its output streams back
6. Tracked files it changed return as one patch, which applies when `git apply --check` passes
7. `boatparty` exits with the command's own status

Status 125 reports a failure of `boatparty` or its sandbox, with `error.code` under `--json`, where `ok` separates a command that exits 125 itself. A start Boat refuses ends its command with Boat's message and status 125, nothing runs on the machine in its place, and no command already sent is sent twice. Dropped connections leave their command running, and `boatparty` reattaches for 10 minutes before a sandbox ends the command. Interrupt and termination signals end the remote command too, with status 130 and 143.

Files cross by Git's rules:
- Ignored files stay where a command wrote them, so outputs under `.artifacts` and `.cache/.build` sit in a sandbox
- `boatparty fetch` copies a sandbox file or folder back
- Untracked files Git does not ignore travel with each sync, and deletions travel as absences
- Tracked edits of one command (`nx fix`, `hk check`, a formatter) return all or nothing
- Patches conflicting with local edits change nothing and stay in the Git folder as `boatparty-pullback-<id>.patch`, named on standard error
- Files staged as new arrive untracked, as a sandbox's index resets to `HEAD`
- Lockfiles `.gitattributes` marks `-diff` return as binary patches, which apply to a byte-identical local file alone
- Commits, tags and stashes a command creates stay in its sandbox, as a patch returns file content alone
- Paths outside a checkout exist on one side alone: a file a command writes under `/tmp` stays in its sandbox
- Paths in a command's output name the sandbox checkout, `/home/user/<project>`
- Variables reach a sandbox through `boatparty.toml` alone, so a cache or target folder moved in a calling shell stays local
- Commands read no standard input, and `boatparty pipe` feeds one command from a pipe

## [04]-[SANDBOXES]

[LIFETIME]:
- Each worktree keeps one sandbox of its project's pool and returns to it, so installed dependencies and build outputs stay in place between commands
- `boatparty` creates new sandboxes from their project's base, and sandboxes of deleted worktrees pass to the next worktree that asks
- Running commands keep their sandbox awake, and a sandbox stops `idle_minutes` after its last command or within `lease_minutes` of a client's death
- Stopped sandboxes keep their disk, and Boat bills running time alone
- Boat keeps a stopped sandbox's machine for 10 unbilled minutes, and a resume inside them usually returns memory and processes and counts no start
- Later resumes take a new machine, count a start, and restore its disk in the background
- `boatparty` waits for a restore to finish before a sync or command, as paths a process holds can move when a restore ends
- First commands after a long pause include their sandbox's restore
- Boat keeps a stopped sandbox's disk for at least 14 days, and `boatparty` creates a new sandbox in place of one with an expired disk
- `boatparty` restarts a sandbox with a stalled restore from its last snapshot, then replaces it, so sandboxes hold nothing a command cannot rebuild
- Boat counts a start for each create and each resume onto a new machine, within limits per minute, hour and day
- `boatparty` admits each start of a machine through one ledger, where a full minute or hour waits and a full day ends its command at once
- `paid_starts` is `true` and extra starts draw on the account wallet, so a start past an included window is paid while the wallet holds money

[DEFINITION]: `boatparty.toml` states each need of a sandbox in the section matching how the need changes.

| [INDEX] | [NEED]                                                  | [SECTION]                                        |
| :-----: | :------------------------------------------------------ | :----------------------------------------------- |
|  [01]   | State a boot loses (Nix daemon socket, kernel settings) | `[[setup]]` step with a `check`                  |
|  [02]   | Content keyed by files (toolchain, tools, dependencies) | `[[ensure]]` step with `key_files` and a `check` |
|  [03]   | Process commands need running beside them               | `[[service]]` with `autostart` and a `check`     |
|  [04]   | Variables of every command                              | `[run.env]`                                      |
|  [05]   | History `nx affected` and release tags compare against  | `[sync] history = "full"`                        |
|  [06]   | Build outputs and tool caches                           | `[build] output_dirs`                            |
|  [07]   | Values no commit can hold                               | Boat environment                                 |

- Steps `nix` and `tools` install Nix settings, `flakenv` and `sccache` at the Forge revision `flake.lock` pins, as a local shell does
- Sandboxes created from a base record each `[[ensure]]` key on a passing `check` and skip the step
- Sandboxes keep the disk they were created with, so a need of every sandbox is an `[[ensure]]` step, which reaches old ones at their next command
- Setup lowers `kernel.perf_event_paranoid` at each boot, as Boat's default closes the hardware counters `nx bench` reads
- `[run.env]` sets `XDG_CACHE_HOME` to `$HOME/.local/cache`, as a snapshot drops `~/.cache`, `/tmp` and `/var/tmp`
- `[run] ram_tmp` is `false`, as an in-memory `TMPDIR` holds memory while a compiler server its command started still runs
- `boatparty` rounds modification times under `output_dirs` down to whole seconds after each command, as a restore truncates them
- Outputs outside `.artifacts` and `.cache/.build` can look older than their sources after a restore, and their tools rebuild
- Step `assets` clones the assets checkout sparse, with paths readers name alone, as each file adds to a restore

[BASE]:
- `boatparty` builds a base on a builder sandbox by syncing the base ref, running each step and `[base] warm`, and saving its disk as a saved snapshot
- Builders hold no secret, so each store a warm reads answers without credentials
- Sandboxes created where no base exists start its build in the background, and `auto_refresh` rebuilds a stale base after a create
- Failed builds keep the base before them
- Refreshed bases reach sandboxes created after them alone
- Paths enter a base when every new sandbox needs them and no shared store supplies them (toolchain, package stores, installed dependencies)
- Restore time grows with the count of files holding content, so results a shared store returns stay out of a base
- Files enter `stale_inputs` when their change alters what a base holds, and files altering task keys alone (`nx.json`, `.gitignore`) stay out
- Bases are also stale `max_commits_behind` commits behind their ref or `max_age_hours` old
- Bases going stale faster than they build refresh without end, which bounds what `warm` compiles
- Nix daemon and its sockets stop before a save, as a save can keep a database written through memory at its older content
- Setup step `nix-daemon` restarts the daemon socket after each boot
- Steps read CPU counts at run time, as one base serves sandboxes of every size
- Steps leave Boat's systemd at its installed version

[SECRETS]:
- `[sandbox] environment` names one Boat environment, which holds each store's write credential and a registry pull sign-in read from 1Password
- `nx deploy @rasm/infra` is the one writer of its values
- Sandboxes pin its version at creation, and `boatparty env apply` moves one sandbox to a newer version
- `[run] github_token = true` serves a GitHub token from memory for one command's lifetime, which step `assets` clones with

[CONTAINERS]:
- Each sandbox runs its own Docker engine, so container suites of a worktree start their containers there
- Suites and their engine share one sandbox, as each request to a distant engine pays a round trip
- Snapshots keep containers, named volumes and tagged images, and drop Docker's build cache and untagged images
- Containers running at a stop start again at resume, so suites keep their own cleanup
- Boat pulls each restarted container's registry image again at a resume, so a private or rate-limited registry needs the environment's sign-in
- Docker answers later than a sandbox reports ready, so a step needing it waits on `docker info`
- Use `docs/Infrastructure.md` for container channels and local services

## [05]-[MACHINES]

Machines join through their Forge host row, which supplies each part with no step by hand:
- `boatparty` and the Boat CLI on `PATH`, with one API key as `BOAT_API_KEY` and `BOATPARTY_BOAT_API_KEY` in every shell
- `~/.config/boatparty/account.toml` as a link holding machine identity, pool size, idle window, start caps and `paid_starts`
- Machine identity joins each project name (`<project>-<machine>`), so sandboxes, labels and local state stay apart per machine on one Boat account
- Linked files name no repository, as a project absent from `account.toml` takes its `[defaults]`
- Limits change in the host row, as `boatparty limits set` replaces the link with a regular file
- Worktree policy with its creation command locked, which the worktree tool loads at its start
- Agent command timeouts Forge sets above `acquire_wait_seconds`, so a wait for a sandbox ends in `boatparty`'s own message
- Rows of machines without sandboxes supply clients, key and worktree policy alone
- Pool maintenance (`boatparty doctor`, `pool prune`, `pool --refresh`, `rm`) reaches sandboxes of every checkout on a machine, and its owner runs it

[RESERVE]:
- Linux machines keep one eighth of their physical cores, at least one, free of user, Nix and container work through `AllowedCPUs`
- Forge derives the allowed list from `threads` of a host row, and a row without `threads` reserves nothing
- Nix daemon and Docker containers run in one slice under the same list, apart from system services
- One sccache server per machine runs as a user service, so one job pool bounds compiler processes of every shell
- Nix `cores` times `jobs` equals a machine's allowed threads
- Macs have no CPU sets, so their Nix daemon stays in launchd's `Standard` band, where builds run below interactive work
- Programs under a reserve count its allowed threads as the machine's CPUs, and one sandbox bounds a command, so tools keep their own job counts

## [06]-[STORES]

Every sandbox is one machine image, so sandboxes created from any machine hit each other's entries in full, and a machine hits a sandbox's entry under an equal key:

| [INDEX] | [STORE]                               | [SHARED_BY]                       | [REACHED_BY]                                        |
| :-----: | :------------------------------------ | :-------------------------------- | :-------------------------------------------------- |
|  [01]   | Nix store paths                       | Every machine, sandbox and runner | Nix settings step `nix` installs                    |
|  [02]   | Nx task results                       | Sandboxes and Linux machines      | `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` in `[run.env]` |
|  [03]   | Compiler, vcpkg and clang-tidy stores | Sandboxes and Linux machines      | One store with a prefix per tool, in `[run.env]`    |
|  [04]   | Package, download and browser stores  | Sandboxes of one base             | Base                                                |
|  [05]   | Project graph and plugin state        | One sandbox                       | Its disk                                            |
|  [06]   | Build outputs and tool caches         | One sandbox                       | Its disk                                            |

- Tools with a remote store share it, tools with a download store alone keep it in a base, and state derived from one checkout stays on its sandbox
- Shared stores answer reads without a credential, which lets a base builder restore what other machines computed
- Writes take a credential of the Boat environment, and an Nx client without one skips its upload
- Keys equal across machine and sandbox once inputs they differ in leave the key
- Inputs that differ are variables a distribution sets (`LANGUAGE`), CPU counts, paths under a home folder and versions of preinstalled tools
- Sandbox checkouts sit at `/home/user/<project>` whatever machine created them, so keys holding a path stay equal across sandboxes
- Compiler keys equal once each Cargo home is a base directory of sccache and clang searches headers of its Nix sysroot alone
- Macs share a result where its task's key holds no native tool bytes and its output fits every system
- Outputs built for one CPU and system (Rust, C++, Swift, .NET for macOS) stay per platform
- Sandboxes missing one key at once each compute it, which costs sandbox minutes and no machine CPU
- Cache flags in arguments (`--skip-nx-cache`) reach a sandbox, and their cost ends at its vCPUs
- Use `docs/Nx.md` for task keys and Nx's remote cache, and `docs/Infrastructure.md` for cache servers and their routes

## [07]-[CAPACITY]

Boat offers fixed sizes and no custom image, so capacity has one rule per setting:

| [INDEX] | [SETTING]   | [DECLARED_IN]                                | [RULE]                                                              |
| :-----: | :---------- | :------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | Size        | `[sandbox] machine`, capped by `max_machine` | Cheapest size holding peak CPU and memory of a role's commands      |
|  [02]   | Pool        | `max_sandboxes` of `account.toml`            | Above worktrees one repository holds on a machine at once           |
|  [03]   | Idle window | `idle_minutes`, which `boatparty` caps at 15 | Shortest window where one more minute costs more than it saves      |
|  [04]   | Starts      | `paid_starts`, extra starts of the account   | Starts past included windows are paid, and an alert reads their use |
|  [05]   | Plan        | Boat account                                 | Plan with the lowest price for a month's machine time               |

- Pools at their cap move an idle sandbox to another worktree, which costs its first owner a new sandbox, and stopped sandboxes cost nothing
- Each project's commit check holds one sandbox of its pool
- Idle windows trade machine time against resumes on a new machine, which restore a disk and count a start
- Stopped sandboxes change size at a resume onto a new machine, and `[sandbox] machine` sets the size of sandboxes created after a change
- Boat's usage figures state each sandbox's peak CPU, peak memory and memory kills, which decide a role's size
- Boat prices sizes through `large` alike per vCPU and `xlarge` higher, so work that divides takes more sandboxes before a larger one
- One cold task runs slower in a sandbox than on a machine with more threads
- Speed comes from shared stores, a warm sandbox and sandboxes side by side
- Test commands spread over a set of sandboxes, each given its index and count
- Executors pass index and count to a runner's own flag (Vitest `--shard`, nextest `--partition`)
- Index and count are inputs of each test task's key, as one shard's pass otherwise stands in the store for its whole suite
- Running sandboxes bill and stopped ones cost nothing, so spend follows idle time more than command time
- Idle stops belong to `boatparty`: a sandbox created through the Boat CLI stops by Boat's lifetime alone, counted from creation or resume
- Machine time of a month on the spend panel decides a move between plans

## [08]-[MEASURES]

Forge panels read each measure for every machine from one source:

| [INDEX] | [MEASURE]                                                       | [SOURCE]                            |
| :-----: | :-------------------------------------------------------------- | :---------------------------------- |
|  [01]   | Load per logical CPU, CPU pressure                              | Machine collector                   |
|  [02]   | Busy CPU time, and its share in agent and tool processes        | Machine collector, by control group |
|  [03]   | Nx run wall time, lookups that had to run                       | Nx run records                      |
|  [04]   | Compiler store misses, errors and results another machine wrote | Nx run records, by sccache counters |
|  [05]   | Sandbox preparation by phase, kind of start, spare use, repeats | `runs.jsonl` of `boatparty`         |
|  [06]   | CPU other machines took from a run, bytes sent before a command | `runs.jsonl` of `boatparty`         |
|  [07]   | Running sandboxes, their memory and disk, machine time, events  | Boat's OpenTelemetry export         |
|  [08]   | Duration and exit status of each agent command                  | Atuin, by each harness's hook       |

- Nx run records state where each run executed, so work that left a machine stays in its measure
- Boat pushes account and sandbox metrics every 60 seconds, and lifecycle events as log records, to the public route of Forge's collector
- Nx in a sandbox sends its run records to the same route itself, as `[run.env]` names the route, a 2 s export timeout and the sandbox
- Collectors count each line of `runs.jsonl` into metrics, and every panel over them shows the records that held no value
- Figures Boat's export states are read there, and `runs.jsonl` supplies what `boatparty` alone knows
- Webhooks send the same lifecycle events, and take a place once something acts on one
- Use `docs/Infrastructure.md` for collectors and panels, and `docs/Nx.md` for run records

## [09]-[CHANGES]

`[commands]` maps each program name to a shell line that runs it inside the repository's Nix shell, and Forge's shell builder derives one link per key, first on `PATH` of every shell `flakenv` enters:

```toml
[commands]
nx    = "flakenv exec -- nx"
cargo = "flakenv exec -- cargo"
```

Each change has one owner:
- Command family -> program name in `[commands]` with its shell line
- Repository -> `boatparty.toml` at its root
- Machine -> Forge host row with its name and `threads`, after which its first sandbox builds a base
- Machine leaving sandboxes -> creation command of its worktree policy back to `flakenv exec -- dev-setup`
- Limit of a pool, idle window or start -> Forge host row
- Content every sandbox needs -> `[[ensure]]` step with a `check`, which a base builder runs and a sandbox created from its base skips
- Content one kind of work needs -> `[[ensure]]` step keyed by that work's own lockfile, as a base charges its files to every restore
- Tool store -> shared store where its tool offers one, base otherwise
- Credential -> item in 1Password, then `nx deploy @rasm/infra`
- Test runner -> executor passing sandbox index and count to its runner's shard flag, with both in its task key
- Linux jobs on Boat runners -> runner label and fallback in Forge, then `nx deploy @rasm/infra`
- Measure -> panel in Forge reading one source
- Use `docs/Workflows.md` for runner labels and jobs
