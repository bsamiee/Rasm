# [COMPUTE]

Editors, agents and their logins stay on the machine holding a checkout, and builds, checks and tests of a worktree run in that worktree's own Boat sandbox through `boatparty`.

## [01]-[PARTS]

Each part has one declaration, in `devSandbox` of a repository's Nix shell file, in a Forge host row, or at Boat:

| [INDEX] | [PART]             | [HOLDS]                                                             | [DECLARED_IN]                     |
| :-----: | :----------------- | :------------------------------------------------------------------ | :-------------------------------- |
|  [01]   | Sandbox definition | Steps, variables, outputs and base of a sandbox                     | `devSandbox.definition`           |
|  [02]   | Program names      | Programs that run in a sandbox, each linked to `boatparty` by Forge | `devSandbox.programs`, `drivers`  |
|  [03]   | Clients            | `boatparty` and the Boat CLI                                        | Forge packages                    |
|  [04]   | Machine            | API key, machine identity, sandbox limits, CPU reserve              | Forge host row                    |
|  [05]   | Start              | `boatparty start` at each worktree creation                         | Worktree policy, written by Forge |
|  [06]   | Base               | Saved snapshot `boatparty` creates new sandboxes from               | `base` of that definition         |
|  [07]   | Shared stores      | Nix paths, Nx results and compiler objects                          | Forge services                    |
|  [08]   | Account state      | Environment values, telemetry endpoint, runner access               | `infra/cloud.ts`                  |
|  [09]   | Commit check       | Check of one commit on a spare sandbox                              | `boatparty run --commit`          |
|  [10]   | Runner labels      | Runner and rerun fallback of each GitHub job                        | Forge, written to `CI_RUNNERS`    |
|  [11]   | Measures           | Panels and alerts for each machine and sandbox                      | Forge                             |

Commands cross from checkout to sandbox and back:

```mermaid
flowchart LR
    checkout(["Checkout<br/>edits, Git, logins"])
    client["boatparty<br/>called by a program name"]
    sandbox["Sandbox<br/>Nix shell, dependencies, outputs, Docker engine"]
    base[("Base<br/>saved snapshot")]
    stores[("Shared stores<br/>Nix paths, Nx results, compiler objects")]

    checkout -->|linked program name| client
    client -->|thin Git pack over SSH| sandbox
    sandbox -->|output, exit status, patch of tracked edits| client
    base -->|creation| sandbox
    sandbox <-->|equal keys| stores
```

## [02]-[PLACEMENT]

Programs that read or write installed dependencies, toolchains, build outputs or a container engine are names Forge links to `boatparty` in each shell, and each call runs by where it is made:
- Linked name an agent or a terminal calls on a machine with sandboxes -> `boatparty` runs it in its checkout's sandbox with arguments unchanged
- Linked name on a machine without sandboxes, inside a sandbox, or from any other caller -> next program so named on `PATH`, which `boatparty` becomes
- Any other program (`git`, `rg`, an editor, an inline script) -> machine holding the checkout
- `boatparty run --commit <rev> -- <command>` -> spare sandbox holding that commit's files, apart from every working tree
- `boatparty serve --forward <local>:<remote> -- <command>` -> dev server in the worktree's sandbox, reached on a local port
- `boatparty serve --expose <port>` -> Boat URL of a sandbox port, opened by its token
- GitHub job -> runner its system's label names

