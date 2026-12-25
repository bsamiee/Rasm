# [COMPUTE]

Editors, agents and their logins stay on the machine holding a checkout. Programs that compile, test or load installed dependencies run in a Boat sandbox of that checkout through `boatparty`, or on that machine while it has free threads.

## [01]-[PARTS]

Each part has one declaration, in a repository file or in Forge:

| [INDEX] | [PART]             | [HOLDS]                                                         | [DECLARED_IN]                              |
| :-----: | :----------------- | :-------------------------------------------------------------- | :----------------------------------------- |
|  [01]   | Engine             | `boatparty`: sync, placement, sandboxes of a project, records   | Repository `bsamiee/boatparty`             |
|  [02]   | Engine release     | Commit of that engine every machine runs                        | Forge `packages/boatparty.nix`             |
|  [03]   | Sandbox definition | Project, size, environment, steps, services, variables and base | `devSandbox.definition` and shell parts    |
|  [04]   | Linked names       | Programs that run in a sandbox when called by name              | `devSandbox.programs` and `drivers`        |
|  [05]   | Project file       | `boatparty.toml`, an ignored link at each checkout root         | Forge's shell builder, at shell entry      |
|  [06]   | Machine            | Machine name, sandbox limits, API key and command wait          | Forge host row                             |
|  [07]   | Worktree scripts   | `dev-setup` at creation on a Mac, `boatparty release` at an end | T3 Code policy, written by Forge           |
|  [08]   | Base               | Saved snapshot new sandboxes start from                         | `base` of a definition                     |
|  [09]   | Shared stores      | Nix paths, Nx results and compiler objects                      | Forge services, written into `[run.env]`   |
|  [10]   | Account state      | Environment values, telemetry endpoint and runner access        | `infra/cloud-resources.ts`                 |
|  [11]   | Other systems      | `run-on`, which runs a command in a checkout on another system  | Forge `modules/dev/run-on.nix`             |
|  [12]   | Runner labels      | Runner of each GitHub job by system                             | Forge, written to `CI_RUNNERS`             |
|  [13]   | Measures           | Collectors, panels and alert rules                              | Forge `modules/services/observability.nix` |
|  [14]   | Alert task         | T3 Code task a fired rule starts an agent through               | T3 Code, its address in 1Password          |

- `boatparty.toml` holds every row a sandbox runs, so a definition is read there and changed at its source
- Rows of a toolchain (install steps, package stores, build folders, variables) come from that toolchain's shell part
- Rows every sandbox needs come from Forge's shell builder, and `devSandbox.definition` holds what a repository alone knows
- Use `README.md` of `bsamiee/boatparty` for each key, placement arithmetic, stop rules and splits
- Use `docs/json.md` there for record fields and error codes

Commands cross from checkout to sandbox and back:

```mermaid
flowchart LR
    checkout(["Checkout<br/>edits, Git, logins"])
    client["boatparty<br/>called under a linked name"]
    sandbox["Sandbox<br/>Nix shell, dependencies, outputs, Docker engine"]
    base[("Base<br/>saved snapshot")]
    stores[("Shared stores<br/>Nix paths, Nx results, compiler objects")]

    checkout -->|linked name and arguments| client
    client -->|thin Git pack over SSH| sandbox
    sandbox -->|output, exit status, patch of tracked edits, handed-back command| client
    base -->|creation| sandbox
    sandbox <-->|equal keys| stores
```

## [02]-[PLACEMENT]

`devSandbox` in `.config/nix/shells.nix` states a repository's linked names beside its sandbox definition:

```nix
devSandbox = {
  programs = [ "<program>" ];
  warm = [ "<command>" ];
  definition.project.name = "<project>";
};
```

[LINKED_NAMES]:
- `programs` names programs of `node_modules/.bin` and `.venv/bin` (`nx`, `tsc`, `vitest`), as their names stand in no file before an install
- `drivers` links each toolchain's build programs (`cargo`, `dotnet`, `cmake`, `pnpm`, `uv`, and on Linux `swift` and `swiftc`) and `dev-setup`
- `drivers` is on for Linux alone unless stated, as a Mac keeps dependency folders and real drivers for targets it alone runs
- Forge links `npx`, `ty` and `docker` where a shell or the definition holds what they read
- Checkers of named files (`ty`, `oxlint`) link on Linux alone, as a Mac's own dependency folders serve them in less time than a sync takes
- `hk` never links, and `BOATPARTY` in its configuration keeps each tool a step starts on the same machine
- Files of its Node and Python steps go to a sandbox as one run where a checkout holds no `node_modules` or no generated `infra/sdks`
- Programs a Nix shell supplies whole (`ruff`, `rustfmt`, `clang-format`) stay unlinked, and `bash`, `git`, `nix`, `sh` and `ssh` never link
- Links point at the engine of the system profile, and a machine without one runs the next program of each name
- `[run] script` runs each linked call inside the repository's Nix shell
- `[run] local` lists calls of linked names that run on the calling machine, written by Forge from each toolchain's group

