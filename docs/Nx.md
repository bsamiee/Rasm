# [NX]

Rules workspace plugins and `nx.json` follow, and Nx behavior behind them that their files do not state.

## [01]-[PLUGINS]

Plugin rules, globs, metadata, `targetDefaults`, and what Nx does with each:
- Workspace plugins sit in `products/developer/nx/<name>/`, and `nx.json` `plugins` registers each
- Plugins build on `Plugin` of `@rasm/nx/plugin`, infer targets from manifests, and read manifest `nx` fields only for facts no other row states
- `Plugin` merges project parts by verb. Root checks keep a `check--<tool>` target per checker
- `nx run-many -p rasm -t check--tsc check--oxlint check--knip check--conformance check--jscpd` runs workspace checks including clone detection
- `hk check` runs file checks. Nx runs TypeScript programs and project checkers
- `nx affected -t build check test` includes consumers. TypeScript `build` emits declarations and `check` runs no-emit programs and package checkers
- Editor suggestions require the TypeScript language service
- Nx resolves workspace-plugin executors from source outside `node_modules`, so `executors.json` keeps published `./dist` paths with no setup build
- Nx's `package-json` plugin adds `@nx/js:release-publish` to non-private manifests, and a row naming another executor replaces the inferred target
- `targetDefaults["@nx/js:release-publish"]` restamps executor `@rasm/nx:release-publish` with `dependsOn: ["..."]` as a merge guard
- Projects carry only tags conformance option `allowedTags` lists
- `release` marks versioned projects, and `bench:host` or `bench:headless` marks each `bench` owner by its `metadata.host`
- OS, technology, host, and engine facts live in project `metadata` (`platforms`, `technologies`, `host`, `engines`)
- Plugin globs match only project marker files, and plugins read side files inside `createNodes` and hash them into their cache key
- Graph plugins parse manifests and project files in TypeScript, and start a toolchain only for facts its evaluation alone decides
- `@rasm/nx/plugin` and `@rasm/nx/evaluate` hold graph-time code, and `@rasm/nx/workspace` holds paths, files, and data executors read
- Inferred targets hold one configuration on every machine of a platform, as Nx hashes every target of a project into each of its tasks
- Changed files matching a `createNodes` glob reconfigure their owner (`rasm` if unowned); deleted or renamed matches select every task
- `@rasm/nx-dotnet` reads paths, configurations, and project kinds from MSBuild evaluation, and settings every build needs stay in MSBuild files
- .NET builds pass only switches no property sets (`-m`, `-check` with `-mt:false`, `-bl`), a failed task keeps `<ArtifactsPath>/logs/<task>.binlog`
- C++ projects join graph creation after `configure`; `check--cpp` fails when a project joins late so the next run selects its tasks
- Stale CMake trees (an input vanished, changed, or newly globbed) warn with those paths and `nx run rasm:configure`, as an error stops it too
- Plugin `include` and `exclude` rows in `nx.json` filter graph creation, and root `.gitignore` filters `nx affected`
- `targetDefaults` rows accept `filter.projects` (`tag:release`) and merge into inferred targets without creating missing ones
- Configuration options merge over target defaults, and outputs vary per configuration only through `{options.<name>}`
- Add custom runners to `dependsOn` for `test` or `bench` while preserving inferred dependencies with `"..."`
- Nx skips a self or `^<target>` `dependsOn` entry whose project omits the target, and conformance refuses one no project declares
- Conformance refuses a `dependsOn` entry whose named projects all lack its target
- `nx conformance:check` loads the rules registered in `nx.json` from `tools/conformance/`
- TypeScript conformance reports missing package export files. TypeScript reports compiler configuration and program errors

## [02]-[HASHING]

Task hash contents:
- Input files hash whole, except JSON files which support field filters
- Tool tables stay inside manifests their tools read, so edits to one table rerun every task hashing that manifest
- Hash inputs record tool identity (compiler version, platform, installer URL) rather than machine paths
- Each file belongs to the deepest project holding it, so `{projectRoot}` matches a project's own files and cross-project reads use `{workspaceRoot}`
- Tasks hash their project's root, tags, named inputs, and every target's name, executor, outputs, options, configurations, and parallelism
- Tasks hash `nx.json`, `.gitignore`, `.nxignore`, installed `nx` and `typescript`, `NX_CLOUD_ENCRYPTION_KEY`, and root tsconfig without `paths`
- Dependency projects a `^` input reaches add their project configuration and root tsconfig, and a workspace executor's project adds its files
- Continuous dependencies add their declared inputs and externals to each task depending on them, unless the edge sets `inputs: false`
- Filesets hash matched files rather than patterns, so graph-dependent targets use `{ input, projects }`
- Installed `@nx/` and `@nrwl/` executors hash their package and its externals, others every external unless an input lists `externalDependencies`
- `Plugin` traces loaded executor modules and adds them to inputs
- Executor import closures follow static and dynamic imports, skip type-only imports and declarations, and hold only modules a task runs
- Target `dependsOn` and `inputs` stay out of every hash, only files and values the inputs select enter it
- Task hashes add project, target, configuration name, and overrides sorted by key
- Runtime inputs hash command stdout and stderr regardless of exit code, so unavailable host probes hash their refusal
- `{ fileset, includeIgnored: true }` hashes gitignored or symlinked paths on disk and affects `nx affected` only where it overlaps declared outputs
- Projects owning no tracked file hold no file-map entry and fail hashing if reached through a graph edge
- Python editable builds hash declared import links and typing markers, and wheel builds hash packaged sources

