# [WORKFLOWS]

Reasons and runner behavior of GitHub Actions workflows their files do not state.

## [01]-[PRINCIPLES]

Rules every workflow follows:
- Jobs run on GitHub-hosted runners, and Unreal Engine jobs alone on derby's runner, where role `Runner` pulls each engine image ahead of them
- Jobs install the tools and environments their own steps read, as a job waiting on another waits out its installs
- Jobs wait for the jobs whose outputs they need alone, as each wait lengthens the chain a run ends with
- Work no other job waits for runs as background steps of a job holding its tools, as each job installs its tools on a new machine
- Jobs share one Nx remote cache with the owner's Mac, which pushes and manual runs write and pull request runs read alone
- State sits in the store its lifetime matches: task results in the Nx remote cache, cargo state in bucket `cargo`, graph and tool caches in Actions caches
- Workflows `Deploy` and `Release` queue their runs (`queue: max`), as GitHub replaces a single pending run with a newer one and drops its request
- Settings a measurement decided (runner label, mise environment, cache key, job placement) change in a commit naming a newer measurement
- Pushes changing a file every task hashes, a lock file, or an Nx plugin follow a manual run of `CI` on a branch holding the pushed commits
- Manual runs store every result the push reads and warm no Actions cache or cargo state, as both restore on `main` what `main` saved

## [02]-[CI]

Workflow `CI` concurrency, bases, and checkouts:
- Pull request runs share one concurrency group per ref and cancel the older run, and pushes and manual runs each take a group of their own
- Job `shas` resolves one comparison range for all matrix rows and Unreal jobs
- Job `shas` runs on `ubuntu-slim` with `filter: tree:0`, as its steps read commit history and files at `HEAD`
- Pull requests compare with their merge base on the target branch through `nrwl/nx-set-shas`
- Pushes compare with the closest first-parent ancestor of `HEAD` holding a successful push run of their workflow
- Action `base` finds that ancestor in one listing of 1000 runs, as `nx-set-shas` `per-commit` spends one of a token's 1000 hourly requests per commit
- Manual runs and pushes without a matching ancestor use `nx run-many` and `hk check --all`, covering files unchanged since the first commit
- Jobs use `--exclude` to select projects by tag in both affected and full runs
- `nx affected` compares file names between base and head, and reads lockfiles and root manifests changed between them at base
- Rows clone every commit without file contents (`filter: blob:none`), each read at base costing one request
- Fork pull requests hold no secret and run on their local cache
- Workflows turn Git's `advice.defaultBranchName` off through `GIT_CONFIG_*` variables, as each checkout's `git init` prints its hint
- Workflow `CI` turns `diff.renames` off the same way, as `hk check` lists changed files through `git diff`, whose rename detection warns past its limit

## [03]-[CI_JOBS]

