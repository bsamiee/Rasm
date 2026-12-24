# [COMPUTE]

Editors, agents and their logins stay on the machine holding a checkout, and builds, checks and tests of a started checkout run in its own Boat sandbox through `boatparty`.

## [01]-[PARTS]

Each part has one declaration, in a repository file, in a Forge host row, or at Boat:

| [INDEX] | [PART]             | [HOLDS]                                                      | [DECLARED_IN]                          |
| :-----: | :----------------- | :----------------------------------------------------------- | :------------------------------------- |
|  [01]   | Sandbox definition | Steps, variables, outputs, base and merge check of a sandbox | `boatparty.toml`                       |
|  [02]   | Program names      | Programs that run in a sandbox, each linked to `boatparty`   | `[commands]`, `.config/nix/shells.nix` |
|  [03]   | Clients            | `boatparty` and the Boat CLI                                 | Forge packages                         |
|  [04]   | Machine            | API key, machine identity, sandbox limits, CPU reserve       | Forge host row                         |
|  [05]   | Start              | `boatparty start` in each new worktree                       | Worktree tool's settings               |
|  [06]   | Base               | Saved snapshot `boatparty` creates new sandboxes from        | `[base]`                               |
|  [07]   | Shared stores      | Nix paths, Nx results and compiler objects                   | Forge services, `[run.env]`            |
|  [08]   | Secrets            | Store credentials and registry sign-in of a sandbox          | `[sandbox] environment`                |
|  [09]   | Merge check        | Check of one commit on a sandbox of its own                  | `[gate]`                               |
|  [10]   | Runner labels      | Runner of each GitHub job                                    | Forge, written to `CI_RUNNERS`         |
|  [11]   | Measures           | Panels and alerts for each machine and sandbox               | Forge                                  |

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

`boatparty start` binds a sandbox to a checkout, and each later call of a program name `[commands]` lists runs there:
- Listed name in a started checkout -> `boatparty` runs it in the checkout's sandbox with arguments unchanged
- Listed name inside a sandbox, or in a checkout never started -> `boatparty` replaces itself with the next program so named on `PATH`
- Any other program (`git`, `rg`, an editor, an inline script) -> machine holding the checkout
- `boatparty gate <commit>` -> sandbox of its own, where `[gate]` checks the commit before a merge to `main`
- GitHub job -> runner its system's label names

Placement keeps cost and state where they belong:
- One sandbox is the ceiling of its checkout: a whole-workspace run, a cache bypass or a repeated build fills its vCPUs alone
- Started checkouts hold sources alone, with dependencies and outputs in their sandbox, so a new worktree costs `git worktree add`
- Package runners and interpreters of installed dependencies (`pnpm`, `node`) are listed names, as a started checkout holds nothing for them to load
- Commands of one checkout run side by side in its sandbox, where files change under a running command as they do in a local checkout
- Checkouts a lead agent and its subagents share use one sandbox
- Agent harnesses stay on owned machines, as a subscription login is bound to its owner's machine
- Whole agents in a sandbox run on an API key through `boat prompt`
- GitHub's own runners keep macOS jobs and npm publishing, as npm's trusted publisher accepts no Boat runner

Work bound to a machine runs in a checkout never started, prepared with `flakenv exec -- dev-setup`:

| [INDEX] | [WORK]                                  | [BOUND_BY]                                      |
| :-----: | :-------------------------------------- | :---------------------------------------------- |
|  [01]   | `install`, `serve`                      | Applications, services and ports of one machine |
|  [02]   | `test-host`                             | Host application installed there                |
|  [03]   | Swift, Metal and Xcode targets          | Apple toolchain of a Mac                        |
|  [04]   | `deploy`, releases from a local session | Credentials of its session                      |
|  [05]   | `bench`                                 | Timing of one machine with nothing beside it    |

Worktree creation runs `boatparty start` in the background on Linux machines, so a sandbox restores while first edits happen. Creation on a Mac runs `dev-setup`, as Apple work builds there alone, and `boatparty start` in a Mac checkout places listed names the same way.

