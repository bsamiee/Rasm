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

Forge installs `navgan` and links selected programs to it. Each checkout's flake supplies its toolchain and generated `navgan.toml`. Machine settings live in `~/.config/boatparty/account.toml`.

## [02]-[COMMANDS]

Build with `nx build navgan --configuration=release`. The `dist_fat_lto` profile keeps full link-time optimization for the executable that linked tools start on every call. `nx install navgan` installs that release in the Cargo bin directory.

| [INDEX] | [CALL]                                        | [EFFECT]                                                                                       |
| :-----: | :-------------------------------------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | `navgan start`                                | Wait for this checkout's sandbox and its SSH connection                                       |
|  [02]   | `navgan run`                                  | Synchronize the Git working tree                                                              |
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
- `fetch` resolves relative paths inside the sandbox checkout, follows symlinks and defaults to copying into the current directory. Pass `--merge` to merge into an existing copy. `--member` or `BOATPARTY_MEMBER` selects the sandbox when the checkout ran on a different one.
- `start` and `release` skip checkouts without a definition and accounts without a machine name. `release` and `rm` require the selected sandbox to be idle.

### [02.1]-[LINKED_PROGRAMS]

Forge puts links before the real tools on `PATH`. A linked call reaches a sandbox when its Git root holds `navgan.toml`, the account names a machine, and the caller has a terminal stream or `BOATPARTY_ROUTE`. Forge supplies that variable to agent harnesses. When a call falls through, it resolves the next executable, skipping links to the engine.