Rows of workflow `CI`, job `unreal`, and the projects each runs:
- Rows share one job body, and matrix fields set runner, mise environment, targets, configuration, exclusions, and checks
- Rows start on every run, as a listing job would add a machine and a graph to each row's wait
- Row `Linux` runs every Linux project but Rust crates and `host:rhino`, `host:browser`, `host:unreal`, and `host:claude-code` projects
- Rows `Rust check` and `Rust test` run Linux projects tagged `technology:rust`, target `check` apart from `test,build`, as both builds share no compile unit
- Row `Rust Windows check` runs `check--clippy` of Rust projects no other OS tag limits on a Windows runner, as `rust-toolchain.toml` names no `targets` and no other machine compiles a `cfg(windows)` branch
- Plugin `@rasm/nx-cargo` tags each crate `technology:rust` and root project `rasm` none, as crate names share no prefix
- Plugin `@rasm/nx-cmake` tags each C++ project with a build or clang-tidy target `technology:cmake` and none by OS, and rows `macOS` and `Windows` add each tagged project their graph holds
- Row `macOS` alone holds `xcode` family projects, and builds and tests them under default configuration `xcode` and checks them under `xcode-lint`
- Rows setting `cmake` run `build--cmake` and `test--ctest` again per configuration a C++ project of their graph holds beside its default
- Row `Windows` configures the `llvm` family and holds no C++ project, as `rasm-rhino` builds on macOS and its runtime headers write through POSIX
- Row `Browser` runs `host:browser` projects over `check,test,build,pack`
- Row `macOS` runs `os:darwin` projects on `xcode-27` under Xcode `latest-stable` over `check,test,build,pack--dotnet`, Rhino, Unreal, and Claude Code projects aside, so .NET packs place native assets as releases do
- Row `Windows` runs `check,test -c headless` over `os:win32` projects, Rust crates and Claude Code projects aside
- Action `tools` deletes the Android SDK, system .NET, GHC, and CodeQL on GitHub-hosted Linux, as mise supplies .NET and a job's tools outgrow the free disk
- Jobs loading `ci-llvm` wait for it before their installs, as LLVM unpacks to about 12 GB, and other jobs delete beside them
- Rows pull public test images with no Docker Hub sign-in, as Docker Hub applies no rate limit to GitHub-hosted runners
- Jobs leave out `host:claude-code` projects, as no runner holds the engine declarations their programs list
- Rows `Linux` and `macOS` run `nx sync:check` and `nx conformance:check`, as CI task runs skip sync, no Nx task runs conformance, and Apple projects enter the macOS graph alone
- Rows `Linux` and `macOS` run `nx conformance:check` and `hk check` as background steps, and tasks run past a failed check
- Row `macOS` runs `hk check` steps `swiftlint`, `swift-format`, `plutil`, and `xcprojformatter`, as hk defines them on macOS alone
- Workflow env `HK_LIBGIT2` runs `hk check` through `git`, as libgit2 fails on a file a partial clone lacks where `git` lists names without it
- Row `Windows` runs no graph check, hk step, or background step, as background steps on Windows hit `event.json` locks and a cancel stops every step
- Row `Windows` resolves `RHINO_INSTALLER` and installs Rhino after `nx show projects` finds a `host:rhino` project in scope
- Headless Rhino tests on Windows hash `RHINO_INSTALLER` and run with core-hour token `RHINO_TOKEN`
- Selenium Manager downloads stable Firefox and `geckodriver` for WebDriver suites, and the runner image holds the libraries Firefox loads
- `pack--playwright` renders on row `Browser`, extension UI in the runner image's Linux `system-ui`
- Job `unreal` runs on derby's runner, labels `self-hosted` and `unreal`, in push and manual runs alone, as a pull request would run its code on the machine
- Job `unreal` runs selected `host:unreal` projects in Epic's `dev-slim` image of each engine a tracked `.uproject` names
- Unreal projects hold their targets on every machine, and a task run without the engine its `.uproject` associates refuses, naming where it looked
- Unreal image pulls sign in to GHCR as the repository owner, the account `EPIC_GHCR_TOKEN` belongs to

## [04]-[TOOLS]

