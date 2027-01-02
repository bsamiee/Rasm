# [COMPUTE]

Navgan runs commands from a Git checkout on Boat. It transfers the working tree, streams output and returns the command's exit status and file changes. Editors, agents and their logins stay on the machine holding the checkout.

## [01]-[OWNERS]

| [INDEX] | [PART]                    | [SOURCE]                                                                                                                 |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Checkout execution        | [Navgan](../products/developer/boat/navgan/Cargo.toml)                                                                    |
|  [02]   | Installed command         | [Forge package](https://github.com/bsamiee/Parametric_Forge/blob/main/packages/navgan.nix)                                 |
|  [03]   | Repository and toolchains | [Rasm shell](../.config/nix/shells.nix) and [Forge shell builder](https://github.com/bsamiee/Parametric_Forge/blob/main/modules/dev/envs/shells.nix) |
|  [04]   | Machine settings          | [Forge host rows](https://github.com/bsamiee/Parametric_Forge/tree/main/modules/hosts)                                     |
|  [05]   | Boat environments         | [Cloud program](../infra/cloud-resources.ts) and [repository definitions](../infra/repositories.ts)                       |
|  [06]   | Other systems             | [Forge run-on](https://github.com/bsamiee/Parametric_Forge/blob/main/modules/dev/run-on.nix)                               |
|  [07]   | Runner labels             | [Delivery workflows](Workflows.md) read `CI_RUNNERS` from Forge's inventory                                                |

Forge installs `navgan` and links selected programs to it. The packaged `navgan --version` includes the source revision. Navgan can run in any Git checkout. A development shell supplies its toolchains and preparation steps. Machine settings live in `~/.config/navgan/account.toml`.

## [02]-[COMMANDS]

Build with `nx build navgan --configuration=release`. The `dist_fat_lto` profile keeps full link-time optimization for the executable that linked tools start on every call. `nx install navgan` installs that release in the Cargo bin directory.

| [INDEX] | [CALL]                                        | [EFFECT]                                                                                       |
| :-----: | :-------------------------------------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | `navgan start`                                | Wait for this checkout's sandbox and its SSH connection                                       |
|  [02]   | `navgan run`                                  | Synchronize the Git working tree and run setup. Dependency preparation waits for a command     |
|  [03]   | `navgan run nx build <project>`               | Synchronize and run the words through `[run] script`                                         |
|  [04]   | `navgan run -- <program> <arg>`               | Run a quoted argument list without the project's script                             |
|  [05]   | `navgan run --commit <rev> -- <program>`       | Run a commit on a spare. Keep its changes as a patch in the caller's Git directory              |
|  [06]   | `navgan serve --forward auto:5173 nx serve …`  | Run a long-lived command with a local forward on a free port                                  |
|  [07]   | `navgan fetch <path> [<destination>]`          | Copy a sandbox file or directory without synchronizing first                                  |
|  [08]   | `navgan status`                               | Show sandboxes, leases, forwards, base, environment drift and account start windows           |
|  [09]   | `navgan release`                              | Let another checkout use this checkout's sandbox                                              |
|  [10]   | `navgan rm [<member>]`                         | Delete a sandbox. Use `--base` to delete the saved base                                         |

- Put engine options before the program. `run --commit` reads the selected commit’s definition when present and the checkout’s otherwise.
- Use `navgan run sh -c '<line>'` for shell commands that need project tools. `navgan run --sh '<line>'` skips the project's script.
- `serve --forward [BIND:]LOCAL:REMOTE` reaches the sandbox and defaults to both loopback addresses where available. `--reverse [BIND:]REMOTE:LOCAL` reaches the caller and defaults to `127.0.0.1` in the sandbox.
- `serve --expose <port>` reports a Boat URL. Bind the service to all interfaces, or to loopback when called with `--localhost`.
- `serve --ready-port <port>` reports when the port is listening. An automatic local forward uses its remote port for readiness by default.
- A serve without a command prints links for `--expose` and `--desktop`. It waits while holding local or reverse forwards.
- A serve holds one lease and opens its own SSH connection for forwarding. Use `run` to send edits to its checkout. A serve command stops after `--max-minutes`, which defaults to 120. Zero disables the cap.
- `fetch` resolves relative paths inside the sandbox checkout, follows symlinks and defaults to copying into the current directory. Pass `--merge` to merge into an existing copy. `--member` or `NAVGAN_MEMBER` selects the sandbox when the checkout ran on a different one.
- `start` reserves a sandbox. `release` finds the checkout’s assignments in local state, including those recorded under earlier project names. Active commands retain their leases. Releasing an unassigned checkout does nothing. An independent helper can remove idle workers after the worktree disappears. It leaves newly assigned workers, pending demand and start limits alone. A successful release reports the local change, while Boat confirms any deletion separately.

### [02.1]-[LINKED_PROGRAMS]

Forge puts links before the real tools on `PATH`. Linked programs use Boat when the checkout has a shell profile or an authored `navgan.toml`, the account names a machine, and the caller has a terminal stream or `NAVGAN_ROUTE`. Forge sets that variable for agent harnesses. Other calls resolve the next executable, skipping links to Navgan.

- `devSandbox.programs` names repository tools such as `nx` and `vitest`. Forge derives toolchain drivers and checkers from the shell and its installed packages.
- `devSandbox.drivers` defaults to enabled on Linux. Macs keep local toolchain drivers for their own targets.
- Forge generates `[run] local` prefixes for toolchain operations such as `cargo fmt`, `uv lock` and `nx show`. These run on the caller when there is a next executable on `PATH`, and go to the sandbox otherwise.
- Calls already inside a sandbox, or with `NAVGAN` set, use the real program. The editor wrappers remove linked directories so language servers stay local.
- On a fresh Ogden checkout, [hk](../.config/hk.pkl) groups the steps that need installed packages into one sandbox command.
- Macs, machines without Navgan and calls with `NAVGAN=1` run those steps locally. [Nx prepares generated sources](Nx.md#05-code_generation) when a task needs them.
- `bash`, `git`, `nix`, `sh` and `ssh` resolve locally. Nix-supplied formatters such as `rustfmt` and `clang-format` stay on the caller.
- `[run] own` keeps commands such as Docker on the checkout's sandbox. A shared call can use the sandbox while a command holds it, without synchronizing over that command's files.
- When a linked command starts listening on a TCP port, the engine attempts to forward it to the caller's loopback address and shares the sandbox with compatible calls.
- Sandboxes serve linked builds and suites. Commands selecting local execution run in the caller's checkout under its own shell and limits.
- Both Ogden and the Mac use the project account for linked commands. Macs keep local toolchain drivers (`devSandbox.drivers = false`) and route `nx`, `vitest` and `docker` to Boat sandboxes where `devSandbox.docker = true` provides Docker, handing Darwin-only targets back through `CALLER_PLATFORM=darwin`.
- Keep related commands on one warm checkout. Fetch ignored outputs from the member that produced them before release.

### [02.2]-[WORKTREES]

[Forge](https://github.com/bsamiee/Parametric_Forge/blob/main/modules/dev/t3.nix) sets T3’s project scripts. A new Mac worktree runs `dev-setup` in the default shell. On Ogden the first linked command acquires a worker. T3 runs `navgan release` when the last thread using that checkout settles. Release before removing a worktree by hand.

Shell entry selects tools for the current directory. A setup terminal cannot export its environment to the agent. Plain `python` runs on the caller, even when linked `uv` and `dev-setup` run on Boat. Moving to a temporary directory can leave the project shell entirely.

- For project Python on Boat, run `navgan run python script.py` from the checkout. For Blender from the root, use `navgan run -- flakenv exec --dev-shell blender -- python script.py`.
- For a temporary script, stay in the checkout and use [scratch](#024-probes). Include the inputs the script reads. Host mounts and other worktrees stay on the caller.
- For host files, run `NAVGAN=1 flakenv exec -- dev-setup uv` from the root when the local environment needs preparation. Then run `flakenv exec -- python /path/to/script.py` from the same root. See [Python](Python.md) for Blender’s separate environment.
- Each checkout owns its local virtual environments. A sibling’s interpreter can load that sibling’s sources. A sandbox restores its own Linux environments from the base and updates them on demand.

### [02.3]-[OTHER_SYSTEMS]

Sandboxes are Linux x86-64. Run GPU timings, Xcode builds and native Mac integration in the caller's Mac session or through `run-on darwin`.

- Use the linked `nx` command on Ogden for portable plugin checks and Linux work. A named target such as `nx test @rasm/test-nx-metal` can request Darwin. The linked caller runs the returned command after applying the sandbox changes. Explicit `navgan run` reports the remote result without executing a returned command on the caller.
- Keep Xcode, Apple SDK integration, Metal compilation, native installs and device or host tests on Darwin. A portable suite can skip native cases on Linux. Combine compatible targets in one `nx run-many` graph. When install and diagnostics need separate calls, build shared prerequisites once in the same Darwin checkout before starting the consumers.
- Nx keeps platform-limited targets in every graph. A sandbox uses `CALLER_PLATFORM` for targets it hands back to its caller, and `REMOTE_PLATFORMS` for named targets it can send through `run-on`.
- `run-on darwin <command>` syncs to a leased worktree on the Mac, runs in its login session and returns the output, status and tracked edits.
- `run-on darwin --detach <command>` leaves the call running. Invoke `run-on darwin` to collect its result. An attached call forwards cancellation.
- A final `unchecked:` line names Nx targets without a result. See [Nx](Nx.md#01-plugins) for target and missing-result semantics.
- Linux checks can type-check AppKit and SwiftUI with the shell's macOS SDK. Xcode builds, tests that load macOS applications and GPU benchmarks still need a Mac.
- GitHub selects its runners from `CI_RUNNERS`. A job needing sandbox contents can run a commit explicitly. Host-only effects such as installs can use `fetch` to bring an ignored build output back.

### [02.4]-[PROBES]

Launch heavy portable probes from the project checkout. In a shared checkout, use `navgan run --commit HEAD <program> <args>` for committed inputs or `navgan run --scratch <dir> <program> <args>` for a separate directory of inputs. Both resolve `HEAD` once and use a spare sandbox while other callers edit the working tree.

```bash
navgan run --scratch "$dir" sh -c 'clang++ -O3 probe.cpp -o probe && ./probe'
navgan run --scratch "$dir" python probe.py
navgan run --scratch "$dir" blender --background --python-exit-code 1 --python probe.py
```

- Put the script and its inputs in `<dir>` and use relative paths. Navgan follows symlinks and sends up to 64 MiB once per sandbox attempt
- Select another revision with `--commit <rev>` or include local edits with `--working-tree`
- Scratch runs activate `[run] script` in the checkout before entering the temporary directory, including with `--` and `--sh`
- Use `$NAVGAN_CHECKOUT` for the sandbox project root. The command inherits the shell's toolchain and Python environment
- Pipe input to the command and print results to stdout. Navgan deletes the scratch copy on exit and returns no file changes

## [03]-[CONFIGURATION]

### [03.1]-[PROJECT]

From a checkout with a commit and `BOAT_API_KEY`, run `navgan run -- git status`. Navgan uses the repository’s fetch remote to name the project. The host, nonstandard port and repository path distinguish forks. Linked worktrees of a local repository share the identity of its common Git directory. Each checkout has its own lease.

A root `navgan.toml` is optional. Set a name to share a known pool across clones or keep a stable snapshot name through a repository move.

```toml
project.name = "example"
```

Names start with a lowercase ASCII letter or digit and contain up to 60 lowercase ASCII letters, digits or hyphens. Configure the settings the project needs.

| [INDEX] | [NEED]                            | [KEYS]                                                       |
| :-----: | :-------------------------------- | :----------------------------------------------------------- |
|  [01]   | Size or provider environment      | `[sandbox] machine`, `oom_machine`, `environment`                           |
|  [02]   | Git ancestors and refs            | `[sync] remote` and `history = "full"` (default `"head"`)          |
|  [03]   | Command wrapper and environment   | `[run] script`, `pass_env`, `github_token` and `[run.env]`      |
|  [04]   | Linked command prefixes           | `[run] local`, `own`, and the `[run.shards]` table             |
|  [05]   | Boot preparation                  | `[[setup]] name, run, check, timeout_seconds`                |
|  [06]   | Input-dependent preparation       | `[[ensure]]` adds `key_files`, `key_env` and `key_checkout`     |
|  [07]   | Background process                | `[[service]] name, start, check`                             |
|  [08]   | Saved base                        | `[base] environment`, `warm`, `max_age_hours`, `stale_inputs` |

- Forge sets `[defaults] machine` to `large` on its development hosts. The project’s `[sandbox] machine` overrides it. `account.machine` names the host pool. Infra provides the Boat environment, independently of worker size.
- Rasm sets `[sandbox] oom_machine` to `xlarge`. After a failed command with an OOM kill in its own Linux control group, the next checkout allocation can use the larger size. The current call returns its failure once. The checkout keeps the larger worker until release or expiry. A busy worker keeps its leases. Commit runs use spares at the configured baseline.
- `[sync] remote` selects a Git remote by name. Git’s sole remote or `origin` supplies the default. Full transfers include tags and the selected remote’s default branch, preserving its symbolic reference.
- Setup runs in file order when the boot or the setup definition changes. A passing optional `check` skips that step. The default step timeout is 600 seconds. Changes to step settings or the fixed preparation environment invalidate the corresponding stamps.
- Navgan matches each step’s `key_files` together against the synchronized Git index. The key includes the step definition and the matched paths, modes and object IDs. Exclusions apply to the whole set. Ignored local files contribute nothing.
- A step depends on all configured `run.env` values by default. Set `key_env` to the names the step reads to keep unrelated environment changes from invalidating it. File inputs and the step definition always contribute to the key.
- A key change or a failed check reruns the step. `key_checkout = true` includes the caller’s checkout identity, even on a spare. Base builders skip these steps. With no file keys, a passing check can record an initial ensure stamp without running the command.
- The runner starts services whose readiness checks fail and waits for them to pass. `status` can report running and ready states for services in the last recorded command specification.
- `[run.env]` sets variables for preparation and commands. `pass_env` forwards named caller variables or names matching a trailing `*` to commands. Navgan reserves `BOAT_` and `NAVGAN` variables. Caller values stay out of preparation keys.

In a Forge flake, set `perSystem.devSandbox.enable = true` to use the shell’s toolchains and defaults. A nonempty `devSandbox.definition` enables that profile automatically. In Rasm, [one shell declaration](../.config/nix/shells.nix) supplies the project settings, tools and preparation steps. Flakenv links the immutable profile under `.cache/navgan/profile.toml` at shell entry. Run `flakenv exec --current -- navgan status` to refresh it after a pin change.

Navgan overlays the optional root file on that profile. Tables merge by key and arrays replace the earlier array. For `--commit`, a root file in the selected commit takes precedence over the live file. The helper keeps the selected commit in either case.

Rasm requests full history for Nx and fetches sparse assets during sandbox preparation. The `store` step mounts the Nix image when a base supplies one, `nix` installs Nix for the sandbox user, and `tools` realizes the shell by its store path. A toolchain change can update that closure without rerunning every dependency installation. Forge resolves `XDG_CACHE_HOME` references when it generates `[run.env]` so alphabetical export cannot leave dependent paths empty.

### [03.2]-[ACCOUNT]

Set `BOAT_API_KEY` for Boat access. A custom endpoint can set `BOAT_API_URL`. Explicit commands work without an account file. To enable linked commands, name the machine once in that file.

```toml
account.machine = "laptop"
```

The default account file is `~/.config/navgan/account.toml`. State lives under `~/.local/state/navgan`. XDG directory overrides apply. An absolute `NAVGAN_HOME` selects its own `config` and `state` directories. The machine name distinguishes worker pools on the same Boat account. With no name, Navgan derives a suffix from the host, user and state directory. The sandbox checkout path stays `/home/user/<project>` across machines.

| [INDEX] | [KEY UNDER DEFAULTS]         | [WITHOUT AN ACCOUNT OVERRIDE] | [EFFECT]                                               |
| :-----: | :--------------------------- | :--------------------------- | :----------------------------------------------------- |
|  [01]   | `machine`                    | `"default"`                  | Machine size when a project omits its own              |
|  [02]   | `acquire_wait_seconds`       | 900                          | Time the client can wait for a sandbox                 |
|  [03]   | `spares`                     | 0                            | Limit on retaining used extra workers for active work         |
|  [04]   | `idle_minutes`               | 30                           | Boat's idle stop window. Zero disables it              |
|  [05]   | `max_sandboxes`              | 16                           | Live pool sandboxes allowed per project on one machine |
|  [06]   | `min_thread_mib_per_second`   | Unset                        | Ranking threshold for slower spare sandboxes           |

Forge writes the account file from the host's `sandboxes` row and derives the harness wait from `acquire_wait_seconds` plus `startSeconds`. Edit that row on managed hosts.

Set `sandboxes.defaults.max_sandboxes` in the host row to size each project pool. Count occupied workers, workers starting and idle spares against the same ceiling. Navgan starts workers only for outstanding requests that ready and incoming workers cannot cover. Adaptive shards share that capacity with other checkouts. Boat applies its running and start limits across the account.

## [04]-[SANDBOXES]

- The checkout prefers its assigned sandbox. Workers must fit the request’s machine size and environment. The pool ranks free spares by machine speed, CPU steal, previous checkout use and matching preparation steps.
- A waiting command can start a worker when no ready or arriving worker can serve it. A worker on loan is busy. The helper connects the worker and leaves preparation to the requesting command, which uses the actual snapshot. Only successful preparation records ready steps.
- The pool can retain a used secondary worker for an active checkout, up to `spares`. The allowance never initiates a start. An unused arrival whose request disappeared goes through surplus cleanup. Releasing the checkout lets the pool retire surplus workers. Boat’s native auto-stop still covers interrupted callers.
- When Boat limits new starts, a command can borrow a compatible idle sandbox and keep its previous assignment intact. The pool extends idle deadlines that would expire during the wait through the next start window plus the configured idle time. Unsynced sessions require the assigned checkout.
- Ordinary workers use [Boat auto-stop](https://docs.boat.dev/long-running-tasks/auto-stop) with snapshots disabled. A connection renews the deadline through preparation, execution and file transfer. Builders renew their one-hour timer through the snapshot save. An idle sandbox can stop when its caller is offline. The helper can delete surplus spares earlier.
- A ready SSH connection can serve a restore while Boat fetches remaining files. Forge mounts overlays under `/run` and links package and output paths there. Navgan reopens the checkout before each preparation step so later installers see the current mount when Boat retires the restore filesystem.
- Each acquisition runs on one sandbox. A `[run.shards]` row can instead send a command's parts to separate sandboxes. A list of argument lists fixes the split. A single argument list with `<index>` and `<count>` uses measured command durations and startup cost to size the split within `max_sandboxes`. The estimate uses observed cold preparation, including runs that exited unsuccessfully, and falls back to provisioning history when those samples are absent. Setting `spares` to zero still permits profitable splits. The output identifies each shard and the overall exit code is the highest result. Only a failure to start the child process permits another attempt. A command that returns 125 runs once. Commands with redirected input run as a single invocation.

### [04.1]-[BASES_AND_ENVIRONMENTS]

A base is the saved Boat snapshot `bp-<project>`, shared by the machine pools of that project. A plain checkout starts from a blank disk. An explicit project name can reuse an existing snapshot. Setup, reusable ensure steps or base settings enable automatic builds.

The helper refreshes missing, aged or changed bases from the locally known tip of the default remote branch when the tracked checkout is clean. The default age is seven days in a standalone project and 24 hours in Forge. The helper defers while starts are exhausted, another builder is active or the saved base comes from a newer checkout. Recipe changes and retries after refresh failures have a 20-minute cooldown.

- Each base uses a blank builder, runs setup, reusable ensure steps and `[base] warm`, then saves the disk. The restored `/home/user/.navgan/base.json` must match the expected base before Navgan reuses its known Git objects. A failed refresh leaves the previous base available.
- `[base] environment` selects the builder’s Boat environment independently of `[sandbox] environment`. An unconfigured role requests `noEnv`. Rasm and Zirbana select the shared `bp-builder` environment for saved bases. The cloud program provisions it as safe for third parties.
- Forge supplies one project environment per repository from [the cloud program](../infra/cloud-resources.ts). It installs private registry settings there, including `.docker/config.json` where configured. Runs attempt to move a sandbox to the current version of its environment.
- `[run] github_token = true` separately supplies a command-scoped GitHub credential where available. Checkout sync itself transfers Git objects from the caller.
- The helper refreshes a base when its recipe changes. Use `stale_inputs` for Git pathspecs whose matching changes also warrant a refresh. Leave it unset where rerunning one install step costs less than building the whole base.
- Keep widely reused downloads in base images and compiled results in shared stores. Forge packs and mounts the Nix closure, toolchain stores and declared output directories. When a different checkout takes a worker, `outputs` remounts packed build folders and removes unpacked Cargo target files. Package stores and Python environments stay warm.
- `devSandbox.docker` runs Forge's Docker engine on the same sandbox as its suites. It starts after the tools are available. Suites fetch the images they use, and ordinary sandbox loss removes its local containers.

## [05]-[TRANSFERS]

1. Navgan captures the working tree through a temporary Git index. Clean trees reuse HEAD. Head-only sync sends the current commit and any uncommitted changes. Full history adds available ancestors, tags and the default remote branch for commands such as `nx affected`. Shallow checkouts carry their history boundaries to the sandbox.
2. The client sends missing Git objects using a thin pack. Large packs can use a signed upload, with SSH as fallback. If the receiver lacks a required base object, the client retries once with a full pack. A fresh sandbox needs no GitHub clone.
3. Runner applies changed files, keeps identical timestamps and runs preparation, then starts in the caller directory or scratch copy.
4. Navgan maps sandbox checkout paths back locally. Outside scratch runs, tracked edits return as a Git patch; conflicting files stay untouched.
5. For linked calls, an emitted `NAVGAN_HAND_BACK` command runs locally after edits return, with `NAVGAN_MEMBER` naming the sandbox. The local status wins when the remote status is zero.

- Git's ignored paths stay where they are written, including local exclude rules. Sync includes non-ignored untracked files and removes files deleted on the caller.
- Changes staged as new return as intent-to-add. Files marked `-diff` can return as binary patches. A remote commit, tag or stash stays on the sandbox.
- Navgan keeps `navgan-<id>.patch` in the worktree's Git directory for conflicts, interrupted commands and `--commit` runs.
- When a command succeeds but Navgan cannot retrieve or fully apply its changes, the local exit status is 122.
- Linked calls resolve absolute paths under the caller's checkout through a sandbox symlink. Outside the checkout, a linked command can name a file or a directory up to 64 MiB. On success, only the command’s changes return as patches relative to each path’s parent. A read leaves local files and timestamps alone. Conflicts keep the local edits and report the patch path. Failed and cancelled commands leave these paths alone. Use `fetch --merge` to request a whole directory.
- A dropped connection can reattach to a started command and resume its output. Reconnection after launch never runs the command a second time. Pipe or file input uses an attached connection, and terminal input is omitted.
- The SSH control socket is named by sandbox ID under a short per-user directory. An absolute `NAVGAN_CONTROL_DIR` overrides that directory. Dedicated serve connections own their forwards.

### [05.1]-[STRUCTURED_OUTPUT]

Set `--json` for machine-readable output. Commands such as `status`, `fetch` and a sync-only `run` print one document. `run` and `serve` with a command print one JSON object per line with `stdout`, `stderr`, `event` or `shard` frames, then a `result` frame. Output frames use `data` for UTF-8 and `base64` for other bytes. Events mark preparation, launch, readiness, reattachment and step failure. Client notices go to standard error.

| [INDEX] | [STATUS]     | [MEANING]                                                               |
| :-----: | :----------- | :---------------------------------------------------------------------- |
|  [01]   | `2`          | Usage error                                                             |
|  [02]   | `122`        | A successful command's requested changes did not all arrive             |
|  [03]   | `125`        | Engine or sandbox failure when `error` is present in the result         |
|  [04]   | `126`, `127` | The next local program failed to start or could not be found            |
|  [05]   | `130`, `143` | Interrupt or termination                                               |

Read `ok` before interpreting status 125. A failed request sets `ok` to `false` and supplies `error.code` and `error.message`. A completed command can itself exit 125. Its result includes `command_exit_code` and the overall `exit_code`. Unknown observations can be `null`.

The [output envelope](../products/developer/boat/navgan/output.rs), [stream frames](../products/developer/boat/navgan/stream.rs) and [run records](../products/developer/boat/navgan/runs.rs) define the serialized fields.

## [06]-[STORES]

| [INDEX] | [STORE]                              | [SCOPE]                                                        |
| :-----: | :----------------------------------- | :------------------------------------------------------------- |
|  [01]   | Nix paths                            | Shared cache read by hosts, sandboxes, base builders and CI    |
|  [02]   | Nx task results                      | Shared cache named by `NX_SELF_HOSTED_REMOTE_CACHE_SERVER`     |
|  [03]   | Compilers, clang-tidy and vcpkg       | Shared tool stores behind their local caches                   |
|  [04]   | Package, download and browser stores | Base images of the same toolchain                              |
|  [05]   | Graph, plugin state and outputs      | Checkout's sandbox for the current worktree                    |

- Shared endpoints accept reads without a write credential. See [Infrastructure](Infrastructure.md#04-caches) for which tools read each endpoint from each host.
- A matching cache key requires the same relevant toolchain, inputs and platform. Sandbox checkout and Nix store paths stay fixed. Native outputs stay scoped to their target.
- Cargo builds with incremental compilation off so sccache can store results. Workspace build folders and Nx graph state stay on the sandbox's disk. Passing `--skip-nx-cache` sends that argument to the actual executor.
- Base warm-up should populate shared state the next command needs. Local compile results should reach new sandboxes through shared stores. Compare wall times within the same sandbox because machines of one size can differ.

## [07]-[DIAGNOSIS]

Forge assigns Nix daemon and Docker container work to the batch slice on Linux agent hosts. Host rows supply Nix cores and jobs. The sandbox's CPU allocation bounds its build tools, and Forge runs one sccache server per host or sandbox. On hosts with a second disk, Forge puts `/home`, scratch and the Docker data root on XFS. The system and Nix store use the system disk. Benchmarks run on the platform the suite declares.

| [INDEX] | [QUESTION]                     | [READ]                                                                          |
| :-----: | :----------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Where did the CPU work run?    | Host CPU time and pressure, Nx task system, sandbox resource measurements        |
|  [02]   | Why did a command wait?        | `waited_seconds`, current lease, supply errors and Boat's account windows         |
|  [03]   | What prepared each run?        | `steps` with its recorded reason, and the base and environment in `status`        |
|  [04]   | Why did a cache miss?          | Nx task lookup, sccache counters, matching toolchain and target paths             |
|  [05]   | Did parallelism help?          | `shards` duration, `command_seconds` and the comparable whole run                |
|  [06]   | Where did an ignored file go?  | Sandbox path and `fetch`. For tracked edits read `copy_back`                      |
|  [07]   | Which failures are transport? | Final frame's `error.code`, retry and reattachment fields                        |

- `runs.jsonl` records local history for sizing and diagnosis. Rotated entries are in `runs.jsonl.1`. Types include `run`, `serve`, `local`, `supply`, `removal` and `shards`. `at` is the call's start. For a run, add `prep_seconds` to find the command's start and `seconds` to find the call's end.
- `status` gives the pool view, and `boat list --json` gives the account view. During a provider restore, check readiness and hydration independently.
- The engine emits OTLP spans and delta metrics with exponential histograms to `OTEL_EXPORTER_OTLP_ENDPOINT`. Dashboards select its `navgan` service identity. Forge panels read preparation phases, CPU steal and per-run details from spans, and aggregate durations, start counts and removals from metrics.
- `navgan.runs` and `navgan.run.duration` count only launched run commands. Serving, provisioning, local work and shard coordination keep their own trace evidence. Split dashboard comparisons at the change in counting policy.
- Command spans include the checkout under `process.working_directory`. On run spans `navgan.cgroup_cpu_seconds` measures the CPU charged to the command cgroup, including its runner and children. Elapsed seconds include waiting.
- Boat exports platform sandbox and account measures separately. Forge collects host CPU, pressure and systemd state. Nx records the task and compiler cache statistics. See [Infrastructure](Infrastructure.md#03-hosts) for endpoints.