- `devSandbox.programs` names repository tools such as `nx` and `vitest`. Forge derives toolchain drivers and checkers from the shell and its installed packages.
- `devSandbox.drivers` defaults to enabled on Linux. Macs keep local toolchain drivers for their own targets.
- Forge generates `[run] local` prefixes for toolchain operations such as `cargo fmt`, `uv lock` and `nx show`. These run on the caller when there is a next executable on `PATH`, and go to the sandbox otherwise.
- Calls already inside a sandbox, or with `BOATPARTY` set, use the real program. The editor wrappers remove linked directories so language servers stay local.
- On a fresh Ogden checkout, [hk](../.config/hk.pkl) groups the steps that need installed packages into one sandbox command.
- Macs and calls with `BOATPARTY=1` run those steps locally. [Nx prepares generated sources](Nx.md#05-code_generation) when a task needs them.
- `bash`, `git`, `nix`, `sh` and `ssh` resolve locally. Nix-supplied formatters such as `rustfmt` and `clang-format` stay on the caller.
- `[run] own` keeps commands such as Docker on the checkout's sandbox. A shared call can use the sandbox while a command holds it, without synchronizing over that command's files.
- When a linked command starts listening on a TCP port, the engine attempts to forward it to the caller's loopback address and shares the sandbox with compatible calls.
- Sandboxes serve linked builds and suites. Commands selecting local execution run in the caller's checkout under its own shell and limits.
- Ogden uses the project account for linked commands. The Mac has no transparent Boat account. Its linked tools fall through to local programs. An explicit `navgan run` can use Boat credentials without enabling linked routing.
- Keep a short related sequence on one warm checkout. When the work is complete, fetch any ignored outputs from the member that produced them. Run `navgan release` before removing the worktree. Forge can also release the checkout when its last T3 thread settles.

### [02.2]-[OTHER_SYSTEMS]

Sandboxes are Linux x86-64. Run GPU timings, Xcode builds and native Mac integration in the caller's Mac session or through `run-on darwin`.

- Use the linked `nx` command on Ogden for portable plugin checks and Linux work. A named target such as `nx test @rasm/test-nx-metal` can request Darwin. The linked caller runs the returned command after applying the sandbox changes. Explicit `navgan run` reports the remote result without executing a returned command on the caller.
- Keep Xcode, Apple SDK integration, Metal compilation, native installs and device or host tests on Darwin. A portable suite can skip native cases on Linux. Combine compatible targets in one `nx run-many` graph. When install and diagnostics need separate calls, build shared prerequisites once in the same Darwin checkout before starting the consumers.
- Nx keeps platform-limited targets in every graph. A sandbox uses `CALLER_PLATFORM` for targets it hands back to its caller, and `REMOTE_PLATFORMS` for named targets it can send through `run-on`.
- `run-on darwin <command>` syncs to a leased worktree on the Mac, runs in its login session and returns the output, status and tracked edits.
- `run-on darwin --detach <command>` leaves the call running. Invoke `run-on darwin` to collect its result. An attached call forwards cancellation.
- A final `unchecked:` line names Nx targets without a result. See [Nx](Nx.md#01-plugins) for target and missing-result semantics.
- Linux checks can type-check AppKit and SwiftUI with the shell's macOS SDK. Xcode builds, tests that load macOS applications and GPU benchmarks still need a Mac.
- GitHub selects its runners from `CI_RUNNERS`. A job needing sandbox contents can run a commit explicitly. Host-only effects such as installs can use `fetch` to bring an ignored build output back.

## [03]-[CONFIGURATION]

### [03.1]-[PROJECT]

For a standalone Git project, put its identity in `navgan.toml` at the checkout root, create an initial commit and supply Boat access. An explicit `run` can use the account defaults without an account file.

```toml
project.name = "example"
```

The name uses lowercase ASCII letters, digits and hyphens, begins with a letter or digit and fits in 41 characters including any machine suffix. Add only settings the project uses.

| [INDEX] | [NEED]                            | [KEYS]                                                       |
| :-----: | :-------------------------------- | :----------------------------------------------------------- |
|  [01]   | Size or provider environment      | `[sandbox] machine`, `environment`                           |
|  [02]   | Git ancestors and refs            | `[sync] history = "full"` instead of the default `"head"`      |
|  [03]   | Command wrapper and environment   | `[run] script`, `pass_env`, `github_token` and `[run.env]`      |
|  [04]   | Linked command prefixes           | `[run] local`, `own`, and the `[run.shards]` table             |
|  [05]   | Boot preparation                  | `[[setup]] name, run, check, timeout_seconds`                |
|  [06]   | Input-dependent preparation       | `[[ensure]]` adds `key_files` and `key_checkout` to a step     |
|  [07]   | Background process                | `[[service]] name, start, check`                             |
|  [08]   | Saved base                        | `[base] warm`, `max_age_hours`, `stale_inputs`                |

- Setup runs in file order when the boot or the setup definition changes. A passing optional `check` skips that step. During restore the runner can repeat setup until it can persist its boot stamp.
- Ensure keys include command text and the contents Git pathspecs match. A key change or a failed check reruns the step. `key_checkout = true` includes caller checkout identity and skips preparation for builders and spares. With no file keys, a passing check can record an initial ensure stamp without running the command.
- The runner starts services whose readiness checks fail and waits for them to pass. `status` can report running and ready states for services in the last recorded command specification.
- `[run.env]` sets variables for preparation and commands. `pass_env` forwards named caller variables or names matching a trailing `*`. A cache variable set only on the caller stays there.

In Rasm, edit [`devSandbox.definition`](../.config/nix/shells.nix) for repository settings. Forge combines them with the toolchains' setup steps, lockfiles, cache paths and build folders. Shell entry links the result as `navgan.toml` in the checkout root. Git ignores the link because the flake and its locked inputs own the contents. Run `flakenv exec --current -- navgan status` to refresh the link and read the project after a pin change.

Rasm requests full history for Nx and fetches sparse assets during sandbox preparation. The `store` step mounts the Nix image when a base supplies one, `nix` installs Nix for the sandbox user, and `tools` realizes the shell by its store path. A toolchain change can update that closure without rerunning every dependency installation. Forge resolves `XDG_CACHE_HOME` references when it generates `[run.env]` so alphabetical export cannot leave dependent paths empty.

### [03.2]-[ACCOUNT]

Provide Boat access through `BOATPARTY_BOAT_API_KEY`. For linked commands and `start`/`release`, name the machine once in the account configuration.

```toml
account.machine = "laptop"
```

The default account file is `~/.config/boatparty/account.toml`. State lives under `~/.local/state/boatparty`. XDG directory overrides apply. Set an absolute `BOATPARTY_HOME` to use its `config` and `state` directories. Leases and helper locks use the same state directory across terminal, service and agent sessions. Finish and release existing sessions before switching a host from a build using runtime-directory locks. The machine suffix keeps pools and records distinct on the same Boat account. The sandbox checkout path stays `/home/user/<project>` on every caller.

| [INDEX] | [KEY UNDER DEFAULTS]         | [WITHOUT AN ACCOUNT OVERRIDE] | [EFFECT]                                               |
| :-----: | :--------------------------- | :--------------------------- | :----------------------------------------------------- |
|  [01]   | `machine`                    | `"default"`                  | Machine size when a project omits its own              |
|  [02]   | `acquire_wait_seconds`       | 900                          | Time the client can wait for a sandbox                 |
|  [03]   | `spares`                     | 0                            | Limit on retaining used extra workers for active work         |
|  [04]   | `idle_minutes`               | 30                           | Boat's idle stop window. Zero disables it              |
|  [05]   | `max_sandboxes`              | 16                           | Live pool sandboxes allowed per project on one machine |
|  [06]   | `min_thread_mib_per_second`   | Unset                        | Ranking threshold for slower spare sandboxes           |

Forge writes the account file from the host's `sandboxes` row and derives the harness wait from `acquire_wait_seconds` plus `startSeconds`. Edit that row on managed hosts.

## [04]-[SANDBOXES]

- The checkout takes its usable sandbox first. The pool ranks free spares by machine speed and CPU steal, previous checkout use, and how many of the command's preparation steps the spare already holds.
- A waiting command can start a worker when no ready or arriving worker can serve it. A worker on loan is busy. The helper connects the worker and leaves preparation to the requesting command, which uses the actual snapshot. Only successful preparation records ready steps.
- The pool can retain a used secondary worker for an active checkout, up to `spares`. The allowance never initiates a start. An unused arrival whose request disappeared goes through surplus cleanup. Releasing the checkout lets the pool retire surplus workers. Boat’s native auto-stop still covers interrupted callers.
- Boat limits active sandboxes and starts across the entire account. During known start exhaustion, the pool can lend idle sandboxes from other checkouts, preserve useful capacity by clearing auto-stop and restore auto-stop when starts return. Cleanup of broken and stopped sandboxes can still proceed.
- Ordinary sandboxes use Boat's native auto-stop with snapshots disabled. The engine renews the deadline when it acquires a sandbox that needs more time, and continues renewal after the command starts. An idle sandbox can stop when its caller is offline. The helper can delete surplus spares earlier.
- A ready SSH connection can serve a restore while Boat fetches remaining files. Forge mounts overlays under `/run` and links package and output paths there so retiring a restore mount leaves those overlays available.
- Each acquisition runs on one sandbox. A `[run.shards]` row can instead send a command's parts to separate sandboxes. A list of argument lists fixes the split. A single argument list with `<index>` and `<count>` uses measured command durations and startup cost to size the split within `max_sandboxes`. The estimate uses observed cold preparation, including runs that exited unsuccessfully, and falls back to provisioning history when those samples are absent. Setting `spares` to zero still permits profitable splits. The output identifies each shard and the overall exit code is the highest result. Only a failure to start the child process permits another attempt. A command that returns 125 runs once.

### [04.1]-[BASES_AND_ENVIRONMENTS]

A base is the named Boat snapshot `bp-<project>`, shared by the machine pools of that project. New sandboxes take it when available. The helper refreshes missing, aged or changed bases from the exact locally known tip of the default remote branch when the tracked checkout is clean. The default age is seven days in a standalone project and 24 hours in Forge's generated configuration. It defers when starts are exhausted, another builder is active or the saved base comes from a newer checkout. Recipe changes and retries after refresh failures have a 20-minute cooldown.

- Each base uses a new blank builder, runs setup, ensure and `[base] warm`, then saves the resulting disk. It records the commit, recipe and known Git objects in `/home/user/.boatparty/base.json`. A failed refresh leaves the previous base available.
- For projects with a Boat environment, builders use the account's `bp-builder` environment and ordinary sandboxes use the project's. The cloud program provisions the builder as safe for third parties. Without a project environment, creation uses `noEnv`.
- Forge supplies one project environment per repository from [the cloud program](../infra/cloud-resources.ts). It installs private registry settings there, including `.docker/config.json` where configured. Runs attempt to move a sandbox to the current version of its environment.
- `[run] github_token = true` separately supplies a command-scoped GitHub credential where available. Checkout sync itself transfers Git objects from the caller.
- The helper refreshes a base when its recipe changes. Use `stale_inputs` for Git pathspecs whose matching changes also warrant a refresh. Leave it unset where rerunning one install step costs less than building the whole base.
- Keep widely reused downloads in base images and compiled results in shared stores. Forge packs and mounts the Nix closure, toolchain stores and declared output directories. The ensure step named `outputs` resets declared build folders to their base state when the sandbox serves a different checkout.
- `devSandbox.docker` runs Forge's Docker engine on the same sandbox as its suites. It starts after the tools are available. Suites fetch the images they use, and ordinary sandbox loss removes its local containers.

## [05]-[TRANSFERS]

1. Navgan captures the working tree through a temporary Git index. Clean trees reuse HEAD. Head-only sync sends the current commit and any uncommitted changes. Full history adds available ancestors, tags and the default remote branch for commands such as `nx affected`. Shallow checkouts carry their history boundaries to the sandbox.
2. The client sends missing Git objects using a thin pack. Large packs can use a signed upload, with SSH as fallback. If the receiver lacks a required base object, the client retries once with a full pack. A fresh sandbox needs no GitHub clone.
3. The runner applies changed files, leaves identical paths with their existing modification times, runs preparation and starts the command in the caller's relative working directory.
4. Navgan maps the sandbox checkout path in command output to the local checkout. Tracked changes return as a Git patch. Navgan applies independent changes and leaves conflicting files untouched.
5. For linked calls, an emitted `BOATPARTY_HAND_BACK` command runs locally after edits return, with `BOATPARTY_MEMBER` naming the sandbox. The local status wins when the remote status is zero.

- Git's ignored paths stay where they are written, including local exclude rules. Sync includes non-ignored untracked files and removes files deleted on the caller.
- Changes staged as new return as intent-to-add. Files marked `-diff` can return as binary patches. A remote commit, tag or stash stays on the sandbox.
- Navgan keeps `boatparty-<id>.patch` in the worktree's Git directory for conflicts, interrupted commands and `--commit` runs.
- When a command succeeds but Navgan cannot retrieve or fully apply its changes, the local exit status is 122.
- Linked calls resolve absolute paths under the caller's checkout through a sandbox symlink. Eligible paths outside the checkout travel when named by an argument. The directory transfer limit is 64 MiB. Copy ignored build outputs explicitly with `fetch`.
- A dropped connection can reattach to a started command and resume its output. Reconnection after launch never runs the command a second time. Pipe or file input uses an attached connection, and terminal input is omitted.
- The SSH control socket is named by sandbox ID under a short per-user directory. An absolute `BOATPARTY_CONTROL_DIR` overrides that directory. Dedicated serve connections own their forwards.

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
- The engine emits OTLP spans and delta metrics with exponential histograms to `OTEL_EXPORTER_OTLP_ENDPOINT`. Dashboards select its `boatparty` service identity. Forge panels read preparation phases, CPU steal and per-run details from spans, and aggregate durations, start counts and removals from metrics.
- `boatparty.runs` and `boatparty.run.duration` count only launched run commands. Serving, provisioning, local work and shard coordination keep their own trace evidence. Split dashboard comparisons at the change in counting policy.
- Command spans include the checkout under `process.working_directory`. On run spans `boatparty.cgroup_cpu_seconds` measures the CPU charged to the command cgroup, including its runner and children. Elapsed seconds include waiting.
- Boat exports platform sandbox and account measures separately. Forge collects host CPU, pressure and systemd state. Nx records the task and compiler cache statistics. See [Infrastructure](Infrastructure.md#03-hosts) for endpoints.