Composite actions and the mise environments jobs load:
- Workflows name composite actions and reusable workflows by `$/` paths, read from the archive of the commit a run started from
- Workflows accept YAML anchors, and runner 2.338.2 rejects them in composite action manifests before any job step runs
- Runners fail a job before its first step where a tracked symlink of the archive names an untracked file
- Action `tools` replaces a restored mise with its newest release, as an older mise refuses a newer lock format
- Mise caches hold one entry per platform keyed by its locks, saved by one row each, and rows loading `ci-llvm` or `ci-clangsharp` install their tools over it
- Job containers install mise tools in the runner's tool cache, outside the checkout
- Windows jobs keep mise tools in `<workspace drive>/mise`, as `cmd.exe` finds no command past 8191 `PATH` characters and `C:` writes slower
- Action `tools` sets `RUSTUP_INIT_SKIP_PATH_CHECK`, as macOS runner images hold a Homebrew rustup that `rustup-init` reports as an installed Rust before mise installs its own
- Action `tools` downloads Xcode's `MetalToolchain` component on macOS where the repository tracks a `.metal` file and Xcode lacks it
- Hosted Linux rows load mise environment `ci-linux` with further environments per row, and macOS, Windows, and Unreal jobs load `ci`, row `Windows` with `ci-llvm`
- Environment `ci` sets `enable_tools` to the tools its jobs' steps, Nx tasks, and graph creation run, and skips Playwright browsers
- Environment `ci-linux` sets `disable_tools` to the tools no Linux job runs, as the full Linux set outgrows the free disk, and a new tool row joins Linux jobs by itself
- Environment `ci-linux` skips the Blender and darkroom environments, as Nx Python targets sync their own environments through `uv run`
- Mise environments replace each other's arrays, so Linux jobs take an environment of their own in place of rows added to `ci`
- Environment `ci-llvm` states alias `llvm`, which `enable_tools` of `ci` names, so Windows rows install the base LLVM row
- Linux rows loading `ci-llvm` install a second LLVM row under that alias, as `disable_tools` of `ci-linux` names the base row alone
- Second LLVM row takes its values from the base row and its version from `mise.lock`, so `mise lock --check` fails once their versions differ
- Row `Windows` loads LLVM for the resource directory Rasm.Rhino's binding generation reads
- Environment `ci-linux` limits the ClangSharp generator row to macOS and Windows, as a tool `disable_tools` names stays off in later environments
- Row `Linux` loads `ci-clangsharp`, which restates that row by name at its `mise.lock` version, as binding builds hash `mise current` of the row
- Environment `ci-no-uv` disables mise's uv dependency provider on rows whose tasks read no root Python environment
- Environment `ci` states row `http:lldb`, the `lldb-dap` of LLVM's macOS archive, as a Mac with Nix takes an LLDB built with Python from it
- Environments state a `[tools]` row only with a lock of their own file, as a locked install fails on a row its lock lacks

## [05]-[CACHE]

Actions caches and cargo state of each workflow:
- Graph cache restores run before tool setup and use a prefix per runner OS and row or job, as rows of one OS infer different plugin entries
- Nx plugins check each entry of their `*.hash` file against its source files and recompute a stale one
- Graph caches leave out `cache`, task databases, the `xcode-packages` clones, and `file-map.json`
- Graph cache paths name `workspace-data/*`, as an excluded folder inside a named folder enters its archive
- Graph caches save whether a run passes or fails, keyed by a hash of every `*.hash` file, as those files change with plugin entries alone
- Graph cache saves skip a hash the restored key ends with
- Graph caches save from runs on `main` and `jdx/mise-action` tool caches from pushes to `main` alone, as a pull request's cache serves its own re-runs alone
- `jdx/mise-action` keys hosted jobs' tools by platform, bootstrap arguments, `mise.lock`, the `mise.ci*` environment files, and `rust-toolchain.toml`
- Tool cache keys leave out `mise.toml` and the OS and machine mise files, as `mise.lock` pins every tool and those files change with hooks and rows no tool reads
- GitHub-hosted jobs hold rustup and cargo homes inside the mise folder `jdx/mise-action` caches, and a restored cache holds the Rust toolchain
- Hosted jobs restore both analyzers and mise freshness state as one entry, as an entry per analyzer overwrote the other's freshness rows
- Analyzer entries key on a hash of both providers' freshness rows, the source hashes mise compares, so a changed source or `sources` list keys a new entry
- Analyzer entries save from pushes to `main` on rows setting `save` where that hash differs from the restored entry's
- GitHub-hosted jobs cache no pnpm store, as restoring its archive takes longer than the downloads a warm store saves
- GitHub-hosted Linux jobs with the uv dependency provider enabled restore `.cache/uv` before mise bootstrap
- CI rows setting `cmake` restore vcpkg binary archives and registry data before tool setup, as mise provider `vcpkg` writes the registry data
- Cache entries of vcpkg save from pushes to `main` keyed by a hash of their archives, which vcpkg names by ABI hash
- CI rows setting `cmake` run `typegen--cmake` before selecting tasks
- Past the 10 GB repository limit GitHub evicts caches by oldest last access
- Rust rows keep cargo state in bucket `cargo` through `runs-on/cache`, as a state per row and lock would evict the mise entries every row restores
- Cargo state holds the cargo build folder, Dylint outputs and drivers, and the registry and git database of the mise cargo home
- Cargo state keys name row, architecture, `rust-toolchain.toml`, and `Cargo.lock`, and a changed lock restores the newest state of its toolchain
- Rust rows restore state only where `nx show projects` lists a project in scope for their targets
- Pushes missing the exact state key run Rust tasks past the Nx cache, then save state, as state saved over cache hits lacks the new build
- Restores holding no state count as a miss, as `runs-on/cache` leaves `cache-hit` empty where it restores nothing and `false` for a prefix match alone