## [03]-[RUNS]

One command passes through `boatparty` in order:
1. `boatparty` commits the working tree through a private index, and Git's own index and files stay untouched
2. Objects its sandbox lacks travel as one thin Git pack
3. Sandbox rewrites files with changed content alone, so unchanged files keep modification times and builds stay incremental
4. `[[setup]]` steps run once per boot of a sandbox's machine, and `[[ensure]]` steps run when their key files changed
5. Command runs as its `[commands]` line states, with `[run.env]`, and its output streams back
6. Tracked files it changed return as one patch, which applies when `git apply --check` passes
7. `boatparty` exits with the command's own status

Status 125 reports a failure of `boatparty` or its sandbox, with `error.code` under `--json`, where `ok` separates a command that exits 125 itself. Dropped connections leave their command running, and `boatparty` reattaches for 10 minutes before a sandbox ends the command.

Files cross by Git's rules:
- Ignored files stay where a command wrote them, so outputs under `.artifacts` and `.cache/.build` sit in a sandbox
- `boatparty fetch` copies one sandbox file back
- Untracked files Git does not ignore travel with each sync, and deletions travel as absences
- Tracked edits of one command (`nx fix`, `hk check`, a formatter) return all or nothing
- Patches conflicting with local edits change nothing and stay in the Git folder as `boatparty-pullback-<id>.patch`
- Files staged as new arrive untracked, as a sandbox's index resets to `HEAD`
- Lockfiles `.gitattributes` marks `-diff` return as binary patches, which apply to a byte-identical local file alone
- Variables set in a calling shell stay local, as `[run.env]` alone reaches a sandbox

## [04]-[SANDBOXES]

[LIFETIME]:
- Each checkout keeps one sandbox of its project's pool and returns to it, so installed dependencies and build outputs stay in place between commands
- `boatparty` creates new sandboxes from their project's base, and sandboxes of deleted worktrees pass to the next checkout that asks
- Sandboxes stop once idle for `idle_minutes` and keep their disk, and Boat bills running time alone
- Boat keeps a stopped sandbox's machine for about 10 minutes, during which a resume is immediate and counts no start
- Later resumes take a new machine, count a start, and restore its disk in the background
- `boatparty` waits for a restore to finish before a sync or command, so a first command after a long pause includes the restore
- Boat refuses a start past its limits per minute, hour and day, so `boatparty` counts each machine's starts in one ledger and waits for room

[DEFINITION]: `boatparty.toml` states each need of a sandbox in the section matching how the need changes.

| [INDEX] | [NEED]                                                  | [SECTION]                                        |
| :-----: | :------------------------------------------------------ | :----------------------------------------------- |
|  [01]   | State a boot loses (Nix daemon socket)                  | `[[setup]]` step with a `check`                  |
|  [02]   | Content keyed by files (toolchain, tools, dependencies) | `[[ensure]]` step with `key_files` and a `check` |
|  [03]   | Variables of every command                              | `[run.env]`                                      |
|  [04]   | History `nx affected` and release tags compare against  | `[sync] history = "full"`                        |
|  [05]   | Build outputs and tool caches                           | `[build] output_dirs`                            |
|  [06]   | Values no commit can hold                               | Boat environment                                 |

- Steps `nix` and `tools` install Nix settings, `flakenv` and `sccache` at the Forge revision `flake.lock` pins, as a local shell does
- Sandboxes created from a base record each `[[ensure]]` key on a passing `check` and skip the step
- `[run.env]` sets `XDG_CACHE_HOME` to `$HOME/.local/cache`, as a move to a new machine drops `~/.cache`, `/tmp` and `/var/tmp`
- `boatparty` rounds modification times under `output_dirs` down to whole seconds after each command, as a restore truncates them
- Outputs outside `.artifacts` and `.cache/.build` can look older than their sources after a restore, and their tools rebuild
- Step `assets` clones the assets checkout sparse, with paths readers name alone, as each file adds to a restore

