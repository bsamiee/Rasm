# [NX]

Rules workspace plugins and `nx.json` follow, and Nx behavior behind them that their files do not state.

## [01]-[PLUGINS]

Plugin rules, globs, `targetDefaults` rows, and what Nx does with each:
- Plugins use what Nx and its official plugins provide, and behavior an `nx.json` field or plugin option can state stays out of plugin code
- Plugins infer every project, target, and dependency from manifests and tool output, and manifest `nx` tables add only facts no tool reports
- Plugin globs match only files marking a project at their path
- Inferred targets hold one configuration on every machine of a platform, as Nx hashes every target of a project into each of its tasks
- `mise install` builds .NET and Swift analyzers before graphs, and a missing one leaves its projects out with a warning naming its build
- Stale analyzers fail the graph, and a missing Swift analyzer leaves out Xcode targets alone
- Changed files matching a plugin's `createNodes` glob are a configuration change of the project owning their path, root project `rasm` for unowned files
- Deleted or renamed matches select every task, as Nx checks only that a matching path is gone, never that it marked a project
- Plugins read side files inside `createNodes` and hash them into their cache key, as Nx accepts results keyed by a file outside the glob
- Nx draws no edge for a `workspace:<package>@<range>` alias, as it looks a dependency up by its own name, and `@rasm/nx-typescript` adds the edge from the dependent's `node_modules` link
- C++ projects join the graph at a configure, and `check--cmake` fails where one joins after `nx` selected the run's tasks, so the next run selects its tasks
- Root files marking a root target (`Cargo.toml`, `uv.lock`, `Workspace.slnx`, `CMakePresets.json`, `package.json`, `pnpm-lock.yaml`) select every root task
- Root tasks a root file selects restore from cache unless their own inputs changed, as Nx splits no project at `.`
- Plugin `include` and `exclude` rows of `nx.json` limit the graph alone, as `nx affected` matches changed files against raw `createNodes` globs
- Root `.gitignore` and root `.nxignore` alone keep a changed file out of `nx affected`
- `targetDefaults` keys take an array of rows with `filter.projects`, tags included, and merge into inferred targets without creating one
- Configuration options merge over a target's default options, so plugins state an option in each configuration its default value is wrong for
- Outputs vary per configuration through `{options.<name>}` alone, and `nx:run-commands` warns of an object option only where a command forwards arguments
- Add independently declared runners to `dependsOn` for `test` or `bench` aggregates and keep inferred entries with `"..."`
- `dependsOn` entries naming projects, by name or pattern, warn "misconfigured" on each task they plan no dependency for
- `dependsOn` strings of form `<project>:<target>` naming no project warn as a target name holding `:` no project holds
- `^<target>` entries plan over graph edges alone and never warn, so one naming a target a platform lacks plans nothing there

## [02]-[HASHING]

Task hash contents:
- Input files hash whole, and JSON files alone take a field filter
- Tool tables stay in the manifest their tool reads in place of a file per table, and an edit to one table reruns every task hashing that manifest
- Hash inputs name a tool by identity (compiler version, platform, installer URL) and no machine path, as host state differs between machines
- Each file belongs to the deepest project holding it, and a `{projectRoot}` fileset matches a project's own files alone
- Plugins name files a tool loads from below a project folder by `{workspaceRoot}`, as no plugin sees projects another plugin infers there
- Each task hashes its project's root, tags, named inputs, and each target's name, executor, outputs, options, configurations, and parallelism
- Dependency and executor projects whose inputs a task hashes add their root, tags, named inputs, and targets to its hash
- Filesets hash files they match and never their patterns, so targets with a result depending on graph members name them in `{ input, projects }`
- Tasks hash executor packages for `@nx/` and `@nrwl/` executors alone, and `infer` adds each module other executors load to their targets' inputs
- Target `dependsOn` and inputs stay out of other tasks' hashes
- Inputs belong to a target and never to a configuration, and a task hash holds its configuration name and overrides
- Runtime inputs hash a command's stdout and stderr whatever its exit code, so a probe a host cannot run hashes its refusal
- `{ fileset, includeIgnored: true }` hashes a gitignored or linked path from disk, and a linked file where it points
- `includeIgnored` filesets count toward `nx affected` only where they overlap a task's declared outputs
- Projects owning no tracked file hold no entry in Nx's file map, and a task with inputs reaching one through a graph edge fails to hash