## [06]-[DEPLOY]

Workflow `Deploy` triggers and steps:
- `Deploy` runs on each push to `main` apart from `CI`, as fixes apply past a failing test
- First attempts apply when a change reaches `@rasm/infra:deploy--pulumi` or first-parent history has no successful push
- Successful re-runs serve as a later push's base, as a re-run applies the tip of `main`, which holds the run's commit
- `deploy--pulumi` hashes every file of `@rasm/infra` and of each project it depends on, and an edit to any of them starts an apply
- Job `affected` asks Nx whether a first-attempt push with a comparison base reaches the deploy task, and job `deploy` runs when it does or when no push selected it
- Job `deploy` alone holds environment `deploy`, so each GitHub deployment records one apply
- One concurrency group queues push, scheduled, and dispatched runs, as applies of the same stacks must not overlap
- CI runs wait for no deploy, and Docker keeps the Unreal job's container through a daemon restart (`live-restore`) while a `docker` call during one fails
- Doppler config `deploy` changes start `Deploy` through a Doppler webhook sending GitHub a `repository_dispatch` event
- `Deploy` runs daily, applying image tags that moved with no commit
- First-attempt pushes check out their commit; schedules, dispatches, and re-runs check out and apply the tip of `main`
- Job `affected` clones every commit without file contents, as action `base` and `nx affected` read history, and job `deploy` clones its one commit
- Job `deploy` runs on a GitHub-hosted runner, reads Doppler `deploy`, and runs with no Nx remote cache, independent of the cache server it deploys
- Job `deploy` signs in to Google Cloud as service account `deploy` through workload identity federation, under `id-token: write`
- Job `deploy` accepts each machine's host key on first contact and runs `mise bootstrap remote` on every machine before `nx deploy`
- `mise bootstrap remote` continues past an unreachable machine, and `nx deploy` runs after a failed bootstrap
- `nx deploy` applies the repository stack before machine stacks, and an unreachable machine fails its own stack alone
- `nx deploy @rasm/infra` creates the whole Nx project graph, and a plugin failing graph creation stops each deploy before any stack applies
- Job `deploy` allows 120 minutes, the `jactionlint` limit, as a machine stack allows an Unreal image pull `2h` (`customTimeouts`)
- After the apply, job `deploy` runs `nx dry-run @rasm/infra -c converged`, and `--expect-no-changes` fails it where a second apply changes a resource

## [07]-[RELEASE]