Shell entry links each name to `boatparty` ahead of every other `PATH` entry, and a call runs by its caller, checkout and arguments:
- Linked name an agent or a terminal calls in a checkout of a machine with sandboxes -> checkout's sandbox, arguments unchanged
- Linked name of a definition with rows naming the host, on a Linux machine with free threads -> workspace on that machine
- Linked name from any other caller (a language server, an editor task) -> next program of that name on `PATH`
- Linked name in a sandbox, on a machine without sandboxes, in a checkout with no project file, or with `BOATPARTY` set -> next program
- Driver call that needs sources alone (`cargo fmt`, `uv lock`, `uv run --script`, `<driver> --version`) -> calling machine
- Linked name whose program sits inside its checkout (`nx` of a Mac's `node_modules/.bin`) -> calling machine while its past runs end no later there
- Nx graph query (`nx show`, `nx graph`, `nx report`, `nx list`) -> calling machine where its checkout holds `node_modules`, its sandbox otherwise
- `docker` call -> sandbox holding its checkout's containers, beside a command running there
- Linked name with an argument path outside its checkout -> sandbox, where files and folders to 64 MiB travel there and back
- Linked command listening on a TCP port -> sandbox, with that port forwarded to its caller's loopback address
- Any other program (`git`, `nix`, `rg`, a formatter, an inline script) -> machine holding the checkout
- `boatparty run --commit <rev> -- <command>` -> spare sandbox holding that commit's files, apart from every working tree
- `boatparty serve --forward <local>:<remote> -- <command>` -> long process in the checkout's sandbox, reached on a local port
- `boatparty serve --expose <port>` -> Boat URL of a sandbox port, opened by its access token
- `boatparty serve --expose 5173 --ready-port 5173 nx serve @rasm/portfolio --host 0.0.0.0` -> page and its edits live at that URL, for the owner
- Message log inspector of such a page listens on the sandbox's loopback alone, so a browser refuses it behind a Boat URL, and the page works
- GitHub job -> runner its system's label names

Callers count as an agent or a terminal by a terminal on a standard stream or by `BOATPARTY_ROUTE`, set by Forge for each agent harness. Tools under `.cache/editor-tools` drop linked names from `PATH`, so a language server's `cargo check` starts no sandbox.

[HOST]:
- Commands run in a workspace on their calling machine only where a row of their definition names the host, on Linux alone
- Workspaces take the sync as a sandbox does and run the rows naming the host, and a row that states nothing never runs on a machine
- Commands take a workspace ahead of a sandbox where their past runs ended no later there, and at once where no sandbox is ready
- Workspace commands run under a grant of threads their kernel enforces, sized by their past peak, so none fills its machine
- Commands wait for a sandbox while a task of their machine waits for a CPU, or where under one thread is free
- Steps failing in a workspace send their command to a sandbox, and that machine serves the definition again once the row's text changes
- Workspace commands get their calling shell's variables in place of a Boat environment, so a secret reaches one through that shell
- Forge names the host on a definition's rows only where every `ensure` row its repository states names it, so a workspace prepares in full
- `serve`, shell lines and `docker` calls take a sandbox alone

Placement follows where capacity, state and credentials are:
- Sandboxes cap their commands: a whole-workspace run, a cache bypass or a repeated build fills one sandbox's vCPUs and no machine's
- Subagents work in their parent's checkout, and their commands overlap as any others do
- No verdict depends on where a command ran, as sandbox and workspace enter the Nix shell their checkout's files state
- Checkouts of a Linux agent host hold sources alone, so a new worktree costs `git worktree add` and a removed one deletes few files
- `deploy` runs in its caller's sandbox with the credentials `[run] pass_env` names
- Sandboxes are x86-64 Linux with no GPU, so Apple and arm64 outputs and GPU timings come from their own machines
- Agent harnesses stay on owned machines, as provider terms keep a subscription login off rented ones
- Whole agents in a sandbox run on an API key through `boat prompt`
- GitHub's runners keep macOS jobs and npm publishing, as npm's trusted publishing accepts no Boat runner
- Linux jobs stay on GitHub's runners until one needs more disk, cores or memory, and then take a Boat runner label
- Jobs needing a base's content call `boatparty run --commit` from GitHub's runner

Work only one system or machine can do reaches it inside the same call:

| [INDEX] | [WORK]                                              | [BOUND_BY]                               | [REACHED_BY]                          |
| :-----: | :-------------------------------------------------- | :--------------------------------------- | :------------------------------------ |
|  [01]   | Swift, Metal and Xcode targets, benchmarks included | Apple toolchain and GPU of a Mac         | Mac caller, or `run-on` from Linux    |
|  [02]   | `test-host` of a host Linux lacks                   | Host application installed there         | Caller of that system, or `run-on`    |
|  [03]   | Effect of `install`                                 | Applications and services of one machine | Sandbox build, then `boatparty fetch` |

- AppKit and SwiftUI type checks run on Linux through `swiftc` with the shell's `MACOS_SDKROOT` and `MACOS_RESOURCE_DIR`, in a sandbox
- Targets only some systems run stay in every system's graph, and other systems end each without running it
- Sandbox runs hand targets of their caller's system back as the original call, run on that caller once file changes return
- Runs fail only where every named target is one no system of that run takes, and each run lists targets it did not run
- Runs whose last line starts with `unchecked:` prove nothing about the targets it lists, whatever their status
- Sandbox runs hand Mac-only targets to `run-on darwin nx run-many`, where a call names project and target and `REMOTE_PLATFORMS` holds `darwin`
- `run-on` sends its checkout's files to the Mac over Git, runs its command in a checkout kept there per running call, and brings tracked edits back
- `run-on darwin` runs its command in the login session of the Mac's user, so code signing and per-user services answer it
- Stopping a `run-on` call ends its command on the Mac
- `run-on darwin --detach <command>` leaves its command running there, and `run-on darwin` alone returns its output, status and tracked edits
- Calls naming no such target (`nx affected -t check`) list Mac targets with the command that runs each, so a wide run from Linux loads no Mac
- Status 125 of `run-on` means the Mac gave no result, and a call whose Linux targets ran keeps their status then
- `run-on darwin <command>` runs any other program there (`xcodebuild`, `xcrun`)
- Host suites of an application Linux runs (Blender, headless Rhino) run in a sandbox, where drawing uses CPU and software Vulkan
- Benchmarks of suites that run on Linux run in a sandbox as any linked `nx` call does
- Instruction counts are exact in a sandbox, and wall times compare inside one sandbox alone, as sandboxes of one size differ in speed
- `git bisect run boatparty run --commit BISECT_HEAD -- <command>` searches history with no checkout, and status 125 skips a commit
- Use `docs/Nx.md` for targets limited to a system and commands handed back to a caller

T3 Code runs the worktree scripts of Forge's policy:
- Creation on a Linux agent host runs nothing, as a sandbox prepares itself at the first linked command
- `dev-setup` typed there is a linked name and runs in the checkout's sandbox
- Creation on a Mac runs `dev-setup` in the background, its real program there, which prepares dependency folders
- Commands of agents, scripts and SSH sessions wait for the shell their files state, and a prompt enters the held one at once
- `boatparty release` runs once a worktree's last thread finishes, and leaves its sandbox running for the next checkout

## [03]-[RUNS]

One linked call passes through `boatparty` in order:
1. `boatparty` takes its checkout's sandbox, a ready spare or a workspace, whichever serves first, and a helper starts a sandbox where none is
2. Working tree becomes one commit through a private index, and Git's own index and files stay untouched
3. Objects a sandbox lacks go as one thin Git pack over SSH, and a new sandbox fetches pushed commits from GitHub itself
4. Sandbox rewrites files with changed content alone, so unchanged files keep modification times and builds stay incremental
5. `[[setup]]` steps run once per boot, `[[ensure]]` steps where their key changed or a `check` fails, and each `[[service]]` starts
6. Command runs in its caller's folder, with `[run.env]` and each caller variable `[run] pass_env` names
7. Output streams back, with its caller's checkout root in place of the sandbox's own path
8. Tracked files a command changed return as one patch, applied file by file
9. Line a command wrote to the file `BOATPARTY_HAND_BACK` names runs on its caller through `sh -c`
10. `boatparty` exits with its command's status, and with a handed-back line's where its command exited 0

Statuses other than a command's own name what failed:

| [INDEX] | [STATUS]     | [MEANS]                                                               |
| :-----: | :----------- | :-------------------------------------------------------------------- |
|  [01]   | `122`        | Command exited 0 and a file it changed was refused or not fetched     |
|  [02]   | `125`        | `boatparty` or its sandbox failed, with its message on standard error |
|  [03]   | `126`, `127` | Next program of a linked name failed to start, or `PATH` holds none   |
|  [04]   | `130`, `143` | Interrupt or termination signal, sent on to the remote command        |

- Commands end with Boat's message once no sandbox came inside `acquire_wait_seconds` and their machine had no turn
- Lost connections send again only a command that never started, so no command runs twice
- Dropped connections leave their command running while `boatparty` reattaches, and a sandbox ends a command nothing reattached to
- Commands reading a pipe or a file on standard input stay on one connection and end with it
- Commands a killed client left running are cancelled before their checkout's next command syncs
- `boatparty --json run` states `error.code` for a failure of its own, apart from a command that exits 125 itself

Files cross by Git's rules:
- Ignored files stay where a command wrote them, so outputs under `.artifacts` and `.cache/.build` sit in a sandbox
- `boatparty fetch <path> <destination>` copies a sandbox file or folder to its caller
- Untracked files Git does not ignore go with each sync, and deletions go as absences
- Ignore rules of `core.excludesFile` and `.git/info/exclude` go with each sync, so a file they alone ignore stays where it was written
- Tracked edits of one command (`nx fix`, `hk check`, a formatter) return file by file
- Files with a conflicting local edit keep it, and their command names each and ends with status 122
- Refused patches stay in the Git folder as `boatparty-pullback-<id>.patch`, as do edits of a command its kernel killed
- Files staged as new arrive as intent-to-add entries
- Lockfiles `.gitattributes` marks `-diff` return as binary patches, applying to a byte-identical local file alone
- Commits, tags and stashes a command creates stay in its sandbox, as a patch returns file content alone
- Absolute paths under a checkout root resolve in a sandbox unchanged, through a link from that root to its sandbox checkout
- Paths outside a checkout cross where an argument names them, and any other file a command writes there (under `/tmp`) stays in its sandbox
- Variables reach a sandbox through `[run.env]` and `[run] pass_env` alone, so a cache or target folder moved in a calling shell stays local
- Standard input that is a pipe or a file reaches its command, and a terminal's does not

## [04]-[SANDBOXES]

[LIFETIME]:
- Each checkout keeps one sandbox of its project and returns to it, so installed dependencies and build outputs stay between commands
- Released sandboxes and sandboxes of deleted worktrees pass to the next checkout that asks
- Commands create no sandbox: one detached helper per project starts each as a command needs it, keeps spares ready and builds its base
- Spares follow the steps, key files and base of the default branch
- Commands take the free sandbox their checkout used last, then the one holding most of its steps, then one no checkout used
- Sandboxes another checkout takes return each build folder to its base's state, as build state of one checkout fills a disk for the next
- Sandboxes with no free disk, a refused pack or a failed step leave the free ones, and one with a stalled restore or failing steps is replaced
- Boat bounds an account by its sandboxes at once and its starts per minute, hour and day, and names the time its next start frees
- Helpers ask for no start while Boat refuses them, and a command then takes an idle sandbox of another checkout or waits for one
- Boat draws machines of differing speed under one size, so commands take a spare below `min_thread_mib_per_second` last
- Sandboxes run with snapshots off, as Boat's first save on each new machine sends its whole disk while a first command compiles
- Stopped sandboxes are gone with their build outputs, and a checkout's next command takes a spare or a new sandbox from its base

[DEFINITION]: `devSandbox.definition` holds the keys of `boatparty.toml` a repository alone knows, each need under the key matching how it changes.

| [INDEX] | [NEED]                                                 | [KEY]                                            |
| :-----: | :----------------------------------------------------- | :----------------------------------------------- |
|  [01]   | State a boot loses (mounts, kernel settings)           | `[[setup]]` step with a `check`                  |
|  [02]   | Content keyed by files (installed dependencies)        | `[[ensure]]` step with `key_files` and a `check` |
|  [03]   | State one checkout derived (build folders)             | `[[ensure]]` step with `key_checkout`            |
|  [04]   | Process commands need running beside them              | `[[service]]` with a `start` and a `check`       |
|  [05]   | Row a workspace on a calling machine can run           | `runs_on` naming the host on that row            |
|  [06]   | Variables of every command                             | `[run.env]`                                      |
|  [07]   | Caller variables a command receives                    | `[run] pass_env`                                 |
|  [08]   | History `nx affected` and release tags compare against | `[sync] history = "full"`                        |
|  [09]   | Calls split across sandboxes                           | `[run.shards]`                                   |
|  [10]   | Values no commit can hold                              | Boat environment of `[sandbox] environment`      |

- Forge's builder adds its steps ahead of a repository's, the cache and telemetry rows of `[run.env]`, and one `sccache` service
- Repository keys replace Forge's where both state one, and steps run in file order, every setup step ahead of every ensure step
- Toolchains of a shell state its package stores, build folder, lockfiles, variables, warm-up and split options, and Forge writes the steps
- Setup step `store` mounts a base's Nix store image under an overlay, and passes where a sandbox holds none
- Step `nix` installs static Nix for one user with no daemon, as a daemon started during a restore keeps a slow view of `/nix`
- Step `tools` fetches `flakenv`, `sccache` and the `default` shell by store path, with no flake fetch and no evaluation
- Step text holds x86-64 Linux store paths on every caller, so a Mac and a Linux machine write one definition and save one base
- Sandboxes created from a base hold its record of each `[[ensure]]` key and skip the step, and a step with `key_files` and no record runs
- Sandboxes keep the disk of their creation, so a need of every sandbox is an `[[ensure]]` step, reaching old ones at their next command
- Each toolchain with a lockfile gets one step (`pnpm`, `uv`, a folder's own), keyed by that lock and a digest of its setup scripts
- Lock moves rerun their own install, and a Forge move reruns `tools` alone
- Step `outputs` returns each build folder a toolchain states to its base's state once another checkout's command arrives
- Package stores stay across checkouts, as their entries are keyed by content and serve every checkout alike
- Step `machine-id` binds a sandbox's first machine id over each later machine's, as Nx names its task database by that id
- `devSandbox.sysctl` states kernel settings of each boot: `kernel.perf_event_paranoid` for `nx bench`, `kernel.yama.ptrace_scope` for attaching tests
- `net.ipv6.conf.default.addr_gen_mode` there gives a new interface no address, as Chromium drops queued requests once a container's appears
- `[run.env]` sets `SHLVL`, as Ubuntu's Bash reads Boat's `~/.bashrc` over the shell's variables at a level below 2
- `[run.env]` sets `XDG_CACHE_HOME` to `$HOME/.local/cache`, as a snapshot drops `~/.cache`, `/tmp`, `/var/tmp` and `/var/cache`
- Caches growing by one file a run (`NODE_COMPILE_CACHE`) sit under `~/.cache`, so no snapshot holds them
- Service `sccache` starts one compiler server with a temp folder of its own, as a server a test started keeps that test's deleted folder
- Step `codegen` generates the ignored sources `hk` reads, and its failure stops no command, as a broken Nx graph would otherwise end every one
- Step `codegen` keys on `infra/Pulumi.json` and `**/codegen.ts`, a Git pathspec the engine resolves in the synced tree
- Lockfile and Forge moves rerun no `codegen`, as a sandbox's next base holds newer sources
- Step `assets` clones the assets checkout sparse, with the files Linux suites read alone, as each file adds to a restore
- Settings changing a verdict, a cache key or a test result sit in the repository, as a sandbox reads no home folder's configuration

[BASE]:
- That helper builds a base Boat lacks, an aged one or one of another definition, in a checkout at a commit of its default remote branch
- Each base builds on a new blank builder, saved while it runs and deleted after, so a base holds what its steps wrote alone
- Builders attach no environment, so a base holds no credential
- Failed builds keep the base before them, and refreshed bases reach sandboxes created after them alone
- Bases take one name per project on every machine (`bp-<project>`), so Boat keeps the files its sandboxes open first across saves
- Step `tools` holds the shell's store path, so a moved shell saves its base again
- `stale_inputs` stays unset, as a lockfile's change costs a new sandbox one install and a new base its whole build
- Paths enter a base when every new sandbox needs them and no shared store supplies them (shell closure, package stores, dependencies)
- Restore time grows with the count of files holding content, so `warm` compiles nothing and shared stores return compiled results
- `devSandbox.warm` lists commands a base runs first (Rasm reads its project graph), beside each toolchain's own (`cargo fetch`)
- Bases pack each package store, Python environment and compiled build folder into one squashfs image and empty its folder
- Setup step `images` mounts each image under an overlay at each boot, as `store` does for the Nix store
- Step `snapshot-scope` writes `.boatignore` rules for package stores under the home folder, as Boat obeys none in `/usr`, `/etc` or `/boot`
- Emptying a packed folder alone keeps `/usr/local/cargo` out of a base
- Overlay writes end with their sandbox, so each new one fetches again a package newer than its image
- `uv` installs by copy and keeps no cache in a sandbox, so each Python environment is whole inside its image
- Steps read CPU counts at run time and leave Boat's systemd at its installed version

[SECRETS]:
- `[sandbox] environment` names one Boat environment, holding each shared store's write credential and a registry sign-in
- `infra/cloud-resources.ts` writes one environment per repository from 1Password at `nx deploy @rasm/infra`, and `boatparty` handles no secret
- Each apply that changes an environment replaces it whole as one version, so a variable dropped from `infra/repositories.ts` leaves Boat too
- Each run moves its sandbox to that environment's newest version, so a changed value reaches a sandbox at its next command
- `[run] github_token = true` serves a GitHub token from memory for one command's lifetime, for Git in steps and commands

[CONTAINERS]:
- `devSandbox.docker` gives each sandbox Forge's Docker engine over Boat's stock one, as suites need the release hosts run
- `docker` is a linked name, so container suites of a checkout start their containers in its sandbox
- Suites and their engine share one sandbox, as each request to a distant engine pays a round trip
- Snapshots keep containers, named volumes and tagged images, and drop Docker's build cache and untagged images
- Suites pull their images by digest when they run, so no base holds one
- Forge's ensure step `docker` starts that engine at a sandbox's first command after each boot, as its Nix store mounts then
- Use `docs/Infrastructure.md` for container channels and local services

## [05]-[MACHINES]

Machines run linked names in sandboxes where their Forge host row states `sandboxes`, and that row supplies each part with no step by hand:
- `boatparty` and the Boat CLI on `PATH`, with one API key as `BOAT_API_KEY` and `BOATPARTY_BOAT_API_KEY` in every shell
- `~/.config/boatparty/account.toml` as a link, with the row's name as `[account] machine` and its limits as `[defaults]`
- Machine names join each project name (`<project>-<machine>`), so sandboxes, labels and local state stay apart per machine on one Boat account
- `[defaults]` serves every project and names no repository, and `boatparty` writes no account file, so limits change in host rows
- `BOATPARTY_ROUTE` in each agent harness's environment, as an agent's shell holds no terminal
- Harness command timeouts of `acquire_wait_seconds` and `startSeconds` together, so a wait for a sandbox ends in `boatparty`'s own message
- T3 Code's policy with its worktree scripts locked, read when T3 Code's server starts
- Rows without `sandboxes` supply clients and key alone, and each linked name there runs its next program
- `boatparty status` lists a project's sandboxes and workspaces with their leases, base and start counts
- `boatparty status` and a checkout's first command say where its definition is older than the one its base was saved from
- `boatparty rm` deletes one sandbox or workspace, or the base (`--base`)
- Machine owners run `boatparty rm`, as a project's sandboxes and base serve every checkout of a machine
- Engine releases reach a machine at its Forge switch, as a machine runs its own engine whatever a repository pins

[CPU]:
- Slices `system`, `user` and `batch` of a NixOS agent host hold equal CPU weight, so system services keep their share while agents fill every thread
- Nix daemon and Docker containers run in slice `batch`, apart from system services
- Workspace commands run under their thread grant, so a machine serving its own commands keeps threads for its sessions
- `systemd-oomd` ends one control group under lasting memory pressure or full swap, so a machine short of memory stays reachable
- One sccache server per machine runs as a user service, so one job limit bounds compiler processes of every shell
- Host rows state Nix `cores` and `jobs`
- Macs have no CPU sets, and Forge bounds no agent work there, so each build program runs at its caller's priority
- Mac Nix daemons and sccache servers run in launchd's interactive band at nice 20, as its daemon band runs their compilers at a quarter of that speed
- One sandbox bounds a command, so tools keep their own job counts

[DISKS]:
- NixOS agent hosts with a second disk hold `/home`, `/tmp` and `/var/tmp` on one XFS file system of that disk
- Btrfs stalls every reader of a subvolume behind each delete, rename and overwrite in it, so system, Nix store and logs alone keep it
- Scratch goes in `/tmp`, which an agent host empties at boot
- Files unchanged for a day leave `/tmp` and `/var/tmp` at a daily run, so scratch of an ended session goes without its session

## [06]-[STORES]

Sandboxes of every machine run one Nix closure at one checkout path, so they hit each other's entries in full, and a machine hits a sandbox's entry under an equal key:

| [INDEX] | [STORE]                               | [SHARED_BY]                       | [REACHED_BY]                                        |
| :-----: | :------------------------------------ | :-------------------------------- | :-------------------------------------------------- |
|  [01]   | Nix store paths                       | Every machine, sandbox and runner | Nix settings step `nix` installs                    |
|  [02]   | Nx task results                       | Sandboxes and Linux machines      | `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` in `[run.env]` |
|  [03]   | Compiler, vcpkg and clang-tidy stores | Sandboxes and Linux machines      | One store with a prefix per tool, in `[run.env]`    |
|  [04]   | Package, download and browser stores  | Sandboxes of one base             | Base, one image per store                           |
|  [05]   | Project graph and plugin state        | One sandbox                       | Its disk                                            |
|  [06]   | Build outputs and tool caches         | One sandbox, for one checkout     | Its disk                                            |

- Tools with a remote store share it, tools with a download store alone keep it in a base, and state derived from one checkout stays with it
- Shared stores answer reads without a credential, so a base builder restores what other machines computed
- Writes take a credential of the Boat environment, and an Nx client without one skips its upload
- Keys equal across machine and sandbox once inputs they differ in leave the key
- Inputs that differ are variables a distribution sets (`LANGUAGE`), CPU counts, paths under a home folder and versions of preinstalled tools
- Boat's own image differs between sandboxes, so no key reads a tool outside the Nix closure
- Sandbox checkouts sit at `/home/user/<project>` whatever machine created them, so keys holding a path stay equal across sandboxes
- Macs share a result where its task's key holds no native tool bytes and its output fits every system
- Outputs built for one CPU and system (Rust, C++, Swift, .NET for macOS) stay per platform
- Workspace members compile with no incremental set in a sandbox, as on a host, so `sccache` stores them as it stores their dependencies
- Cargo keeps every superseded incremental set and `sccache` stores no crate compiled with one, so no profile or variable turns them on
- Each sandbox computes its own project graph, as a Linux agent host holds no dependency folders to compute one from
- Sandboxes missing one key at once each compute it, on sandbox time and no machine CPU
- Cache flags in arguments (`--skip-nx-cache`) reach a sandbox, and their load ends at its vCPUs
- Use `docs/Nx.md` for task keys and Nx's remote cache, and `docs/Infrastructure.md` for cache servers, their routes and compile keys

## [07]-[CAPACITY]

Boat offers fixed sizes and no custom image, and creates each sandbox as a command needs it, so capacity has one rule per key of `sandboxes.account.defaults` in a Forge host row:

| [INDEX] | [SETTING]    | [KEY]                             | [RULE]                                                                |
| :-----: | :----------- | :-------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Size         | `machine`, or `[sandbox] machine` | One size for every sandbox, as work that divides takes more sandboxes |
|  [02]   | Spares       | `spares`                          | Parts of a split command less one, as each spare costs a start        |
|  [03]   | Speed floor  | `min_thread_mib_per_second`       | Between Boat's slow and fast machines of one size                     |
|  [04]   | Sandbox wait | `acquire_wait_seconds`            | Longest wait for a sandbox                                            |

- Boat's own limits bound a project: its account's sandboxes at once and its starts per minute, hour and day
- Starts bound every project of an account together, so a start spent on a sandbox that serves nothing is taken from each of them
- Sandboxes keep their creation size, and `[sandbox] machine` of a definition sets the size of sandboxes created after a change
- One cold task runs slower in a sandbox than on a machine with more threads
- Speed comes from shared stores, a sandbox kept between commands, a machine's own free threads and sandboxes side by side
- Calls opening with a `[run.shards]` prefix run as shards, each on a sandbox of its own
- Rows of one argument list holding `<index>` and `<count>` split a call only where its records show a gain, and it stays whole otherwise
- Shard output lines open `[<index>/<count>]`, and a call exits with its shards' highest status
- Last line of a split counts its failed shards and names each by prefix and status
- Vitest `--shard` and nextest `--partition` split one suite, hashed into that task's key, so no shard passes for its suite
- Splits pay where parts run alike in time, so a command its tool divides by count alone states no split row

## [08]-[MEASURES]

Forge panels read each measure for every machine from one source:

| [INDEX] | [MEASURE]                                                       | [SOURCE]                            |
| :-----: | :-------------------------------------------------------------- | :---------------------------------- |
|  [01]   | Load per logical CPU, CPU pressure                              | Machine collector                   |
|  [02]   | Busy CPU time, and its share in agent and tool processes        | Machine collector, by control group |
|  [03]   | Nx run wall time, lookups that had to run                       | Nx run records                      |
|  [04]   | Compiler store misses, errors and results another machine wrote | Nx run records, by sccache counters |
|  [05]   | Sandbox preparation by phase, kind of start, spare use, repeats | `runs.jsonl` of `boatparty`         |
|  [06]   | CPU steal of a run, machine speed, a split against its parts    | `runs.jsonl` of `boatparty`         |
|  [07]   | Boat's starts of a day, starts by project, removals by reason   | `runs.jsonl` of `boatparty`         |
|  [08]   | Running sandboxes, their memory and disk, running time, events  | Boat's OpenTelemetry export         |
|  [09]   | Duration and exit status of each agent command                  | Atuin, by each harness's hook       |
|  [10]   | Units in their failed state                                     | Machine collector, from systemd     |
|  [11]   | 1Password's requests against each limit                         | 1Password's own count, by Derby     |

- Nx run records state where each run executed, so work that left a machine stays in its measure
- Boat pushes account and sandbox metrics every 60 seconds, and lifecycle events as log records, to the public route of Forge's collector
- Nx in a sandbox sends its run records to that route itself, as `[run.env]` names the route, a 2 s export timeout and the sandbox
- Collectors count each line of `runs.jsonl` into metrics, and a line read ten minutes after its run ended stays out of the rule on failed commands
- Split calls count apart from sandbox runs, and a split's wall time over its parts' run time states what it saves
- Derby reads 1Password's count with a call that uses no request
- Dashboards hold their panels in sections by subject, and Compute opens with each rule's figure as a share of the level at which it fires
- Figures Boat's export states are read there, and `runs.jsonl` supplies what `boatparty` alone knows
- Figures are stored as metrics, and a log record holds one only where no metric states it
- Use `docs/Infrastructure.md` for collectors and panels, and `docs/Nx.md` for run records

[RECORDS]:
- `runs.jsonl` in `~/.local/state/boatparty` holds one line per finished call of its machine, and `runs.jsonl.1` its lines before a rotation
- `at` is a call's start, and its command ran from `at` with `prep_seconds` to `at` with `seconds`, so overlaps count from command starts
- `kind` tells a sandbox or workspace run (`run`), a program kept on its caller (`local`), a helper's start (`supply`), a `removal` and a split
- `acquired` states where a run got its member: `own`, `spare`, `taken` from another checkout, `created`, or a `host` workspace
- `error` is a failure of `boatparty` and `exit_code` its command's own, so a failed command with no `error` failed by its own code
- `waited_seconds` is a wait for a member, with waits on a lock left out
- `steps` names each step that ran and why, so a step that runs at every command shows there
- `supply` lines hold Boat's day counts of starts, and `removal` lines a reason
- Workspace runs state their thread grant's use: peak threads and periods their grant held them back
- `boatparty status` lists what a project holds on its machine, and `boat list --json` what Boat holds for every machine

[SYMPTOMS]:

| [INDEX] | [SYMPTOM]                           | [READ]                                     | [CAUSE]                                         |
| :-----: | :---------------------------------- | :----------------------------------------- | :---------------------------------------------- |
|  [01]   | Commands wait for a sandbox         | `waited_seconds`, `supply` errors          | Boat refusing starts, its day of them used up   |
|  [02]   | Status 125 before a command ran     | `error`, failed step of its record         | Step failing on that member                     |
|  [03]   | Step runs at every command          | `steps` and each reason                    | Check that never passes, key file a run changes |
|  [04]   | Sandbox disk fills                  | Boat's disk metric, size of build folders  | Build state no toolchain states as an output    |
|  [05]   | Machine at full CPU                 | CPU pressure, busy time by control group   | Work that left no machine: unlinked or unbound  |
|  [06]   | Sandbox compiles what another built | Compiler store misses, Nx lookups that ran | Key input that differs, or no write credential  |
|  [07]   | Starts used and no command served   | `supply` lines against `run` lines         | Helper starting what no command takes           |
|  [08]   | Mac target fails through `run-on`   | Status 125 against its target's own status | Mac gave no result, or its session refused it   |
|  [09]   | Switch fails at its secrets         | 1Password's requests against each limit    | Requests of its day used up by switches         |
|  [10]   | Split call no faster than its whole | Split's wall time against its parts' time  | Uneven parts, or one part on a slow machine     |

- Causes in a step or variable are fixed in its row's owner: a toolchain's shell part, Forge's builder or `devSandbox.definition`
- Causes in placement, sandbox supply or records are fixed in the engine, then reach machines through its Forge pin and each switch
- Readings of one run decide nothing: sandboxes of one size differ in speed, and a restore or a cold store can fill a first run

[ALERTS]:
- Rules sit in `watched` of Forge's telemetry module, one row a rule, each a ratio that fires at 1
- Grafana posts rules firing together to one T3 Code task, one line a rule with its machine, sandbox or project and its figure
- That task hands each post to one thread's agent as a turn in a fresh session, one turn after another, so no fix runs beside another
- `t3 thread configure` sets that thread's provider, and its prompt names no harness
- Rules that stop firing send no post, and rules still firing post again at Grafana's repeat interval
- That agent reads the figure behind a rule, fixes its cause and pushes the fix, and no rule notifies a person
- Rules cover what no command or machine recovers from alone, and a rule firing where nothing needs a change is corrected

## [09]-[CHANGES]

Each change has one owner:
- Program needing installed dependencies -> name in `devSandbox.programs`
- Build program of a toolchain -> `drivers` of that toolchain's group in Forge
- Repository -> `devSandbox` in its Nix shell file, and `/boatparty.toml` in its `.gitignore`
- Machine -> Forge host row with `sandboxes`
- Machine leaving sandboxes -> Forge host row without `sandboxes`
- Limit of spares or wait -> `sandboxes.account.defaults` of a Forge host row
- State a boot loses -> `[[setup]]` step with a `check`
- Content every sandbox needs -> `[[ensure]]` step with a `check`, run by a base builder and skipped by a sandbox created from its base
- Content one kind of work needs -> `[[ensure]]` step keyed by that work's own lockfile, as a base charges its files to every restore
- Build folder of a toolchain -> `outputs` of its shell part, packed into a base and returned to it at a change of checkout
- Step a workspace on a calling machine can run -> `runs_on` naming the host on that row
- Caller variable a command reads -> name in `[run] pass_env`
- Tool store -> shared store where its tool offers one, image in a base otherwise
- Credential -> item in 1Password and its name under `shared` or `own` of `sandbox` in `infra/repositories.ts`, then `nx deploy @rasm/infra`
- Command split across sandboxes -> row of `[run.shards]`, one argument list holding `<index>` and `<count>` or one list per sandbox
- Target with an effect on its caller's machine -> `local` on its plugin row, with one command line handed back
- Engine behavior -> repository `bsamiee/boatparty`, then Forge's pin and each host's switch
- Linux jobs on Boat runners -> runner label in Forge, then `nx deploy @rasm/infra`
- Measure or alert rule -> panel or `watched` row in Forge reading one source
- Use `docs/Workflows.md` for runner labels and jobs
