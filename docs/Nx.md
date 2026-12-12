# [NX]

Rules workspace plugins and `nx.json` follow, and Nx behavior behind them that their files do not state.

## [01]-[PLUGINS]

Plugin rules, globs, metadata, `targetDefaults`, and what Nx does with each:
- Workspace plugins under `products/developer/nx/`: `workspace`, `typescript`, `vite`, `vitest`, `playwright`, `python`, `rust`, `dotnet`
- Native, host, and infra plugins complete that set: `cpp`, `swift`, `blender`, `chrome`, `claude-code`, `uxp`, `unreal`, `docker`, `pulumi`
- Every plugin builds on `Plugin` of `@rasm/nx/plugin`, infers targets from manifests, and reads manifest `nx` fields only for unreportable facts
- `Plugin` groups `<verb>--<tool>` (`build--{typescript,vite}`, `check--{typescript,publint,conformance}`, `test--{vitest,playwright}`) under `<verb>`
- Projects carry only `release` (versioned projects) and `docker` (container consumers) as unqualified tags
- OS, technology, host, and engine facts live in project `metadata` (`platforms`, `technologies`, `host`, `engines`)
- Plugin globs match only project marker files, and plugins read side files inside `createNodes` and hash them into their cache key
- Inferred targets hold one configuration on every machine of a platform, as Nx hashes every target of a project into each of its tasks
- `nix run .#setup -- analyzers` builds the .NET analyzer and, on macOS, the Swift analyzer. CI selects setup steps for each graph
- Changed files matching a `createNodes` glob reconfigure their owner (`rasm` if unowned); deleted or renamed matches select every task
- `NxWorkspace.readTsconfigEmit` of `@rasm/nx/workspace` walks `extends` and local `references` for `@rasm/nx-{typescript,vite,pulumi,workspace}`
- `@rasm/nx-typescript` infers Worker binding types from `cloudflare.config.*` through the Cloudflare SDK
- `@rasm/nx-typescript` sets `dependsOn` to `build--typescript` for hybrid TS/Vite deps, else `^build`, and splits `check--{typescript,publint}`
- C++ projects join graph creation after `configure`; `check--cpp` fails when a project joins late so the next run selects its tasks
- Stale CMake trees (an input vanished, changed, or newly globbed) warn with those paths and `nx run rasm:configure`, as an error stops it too
- Root marker files (`Cargo.toml`, `uv.lock`, `Workspace.slnx`, `CMakePresets.json`, `package.json`, `pnpm-lock.yaml`) select every root task
- Root tasks restore from cache unless their own inputs changed
- Plugin `include` and `exclude` rows in `nx.json` filter graph creation; root `.gitignore` and `.nxignore` filter `nx affected`
- `targetDefaults` rows accept `filter.projects` (`tag:release`, `tag:docker`) and merge into inferred targets without creating missing ones
- Configuration options merge over target defaults, and outputs vary per configuration only through `{options.<name>}`
- Add custom runners to `dependsOn` for `test` or `bench` while preserving inferred dependencies with `"..."`
- `dependsOn` naming a missing project fails conformance; `^<target>` follows graph edges and skips platforms lacking it

## [02]-[HASHING]

Task hash contents:
- Input files hash whole, except JSON files which support field filters
- Tool tables stay inside manifests their tools read, so edits to one table rerun every task hashing that manifest
- Hash inputs record tool identity (compiler version, platform, installer URL) rather than machine paths
- Each file belongs to the deepest project holding it, so `{projectRoot}` matches a project's own files and cross-project reads use `{workspaceRoot}`
- Tasks hash project root, tags, named inputs, and target name, executor, outputs, options, configurations, and parallelism
- Dependency and executor projects whose inputs a task hashes add their root, tags, named inputs, and targets to its hash
- Filesets hash matched files rather than patterns, so graph-dependent targets use `{ input, projects }`
- Nx auto-hashes executors only for `@nx/` and `@nrwl/`; `Plugin` traces and adds loaded executor modules to inputs
- Target `dependsOn` and inputs stay out of other tasks' hashes, and task hashes include configuration names and overrides
- Runtime inputs hash command stdout and stderr regardless of exit code, so unavailable host probes hash their refusal
- `{ fileset, includeIgnored: true }` hashes gitignored or symlinked paths on disk and affects `nx affected` only where it overlaps declared outputs
- Projects owning no tracked file hold no file-map entry and fail hashing if reached through a graph edge