Workflow `Release` credentials and jobs:
- Release checkouts fetch full history, as `nx release` reads lockfiles and root manifests at each commit after a tag, one request each in a partial clone
- Job `version` runs `nx release` on macOS, as Apple release projects enter only the macOS graph
- Job `version` outputs the release commit and its projects only where `nx release` committed, as each versioned project writes its manifest
- Job `version` assigns tagged `host:unreal` projects to job `unreal`, as their `attach` target packs inside their engine image on derby's runner
- Job `version` assigns each other tagged project with an `attach` target by the tasks its `attach` reaches in the task graph
- Tasks of a `host:browser` project send it to job `browser`, as its renders take the Linux runner image of CI row `Browser`
- Projects tagged `technology:cmake` go to job `cmake`, judged by their own tag alone, as the tasks an attach reaches tag a dependent project too, and the rest go to job `deliver`
- Job `cmake` attaches them on a runner per platform, as CPack names an archive by system and processor, and `nx run-many` skips a project a graph lacks
- Jobs run only where job `version` lists a project for them or, for `deliver`, where the run publishes, and a preview or a release with no tag delivers nothing
- Jobs `deliver` and `unreal` read environment `release` with `deployment: false`, for its secrets and the OIDC `environment` claim registries match, and record no deployment
- Jobs `deliver`, `browser`, `cmake`, and `unreal` check out the release commit, and a failure after pushed tags re-runs that job alone
- `import-codesign-certs` imports one p12 per call, and the Developer ID import reuses the Apple Development import's keychain where both run
- `pack` targets find each codesign identity by name in the user keychain list, which `import-codesign-certs` sets to its keychain first
- Apple Development expires 2027-09-13 and Developer ID Application 2027-12-24, and a renewal replaces its p12 rows in Doppler and 1Password
- `Release` sets `cache-mode: none` and reads no Nx remote cache, as a file restored from a cache or a pack another machine cached reaches what it publishes
- Job `version` holds `contents: write` for tags and releases, and job `deliver` for release files
- Job `deliver` holds `id-token: write` for the OIDC tokens of trusted publishing on npm, PyPI, NuGet, and crates.io, and of Google Cloud
- Job `version` lists the publish technologies of tagged projects, and job `deliver` signs in to NuGet and crates.io only where one publishes there
- `NuGet/login` and `rust-lang/crates-io-auth-action` trade the OIDC token for the `NUGET_API_KEY` and `CARGO_REGISTRY_TOKEN` publish targets read
- Job `deliver` runs `nx release publish` without `--projects`, which drops publish task dependencies, and each publish target skips an untagged project

## [08]-[MAINTENANCE]

Workflow `Maintenance` and its job:
- Job `advisories` runs `check--cargo-deny-advisories` weekly past the Nx cache, as an advisory can name a crate of an unchanged lock

## [09]-[TIMINGS]

Sources of run, job, and task times and cache hits:
- Nx ends each run with its duration, cache hit share, and critical path, in every job log
- Nx appends a run report to the job summary of each top-level run on GitHub, and `@rasm/nx-workspace` annotates each failed or stopped task
- Nx task database `*.db` of workspace data holds start, end, and status of every task in `task_history`, keyed to `task_details` by hash
- Rows upload the task database of their run with their reports as artifact `<row>-reports-<attempt>`
- Rows upload `project-graph.json` beside it, and a task machines hash apart differs in an input or in its project's configuration there
- Row `macOS` uploads each `test--xcodebuild` result bundle, holding attachments and window captures of failing tests
- Rows upload each CMake build tree's `CMakeConfigureLog.yaml` and `LastTest.log`, where a failed configure and a failed suite write their detail
- Rows upload `.artifacts/crashes`, where fuzz harnesses write each failing input and row `macOS` copies every `.ips` crash report of the run
- Rows upload each .NET crash dump, and failed rows the managed stacks `dotnet-dump analyze` prints for every thread
- `duckdb` reads the task database through `ATTACH '<file>' (TYPE sqlite)`, times in milliseconds
- Batch executors stamp each task with its own start and end, and the critical path of a batch holds task times
- First `nx` commands of a job create the project graph, and their time holds graph creation, longest after a plugin change
- `gh api repos/<owner>/<repository>/actions/runs/<run>/jobs` returns start and end of each job and step, a job's `created_at` to `started_at` its runner pickup
- Runs wait in a concurrency queue from their own `created_at` to the earliest `created_at` of their jobs
- Manual runs of `CI` take input `uncached`, which runs each row's Nx tasks past the task cache
- `NX_PERF_LOGGING=true` prints each task's time and graph creation times, and `NX_PROFILE=<file>` writes a trace of a run's tasks
- `vitest bench workspace.bench.ts --reporter=verbose` in `tests/products/developer/nx/graph` times graph creation and one task per ecosystem
- Task benchmarks time a cache restore, what every run pays, and a run past the cache over kept tool state, the least a change costs