## [03]-[SELECTION]

How `nx affected` reaches tasks:
- Selection propagates to dependent tasks only through `dependentTasksOutputFiles` inputs, never through plain `dependsOn`
- Aggregate targets need the inputs of each tool. A checker with no outputs cannot pass changes through `dependentTasksOutputFiles`
- Runtime and env inputs alter cache keys without triggering `nx affected`, and external package moves trigger selection only from JS lockfiles
- `nx show projects --affected --withTarget=<target>` lists affected owners of a target, and `nx affected --explain --verbose` explains selection
- Edits to `nx.json` or a root marker (`package.json`, `pnpm-lock.yaml`, `uv.lock`, `Cargo.toml`, `Workspace.slnx`, `CMakePresets.json`) select `rasm`
- Selected `rasm` tasks restore from cache unless their own inputs changed
- Edits to `@rasm/nx` runtime modules select every task whose executor loads them, and edits to graph-time modules select only `@rasm/nx` dependents

## [04]-[EXECUTION]

Task scheduling:
- Nx runs without its daemon (`useDaemonProcess: false`) on every machine and loads plugins in-process (`NX_ISOLATE_PLUGINS=false`)
- In-process plugins share one config evaluation pool of up to 8 workers, and a `fresh` evaluation runs in a worker of its own
- Nx restores cached outputs through Rust `fs::copy`, which clones each file on APFS, and copies every hit again as no daemon records outputs on disk
- `-c <configuration>` applies to each dependency declaring that configuration, and other dependencies run their default
- Nx refuses task cycles and continuous dependencies with `parallelism: false` at either end
- Playwright targets set `parallelism: false` unless they wait on a `webServer` task, as each run sizes its workers from every CPU
- Nx finishes each batch before dispatching other tasks, restores cache hits per batch wave, and records results before the next wave
- SwiftPM waits on its scratch directory's lock, and Forge's `xcodebuild` wrapper locks the DerivedData, cloned packages, and test run tree each invocation writes
- CMake tasks lock their source tree across concurrent Nx runs from configure through build and test
- Nx reuses local Xcode test products when their stamp matches the cached one. Otherwise it runs `build-for-testing` first
- Xcode runs the built `.xctestrun` with `test-without-building`, so test execution never needs to resolve the workspace again
- `clean -c cache` runs `nx reset` in `postTasksExecution`, after Nx writes the clean task's terminal output
- Task outputs sit in `.cache/.build/nx/cache`, which `nx.json` `cacheDirectory` names, so Nx keeps nothing under `~/.nx/<id>/`
- Graph, database, and plugin state sit in `.cache/.build/nx/workspace-data`, set as `NX_WORKSPACE_DATA_DIRECTORY` in the flake and Windows CI
- To isolate a run, set `NX_WORKSPACE_DATA_DIRECTORY="$dir/workspace-data"` and `NX_CACHE_DIRECTORY="$dir/cache"` under one scratch directory

## [05]-[REMOTE_CACHE]

Remote cache clients and machine-sharing inputs:
- Nx reads `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` and `NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN`, which Forge sets on workstations
- CI reads the server from an Actions variable Pulumi sets, writing on `main` pushes and setting `NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY` elsewhere
- .NET, Vitest, and Playwright targets omit `CI` from inputs because builds normalize paths, forbid `.only`, and disable snapshot writes everywhere
- Vitest, Playwright `pack`, Cargo (`rustc -vV`), and Python targets hash platform, keeping Linux, macOS, and Windows caches isolated
- Swift targets hash compiler version, SDK build, and platform rather than `swift --version` macOS build strings
- Xcode targets add `xcodebuild -version`, `XCODE_XCCONFIG_FILE`, and only linked SwiftPM package targets
- Root project `rasm` holds no Docker targets, allowing macOS and Linux to share root cache entries
- Each CI runner checks the cache service once before running affected tasks. An unreachable cache leaves that runner on local caching for the step