[BASE]:
- `boatparty` builds a base on a builder sandbox by syncing the base ref, running each step and `[base] warm`, and saving its disk as a saved snapshot
- Builders hold no secret, so each store a warm reads answers without credentials
- Sandboxes created where no base exists start its build in the background, and `auto_refresh` rebuilds a stale base after a create
- Failed builds keep the base before them
- Paths enter a base when every new sandbox needs them and no shared store supplies them (toolchain, package stores, installed dependencies)
- Restore time grows with the count of files holding content, so results a shared store returns stay out of a base
- Files enter `stale_inputs` when their change alters what a base holds, and files altering task keys alone (`nx.json`, `.gitignore`) stay out
- Bases going stale faster than they build refresh without end, which bounds what `warm` compiles
- Nix daemon and its sockets stop before a save, and setup step `nix-daemon` restarts the daemon socket after each boot
- Steps read CPU counts at run time, as one base serves sandboxes of every size
- Steps leave Boat's systemd at its installed version

[SECRETS]:
- `[sandbox] environment` names one Boat environment, which holds each store's write credential and a registry pull sign-in read from 1Password
- Sandboxes pin its version at creation, and `boatparty env apply` moves one sandbox to a newer version
- `[run] github_token = true` serves a GitHub token from memory for one command's lifetime, which step `assets` clones with

[CONTAINERS]:
- Each sandbox runs its own Docker engine, so container suites of a started checkout start their containers there
- Containers running at a stop start again at resume, so suites keep their own cleanup
- Docker answers later than a sandbox reports ready, so a step needing it waits on `docker info`
- Use `docs/Infrastructure.md` for container channels and local services

## [05]-[MACHINES]

Machines join through their Forge host row, which supplies each part with no step by hand:
- `boatparty` and the Boat CLI on `PATH`, with one API key as `BOAT_API_KEY` and `BOATPARTY_BOAT_API_KEY` in every shell
- `~/.config/boatparty/account.toml` as a link holding machine identity, pool sizes, idle window and start reserves
- Machine identity joins each project name (`<project>-<machine>`), so sandboxes, labels and local state stay apart per machine on one Boat account
- One `[projects.<project>-<machine>]` table per repository with a `boatparty.toml`
- Linked files take no new project, so commands of a project the file lacks exit 125
- Limits change in the host row, as `boatparty limits set` replaces the link with a regular file
- Pool maintenance (`boatparty doctor`, `pool prune`, `pool --refresh`, `rm`) reaches sandboxes of every checkout on a machine, and its owner runs it

[RESERVE]:
- Linux machines keep one eighth of their physical cores, at least one, free of user, Nix and container work through `AllowedCPUs`
- Forge derives the allowed list from `threads` of a host row, and a row without `threads` reserves nothing
- Nix daemon and Docker containers run in one slice under the same list, apart from system services
- One sccache server per machine runs as a user service, so one job pool bounds compiler processes of every shell
- Nix `cores` times `jobs` equals a machine's allowed threads
- Macs have no CPU sets, so their Nix daemon stays in launchd's `Standard` band, which leaves performance cores to interactive work
- One sandbox bounds a checkout and the reserve bounds a machine, so tools keep their own job counts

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
- Writes take a credential of the Boat environment
- Keys equal across machine and sandbox once inputs they differ in leave the key
- Inputs that differ are variables a distribution sets (`LANGUAGE`), CPU counts, paths under a home folder and versions of preinstalled tools
- Compiler keys equal once each Cargo home is a base directory of sccache and clang searches headers of its Nix sysroot alone
- Macs share Nx results of portable targets, and outputs built for one CPU and system (Rust, C++, Swift, .NET for macOS) stay per platform
- Cache flags in arguments (`--skip-nx-cache`) reach a sandbox, and their cost ends at its vCPUs
- Use `docs/Nx.md` for task keys and Nx's remote cache, and `docs/Infrastructure.md` for cache servers and their routes

## [07]-[CAPACITY]

Boat offers fixed sizes and no custom image, so capacity has one rule per setting:

| [INDEX] | [SETTING]   | [DECLARED_IN]                                | [RULE]                                                             |
| :-----: | :---------- | :------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Size        | `[sandbox] machine`, capped by `max_machine` | Larger size where commands of a role fill its added vCPUs          |
|  [02]   | Pool        | `max_sandboxes` of a project table           | Peak live checkouts of one repository on one machine, and its gate |
|  [03]   | Idle window | `idle_minutes`, which `boatparty` caps at 15 | Shortest window where one more minute costs more than it saves     |
|  [04]   | Starts      | Start reserves of `[account]`                | Starts other tools need stay unused, and `paid_starts` is `false`  |
|  [05]   | Plan        | Boat account                                 | Plan with the lowest price for a month's machine time              |

- Idle windows trade machine time against resumes on a new machine, which restore a disk and count a start
- Boat resumes a stopped sandbox at another size, and `[sandbox] machine` sets the size of sandboxes created after a change
- One cold task runs slower in a sandbox than on a machine with more threads
- Speed comes from shared stores, a warm sandbox and sandboxes side by side
- Test commands spread over a set of sandboxes, each given its index and count
- Executors pass index and count to a runner's own flag (Vitest `--shard`, nextest `--partition`)
- Running sandboxes bill and stopped ones cost nothing, so spend follows idle time more than command time
- Machine time of a month on the spend panel decides a move between plans

## [08]-[MEASURES]

Forge panels read each measure for every machine from one source:

| [INDEX] | [MEASURE]                                                         | [SOURCE]                            |
| :-----: | :---------------------------------------------------------------- | :---------------------------------- |
|  [01]   | Load per logical CPU, CPU pressure                                | Machine collector                   |
|  [02]   | Busy CPU time, and its share in agent and tool processes          | Machine collector, by control group |
|  [03]   | Nx run wall time, lookups that had to run                         | Nx run records                      |
|  [04]   | Compiler store misses                                             | Nx run records, by sccache counters |
|  [05]   | Sandbox preparation, restore wait, kind of start                  | `runs.jsonl` of `boatparty`         |
|  [06]   | Running sandboxes, machine time, account limits, lifecycle events | Boat's OpenTelemetry export         |

- Nx run records state where each run executed, so work that left a machine stays in its measure
- Boat pushes account and sandbox metrics every 60 seconds, and lifecycle events as log records, to the public route of Forge's collector
- Nx run records from sandboxes use the same route
- Figures Boat's export states are read there, and `runs.jsonl` supplies what `boatparty` alone knows
- Webhooks send the same lifecycle events, and take a place once something acts on one
- Benchmarks and timing runs stay in a machine-bound checkout, as a sandbox shares its hardware
- Use `docs/Infrastructure.md` for collectors and panels, and `docs/Nx.md` for run records

## [09]-[CHANGES]

`[commands]` maps each program name to a shell line that runs it inside the repository's Nix shell, and `.config/nix/shells.nix` derives one link per key, first on `PATH` of every shell `flakenv` enters:

```toml
[commands]
nx    = "flakenv exec -- nx"
cargo = "flakenv exec -- cargo"
```

Each change has one owner:
- Command family -> program name in `[commands]` with its shell line
- Program needing dependencies, toolchains or containers of a sandbox -> listed name, and programs editing files or reading Git stay local
- Repository -> `boatparty.toml`, links in its flake shell, a project table per host row, and `boatparty start` in its worktree settings
- Machine -> Forge host row with its name and `threads`, after which its first sandbox builds a base
- Content every sandbox needs -> `[[ensure]]` step with a `check`, which a base builder runs and a sandbox created from its base skips
- Content one kind of work needs -> saved snapshot of its own beside a size, as a shared base charges it to every restore
- Tool store -> shared store where its tool offers one, base otherwise
- Credential -> item in 1Password, then value in the Boat environment
- Test runner -> executor passing sandbox index and count to its runner's shard flag
- Linux jobs on Boat runners -> runner label in Forge, then `nx deploy @rasm/infra`
- Measure -> panel in Forge reading one source
- Use `docs/Workflows.md` for runner labels and jobs