Placement keeps cost and state where they belong:
- Sandboxes cap their commands: a whole-workspace run, a cache bypass or a repeated build fills one sandbox's vCPUs and no machine's
- No command is placed by machine load, as one place holds a worktree's dependencies and build state and no verdict depends on where it ran
- Worktrees with a sandbox hold sources alone, with dependencies and outputs in their sandbox, so a new worktree costs `git worktree add`
- Drivers (`cargo`, `dotnet`, `cmake`, `pnpm`, `uv`, `dev-setup`) link on Linux alone, where a worktree holds nothing for them to load
- Macs keep their dependency folders and drivers for rows only a Mac runs, and names of `devSandbox.programs` link on every system
- Sandboxes belong to worktrees, so a lead agent and its subagents in one worktree run their commands in that worktree's sandboxes
- `boatparty` places overlapping commands of one worktree, and their callers pass no flag
- Rows only another system runs end in a sandbox without running, and rows its caller's system runs go back to that caller as its original call
- Rows with an effect on their caller's machine build in a sandbox and hand that effect back as one command line
- `deploy` runs in its caller's sandbox with the credentials `[run] pass_env` names
- Sandboxes are x86-64 Linux with no GPU, so Apple and arm64 outputs and GPU timings come from their own machines
- Results of Apple targets for a branch come from a Mac checkout of its pushed commits
- Agent harnesses stay on owned machines, as provider terms keep a subscription login off rented ones
- Whole agents in a sandbox run on an API key through `boat prompt`
- GitHub's runners keep macOS jobs and npm publishing, as npm's trusted publisher accepts no Boat runner
- Linux jobs stay on GitHub's runners, free for public repositories, until one needs more disk, cores or memory, or a base to start from

Work bound to a machine runs on that machine, a Mac prepared with `flakenv exec -- dev-setup`:

| [INDEX] | [WORK]                                              | [BOUND_BY]                               |
| :-----: | :-------------------------------------------------- | :--------------------------------------- |
|  [01]   | Effect of `install`                                 | Applications and services of one machine |
|  [02]   | `test-host` of a host Linux lacks                   | Host application installed there         |
|  [03]   | Swift, Metal and Xcode targets, benchmarks included | Apple toolchain and GPU of a Mac         |
|  [04]   | Releases from a local session                       | Credentials of its session               |

- Host suites of an application Linux runs (Blender) run in a sandbox, where drawing uses CPU and software Vulkan
- Benchmarks of suites that run on Linux run in a worktree's sandbox as any linked `nx` call does
- Instruction counts are exact in a sandbox, and wall times compare inside one sandbox alone, as sandboxes of one size differ in speed
- `git bisect run boatparty run --commit BISECT_HEAD -- <command>` searches history with no checkout, and status 125 skips a commit

Forge writes the worktree policy of each machine. Worktree creation runs `dev-setup`, whose step `sandbox` runs `boatparty start`, in the background on an agent host, so a sandbox restores while first edits happen. A worktree whose last thread settles runs `boatparty release`.

## [03]-[RUNS]

One command passes through `boatparty` in order:
1. `boatparty` commits the working tree through a private index, and Git's own index and files stay untouched
2. Objects its sandbox lacks travel as one thin Git pack, and a new sandbox fetches pushed commits from GitHub itself
3. Sandbox rewrites files with changed content alone, so unchanged files keep modification times and builds stay incremental
4. `[[setup]]` steps run once per boot of a sandbox's machine, `[[ensure]]` steps when their key files changed, and `autostart` services start
5. Command runs through `[run] script` in its caller's folder, with `[run.env]`, and its output streams back
6. Tracked files it changed return as one patch, which applies when `git apply --check` passes
7. Line a command wrote to the file `BOATPARTY_HAND_BACK` names runs on its caller through `sh -c`
8. `boatparty` exits with the command's own status, and with a handed-back line's where its command exited 0

Status 125 reports a failure of `boatparty` or its sandbox, with `error.code` under `--json`, where `ok` separates a command that exits 125 itself. A start Boat refuses ends its command with Boat's message and status 125, nothing runs on the machine in its place, and no command already sent is sent twice. Dropped connections leave their command running, and `boatparty` reattaches for 10 minutes before a sandbox ends the command. Interrupt and termination signals end the remote command too, with status 130 and 143.

Files cross by Git's rules:
- Ignored files stay where a command wrote them, so outputs under `.artifacts` and `.cache/.build` sit in a sandbox
- `boatparty fetch` copies a sandbox file or folder back
- Untracked files Git does not ignore travel with each sync, and deletions travel as absences
- Tracked edits of one command (`nx fix`, `hk check`, a formatter) return file by file
- Files a local edit refuses fail their command by name with status 122, and their patch stays in the Git folder as `boatparty-pullback-<id>.patch`
- Files staged as new arrive as intent-to-add entries
- Lockfiles `.gitattributes` marks `-diff` return as binary patches, which apply to a byte-identical local file alone
- Commits, tags and stashes a command creates stay in its sandbox, as a patch returns file content alone
- Paths outside a checkout cross where an argument names them, and a file a command writes under `/tmp` stays in its sandbox
- Paths of a sandbox checkout in a command's output read as its caller's root
- Variables reach a sandbox through `[run.env]` and `[run] pass_env` alone, so a cache or target folder moved in a calling shell stays local
- Standard input that is a pipe or a file reaches its command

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
- Extra starts draw on the account wallet, so a start past an included window is paid while the wallet holds money