## [03]-[SELECTION]

How `nx affected` reaches tasks:
- Selection propagates to dependent tasks only through `dependentTasksOutputFiles` inputs, never through plain `dependsOn`
- Runtime and env inputs alter cache keys without triggering `nx affected`, and external package moves trigger selection only from JS lockfiles
- `nx show projects --affected --withTarget=<target>` lists affected owners of a target, and `nx affected --explain --verbose` explains selection
- Edits to root `uv.lock`, `package.json`, or `nx.json` select `rasm` (`check--{typescript,jscpd,python,rust,dotnet,cpp,conformance}`)
- Python editable inputs include the declared import links and typing markers. Wheel builds hash packaged sources
- `nx run rasm:check--python` checks uv members; `rasm:check--conformance` runs `tools/conformance` (`workspace`, `targets`, `tasks`, `boundaries`)

## [04]-[EXECUTION]

Task runs and scheduling constraints:
- Nx writes task terminal logs to `terminalOutputs/<hash>` after completion, so `clean -c cache` runs `nx reset` inside `postTasksExecution`
- Runs abort before starting on task cycles (unless `--nxIgnoreCycles` is set) or continuous dependencies with `parallelism: false`
- Batch executors run one batch at a time without concurrent non-batch tasks and persist results at batch end
- `@rasm/nx-typescript:check` batches Oxlint with per-task `tsc`, `publint`, and `knip`
- `@rasm/nx-vitest` batches non-browser suites while running browser and `bench` suites serially
- `@rasm/nx-playwright` infers `test--playwright` and `pack`
- `xcodebuild` and CMake Ninja targets set `parallelism: false` because shared Xcode build folders and `.ninja_log` corrupt under concurrent runs
- Project `Rasm-Package` tests every Swift suite in one `xcodebuild` invocation because one suite shares startup cost with all suites

## [05]-[REMOTE_CACHE]

Remote cache clients and machine-sharing inputs:
- CI uses the read-write token for pushes to `main`. Other events use the read-only token when available
- Forge supplies the workstation cache endpoint and session token. Nx reuses results across machines when their task hashes match
- .NET, Vitest, and Playwright targets omit `CI` from inputs because builds normalize paths, forbid `.only`, and disable snapshot writes everywhere
- Vitest, Playwright `pack`, Cargo (`rustc -vV`), and Python targets hash platform, keeping Linux, macOS, and Windows caches isolated
- Swift targets hash compiler version, SDK build, and platform rather than `swift --version` macOS build strings
- Xcode targets add `xcodebuild -version`, `XCODE_XCCONFIG_FILE`, and only linked SwiftPM package targets
- Root project `rasm` holds no Docker targets, allowing macOS and Linux to share root cache entries
- Nx reads `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` and `NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN` from its process environment
- Nx ignores HTTP 403 and 409 cache writes and fails a task after 6 failed attempts of any other write error

## [06]-[SHARED_WORKTREE]

Rules for concurrent agents sharing one checkout:
- `commit-msg` and `nx` load Nx plugins and `{vite,vitest,playwright,cloudflare}.config.*`, so partial edits break every concurrent agent
- Update declaring modules, `package.json` `exports`, and importers in one step, or stage via `node:module` `registerHooks` and copy atomically
- Prove graph-loaded modules at once (`node --input-type=module -e "await import('<module>')"`, then `nx show projects`), restoring if either fails
- Commit named paths (`git add -A -- $P && git commit -- $P && git reset -- $P`), and update shared locks via `git commit-tree` + `git update-ref`
- Keep folders disjoint, check `git status --short -- <file>` before touching external files, and request peer changes by message or report
- Gate edits on `hk check <paths>` (or `nx affected -t check --files=<paths> --exclude=rasm`), batch heavy `nx` runs, and snapshot warm runs
