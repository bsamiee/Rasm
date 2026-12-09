# [NX]

Rules workspace plugins and `nx.json` follow, and Nx behavior behind them that their files do not state.

## [01]-[PLUGINS]

Plugin rules, globs, metadata, `targetDefaults`, and what Nx does with each:
- Workspace plugins under `products/developer/nx/`: `workspace`, `typescript`, `vite`, `vitest`, `playwright`, `python`, `rust`, `dotnet`
- Native, host, and infra plugins complete that set: `cpp`, `swift`, `blender`, `chrome`, `claude-code`, `uxp`, `unreal`, `docker`, `pulumi`
- Every plugin builds on `@rasm/nx` `createPlugin`, infers targets from manifests, and reads manifest `nx` fields only for unreportable facts
- Projects carry only `release` (versioned projects) and `docker` (container consumers) as unqualified tags
- OS, technology, host, and engine facts live in project `metadata` (`platforms`, `technologies`, `host`, `engines`)
- Plugin globs match only project marker files, and plugins read side files inside `createNodes` and hash them into their cache key
- Inferred targets hold one configuration on every machine of a platform, as Nx hashes every target of a project into each of its tasks
- `mise install` builds .NET and Swift analyzers before graphs; missing analyzers warn and skip, while stale analyzers fail graph creation
- Changed files matching a `createNodes` glob reconfigure their owner (`rasm` if unowned); deleted or renamed matches select every task
- `@rasm/nx-typescript` adds edges for `workspace:<package>@<range>` aliases from `node_modules` links because Nx core matches manifest names alone
- C++ projects join graph creation after `configure`; `check--cpp` fails when a project joins late so the next run selects its tasks
- Stale CMake trees (an input vanished, changed, or newly globbed) warn with those paths and `nx run rasm:configure`, as an error stops it too
- Root marker files (`Cargo.toml`, `uv.lock`, `Workspace.slnx`, `CMakePresets.json`, `package.json`, `pnpm-lock.yaml`) select every root task
- Root tasks restore from cache unless their own inputs changed
- Plugin `include` and `exclude` rows in `nx.json` filter graph creation alone; root `.gitignore` and `.nxignore` filter `nx affected`
- `targetDefaults` rows accept `filter.projects` (`tag:release`, `tag:docker`) and merge into inferred targets without creating missing ones
- Configuration options merge over target defaults, and outputs vary per configuration through `{options.<name>}` alone
- Add custom runners to `dependsOn` for `test` or `bench` while preserving inferred dependencies with `"..."`
- `dependsOn` naming a missing project warns "misconfigured", while `^<target>` follows graph edges alone and skips platforms lacking that target

## [02]-[HASHING]

Task hash contents:
- Input files hash whole, and JSON files alone support field filters
- Tool tables stay inside manifests their tools read, so edits to one table rerun every task hashing that manifest
- Hash inputs record tool identity (compiler version, platform, installer URL) rather than machine paths
- Each file belongs to the deepest project holding it, so `{projectRoot}` matches a project's own files and cross-project reads use `{workspaceRoot}`
- Tasks hash project root, tags, named inputs, and target name, executor, outputs, options, configurations, and parallelism
- Dependency and executor projects whose inputs a task hashes add their root, tags, named inputs, and targets to its hash
- Filesets hash matched files rather than patterns, so graph-dependent targets use `{ input, projects }`
- Nx hashes executor packages automatically for `@nx/` and `@nrwl/` alone, while `createPlugin` adds loaded executor modules to custom target inputs
- Target `dependsOn` and inputs stay out of other tasks' hashes, and task hashes include configuration names and overrides
- Runtime inputs hash command stdout and stderr regardless of exit code, so unavailable host probes hash their refusal
- `{ fileset, includeIgnored: true }` hashes gitignored or symlinked paths on disk and affects `nx affected` only where it overlaps declared outputs
- Projects owning no tracked file hold no file-map entry and fail hashing if reached through a graph edge

## [03]-[SELECTION]

How `nx affected` reaches tasks:
- Selection propagates to dependent tasks through `dependentTasksOutputFiles` inputs alone, never through plain `dependsOn`
- Runtime and env inputs alter cache keys without triggering `nx affected`, and external package moves trigger selection from JS lockfiles alone
- `nx show projects --affected --withTarget=<target>` lists affected owners of a target, and `nx affected --explain --verbose` explains selection
- Root uv or `package.json` edits select `rasm` (`check--typescript`, `check--jscpd`, `check--python`, `check--rust`, `check--dotnet`, `check--cpp`)
- In shared worktrees, `nx affected -t check --files=<paths> --exclude=rasm` isolates edits, and `nx run rasm:check--python` checks root uv members

## [04]-[EXECUTION]

Task runs and scheduling constraints:
- Nx writes task terminal logs to `terminalOutputs/<hash>` after completion, so `clean -c cache` runs `nx reset` inside `postTasksExecution`
- Runs abort before starting on task cycles (unless `--nxIgnoreCycles` is set) or continuous dependencies with `parallelism: false`
- Batch executors run one batch at a time without concurrent non-batch tasks and persist results at batch end
- `xcodebuild` and CMake Ninja targets set `parallelism: false` because shared Xcode build folders and `.ninja_log` corrupt under concurrent runs
- Project `Rasm-Package` tests every Swift suite in one `xcodebuild` invocation because one suite shares startup cost with all suites

## [05]-[REMOTE_CACHE]

Remote cache clients and machine-sharing inputs:
- Owner's Mac reads Doppler `dev` via mise `[env]` using inherited PATH `doppler`, falling back to local cache when absent
- Pull requests read remote cache with a read-only token, while pushes and manual runs write with a read-write token
- Owner's Mac and CI share one remote cache, reusing results whenever inputs match (`macOS Swift` and `macOS .NET` share Apple and Darwin builds)
- .NET, Vitest, and Playwright targets omit `CI` from inputs because builds normalize paths, forbid `.only`, and disable snapshot writes everywhere
- Vitest, Playwright `pack`, Cargo (`rustc -vV`), and Python targets hash platform, keeping Linux, macOS, and Windows caches isolated
- Swift targets hash compiler version, SDK build, and platform rather than `swift --version` macOS build strings
- Xcode targets add `xcodebuild -version`, `XCODE_XCCONFIG_FILE`, and only linked SwiftPM package targets
- Root project `rasm` holds no Docker targets, allowing macOS and Linux to share root cache entries
- `@rasm/nx-workspace` probes remote cache once before tasks; non-200/404 replies or waits past `remoteCacheTimeout` disable it with one warning
- Nx ignores HTTP 403 and 409 cache writes and fails a task after 6 failed attempts of any other write error