[DEFINITION]: `devSandbox.definition` states each need of a sandbox under the key matching how the need changes, and Forge's shell builder writes it as `boatparty.toml`, an ignored link at each checkout root.

| [INDEX] | [NEED]                                                  | [SECTION]                                        |
| :-----: | :------------------------------------------------------ | :----------------------------------------------- |
|  [01]   | State a boot loses (mounts, kernel settings)            | `[[setup]]` step with a `check`                  |
|  [02]   | Content keyed by files (toolchain, tools, dependencies) | `[[ensure]]` step with `key_files` and a `check` |
|  [03]   | Process commands need running beside them               | `[[service]]` with `autostart` and a `check`     |
|  [04]   | Variables of every command                              | `[run.env]`                                      |
|  [05]   | History `nx affected` and release tags compare against  | `[sync] history = "full"`                        |
|  [06]   | Build outputs and tool caches                           | `[build] output_dirs`                            |
|  [07]   | Values no commit can hold                               | Boat environment                                 |

- Forge's builder adds its own steps ahead of a repository's, with the cache and telemetry rows of `[run.env]` and one `sccache` service
- Step `nix` installs static Nix for one user with no daemon, and `tools` fetches `flakenv`, `sccache` and the `default` shell by store path
- Those paths are x86-64 Linux ones on every caller, so a Mac and a Linux machine write one definition and name one base
- Sandboxes created from a base record each `[[ensure]]` key on a passing `check` and skip the step
- Sandboxes keep the disk they were created with, so a need of every sandbox is an `[[ensure]]` step, which reaches old ones at their next command
- Setup lowers `kernel.perf_event_paranoid` at each boot, as Boat's default closes the hardware counters `nx bench` reads
- `[run.env]` sets `XDG_CACHE_HOME` to `$HOME/.local/cache`, as a snapshot drops `~/.cache`, `/tmp` and `/var/tmp`
- Step `machine-id` binds a sandbox's first machine id over each later machine's, as Nx names its task database by that id
- `[run] ram_tmp` is `false`, as an in-memory `TMPDIR` holds memory while a compiler server its command started still runs
- `boatparty` rounds modification times under `output_dirs` down to whole seconds after each command, as a restore truncates them
- Outputs outside `.artifacts` and `.cache/.build` can look older than their sources after a restore, and their tools rebuild
- Step `assets` clones the assets checkout sparse, with paths readers name alone, as each file adds to a restore

[BASE]:
- Builders sync a commit of the default remote branch, run each step and `[base] warm`, and save their disk as their project's base
- Builders hold no secret, so each store a warm reads answers without credentials
- `boatparty start` builds a base Boat lacks or one `max_age_hours` old, in the background, where its checkout's commit is on that branch
- Failed builds keep the base before them
- Refreshed bases reach sandboxes created after them alone
- Paths enter a base when every new sandbox needs them and no shared store supplies them (toolchain, package stores, installed dependencies)
- Restore time grows with the count of files holding content, so results a shared store returns stay out of a base
- `warm` packs each package store and Python environment into one squashfs image and empties its folder, as each restored file costs time
- Setup step `images` mounts each image under an overlay at each boot, as Forge's steps do for the Nix store, and uv keeps no cache
- Base names hash their steps, `warm`, history mode and environment, and step `tools` holds the shell's store path, so a moved shell names a new base
- `stale_inputs` stays unset, as a lockfile's change costs a new sandbox one install and a new base its whole build
- `warm` reads the project graph and fetches Cargo's packages, and compiles nothing, as shared stores return compiled results
- Steps read CPU counts at run time, as one base serves sandboxes of every size
- Steps leave Boat's systemd at its installed version