## [03]-[SELECTION]

How `nx affected` reaches tasks:
- Selection passes to a dependent task through `dependentTasksOutputFiles` inputs alone, never through plain `dependsOn`
- Runtime and env inputs change a hash, and `nx affected` never selects through them
- `nx affected` learns of moved external packages from JavaScript lock files alone
- `nx show projects --affected --withTarget=<target>` lists projects owning an affected task of that target, and without the flag every touched project
- `nx affected --explain --verbose` prints each task's selection reason
- Changes to a root uv member or a package root `package.json` names select project `rasm` and its workspace-wide checks (jscpd, knip, cargo-deny)
- In a working tree other sessions edit, `nx affected -t check --files=<paths> --exclude=rasm` checks one change, as their uncommitted work fails workspace-wide checks
- Manifest and lock changes keep `rasm` in the run, and `nx run rasm:check--ty` types root uv members `--exclude=rasm` leaves out

## [04]-[EXECUTION]

Task runs and their order:
- Nx writes each task's terminal output to `terminalOutputs/<hash>` in its cache folder once the task ends, so `nx reset` runs from a plugin's `postTasksExecution`, which follows every write of the run
- Runs stop before their first task on a task cycle, unless `NX_IGNORE_CYCLES` or `--nxIgnoreCycles` is set, and on a continuous dependency either end of which sets `parallelism: false`
- Nx runs one batch at a time, starts no other task while it runs, and stores its results when it ends
- Targets running `xcodebuild` set `parallelism: false`, as builds into one build folder queue behind each other
- Targets running Ninja in a CMake tree set `parallelism: false`, as concurrent Ninja runs in one tree corrupt `.ninja_log` and `.ninja_deps`
- Concurrent first package resolutions into one build folder can fail
- Project `Rasm-Package` tests every Swift suite in one `xcodebuild` run, as one suite costs about what all of them cost

## [05]-[REMOTE_CACHE]

Remote cache clients and the inputs deciding which machines share a result:
- Owner's Mac reads Doppler `dev` through mise `[env]` with the `doppler` of its inherited PATH, and uses its local cache while `dev` holds no row
- Pull request runs read the remote cache with a read-only token, and push and manual runs write it
- Owner's Mac and CI jobs share one remote cache, and results serve each machine with matching hash inputs, row `macOS` the Mac's Swift and Xcode tasks
- .NET targets hash no `CI`, as every build writes `/_/` in place of the repository root and restores in locked mode
- Vitest targets hash no `CI`, as their executor refuses `.only` and writes no missing snapshot on every machine
- Vitest targets hash platform, as suites read host shells and file systems, and no Mac result of theirs serves a Linux or Windows job
- Playwright targets hash environment variables their config reads except `CI`, as each one runs `playwright test --forbid-only`
- `pack--playwright` hashes the platform its images render on
- Swift targets hash compiler version, SDK build, and platform, as `swift --version` adds its host's macOS version, which a runner and a Mac differ in
- Xcode targets add `xcodebuild -version` and `XCODE_XCCONFIG_FILE` content to those inputs
- Xcode targets hash the SwiftPM targets their linked package products reach alone, and other Swift changes leave an app's result cached
- Cargo targets hash `rustc -vV`, which prints its host triple, and no Mac result of theirs serves a Linux job
- Python checks and tests hash platform, and no Mac result of theirs serves a Linux job
- Root project `rasm` holds no Docker Engine target, and its tasks share keys between the Mac and Linux
- Nx sets no remote cache timeout and stops a run on a read answered other than 200 or 404 or left unconnected, and no setting overrides the stop
- `@rasm/nx-workspace` reads the cache server with its token once before the tasks of each `nx` run that uses the remote cache, outside any task
- Reads answered other than 200 or 404, refused, or past option `remoteCacheTimeout` print one warning and empty `NX_SELF_HOSTED_REMOTE_CACHE_SERVER`
- Nx stores nothing and reports no error for a write answered 403 or 409, and fails a task after 6 attempts of any other failed write