[SECRETS]:
- `[sandbox] environment` names one Boat environment, which holds each store's write credential and a registry pull sign-in read from 1Password
- `nx deploy @rasm/infra` is the one writer of its values
- Sandboxes pin its version at creation, and `boatparty status` names each sandbox behind its environment
- `[run] github_token = true` serves a GitHub token from memory for one command's lifetime, which step `assets` clones with

[CONTAINERS]:
- Each sandbox runs its own Docker engine, so container suites of a worktree start their containers there
- Suites and their engine share one sandbox, as each request to a distant engine pays a round trip
- Snapshots keep containers, named volumes and tagged images, and drop Docker's build cache and untagged images
- Suites pull their images by digest when they run, so no base holds one
- Containers running at a stop start again at resume, so suites keep their own cleanup
- Boat pulls each restarted container's registry image again at a resume, so a private or rate-limited registry needs the environment's sign-in
- Docker answers later than a sandbox reports ready, so a step needing it waits on `docker info`
- Use `docs/Infrastructure.md` for container channels and local services

## [05]-[MACHINES]

Machines join through their Forge host row, which supplies each part with no step by hand:
- `boatparty` and the Boat CLI on `PATH`, with one API key as `BOAT_API_KEY` and `BOATPARTY_BOAT_API_KEY` in every shell
- `~/.config/boatparty/account.toml` as a link holding machine identity, pool size, idle window, start cap, spares and a speed floor for spares
- Machine identity joins each project name (`<project>-<machine>`), so sandboxes, labels and local state stay apart per machine on one Boat account
- Linked files name no repository, as a project absent from `account.toml` takes its `[defaults]`
- Limits change in the host row
- Worktree policy with its creation command locked, which the worktree tool loads at its start
- Agent command timeouts Forge sets above `acquire_wait_seconds`, so a wait for a sandbox ends in `boatparty`'s own message
- Rows of machines without sandboxes supply clients, key and worktree policy alone
- `boatparty rm`, with `--unused` and `--base`, reaches sandboxes and bases of every checkout on a machine, and its owner runs it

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

| [INDEX] | [SETTING]   | [DECLARED_IN]                                  | [RULE]                                                              |
| :-----: | :---------- | :--------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | Size        | `[sandbox] machine`, else the host row's       | Cheapest size holding peak CPU and memory of a role's commands      |
|  [02]   | Pool        | `max_sandboxes` of `account.toml`              | Above worktrees one repository holds on a machine at once           |
|  [03]   | Idle window | `idle_minutes` of the host row                 | Shortest window where one more minute costs more than it saves      |
|  [04]   | Starts      | `starts_per_hour`, extra starts of the account | Starts past included windows are paid, and an alert reads their use |
|  [05]   | Plan        | Boat account                                   | Plan with the lowest price for a month's machine time               |

- Pools at their cap move an idle sandbox to another worktree, which costs its first owner a new sandbox, and stopped sandboxes cost nothing
- Commit checks run on a spare sandbox of their project's pool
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

`devSandbox` names the programs Forge's shell builder links to `boatparty`, first on `PATH` of every shell `flakenv` enters, and `[run] script` runs each inside the repository's Nix shell:

```nix
devSandbox = {
  programs = [
    "<program>"
    pkgs.<package>
  ];
  definition.run.script = "flakenv exec --";
};
```

Each change has one owner:
- Command family -> program name or package in `devSandbox.programs`
- Repository -> `devSandbox` in its Nix shell file
- Machine -> Forge host row with its name and `threads`, after which its first sandbox builds a base
- Machine leaving sandboxes -> Forge host row without `sandboxes`
- Limit of a pool, idle window or start -> Forge host row
- Content every sandbox needs -> `[[ensure]]` step with a `check`, which a base builder runs and a sandbox created from its base skips
- Content one kind of work needs -> `[[ensure]]` step keyed by that work's own lockfile, as a base charges its files to every restore
- Tool store -> shared store where its tool offers one, base otherwise
- Credential -> item in 1Password, then `nx deploy @rasm/infra`
- Test runner -> executor passing sandbox index and count to its runner's shard flag, with both in its task key
- Linux jobs on Boat runners -> runner label and fallback in Forge, then `nx deploy @rasm/infra`
- Measure -> panel in Forge reading one source
- Use `docs/Workflows.md` for runner labels and jobs
