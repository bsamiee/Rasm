# [NX]

Rules workspace plugins and `nx.json` follow, and Nx behavior behind them that their files do not state.

## [01]-[PLUGINS]

Plugin rules, globs, metadata, `targetDefaults`, and what Nx does with each:
- Workspace plugins sit in `products/developer/nx/<name>/`, and `nx.json` `plugins` registers each
- Plugins build on `Plugin` of `@rasm/nx/plugin`, infer targets from manifests, and read manifest `nx` fields only for facts no other row states
- `Plugin` merges project parts by verb. Root checks keep a `check--<tool>` target per checker
- `nx run-many -p rasm -t check--tsc check--oxlint check--knip check--conformance check--jscpd` runs workspace checks including clone detection
- `hk check` checks selected files with Oxlint and builds their owning TypeScript programs. Shared compiler and package inputs trigger a full pass
- `nx affected -t build check test` includes consumers. TypeScript `build` emits declarations and `check` runs no-emit programs and package checkers
- Editor suggestions require the TypeScript language service
- Nx resolves workspace-plugin executors from source outside `node_modules`, so `executors.json` keeps published `./dist` paths with no setup build
- `@rasm/nx-typescript` `nx-release-publish` runs `<manager> publish --tag {args.distTag} {args.file}` over a publishable manifest's `pack` tarball
- Nx's `package-json` plugin adds `@nx/js:release-publish` to non-private manifests, and a row naming another executor replaces the inferred target
- `targetDefaults["@nx/js:release-publish"]` restamps executor `@rasm/nx:release-publish` with `dependsOn: ["..."]` as a merge guard
- Projects carry only `release` (versioned projects) and `docker` (container consumers) as unqualified tags
- OS, technology, host, and engine facts live in project `metadata` (`platforms`, `technologies`, `host`, `engines`)
- Plugin globs match only project marker files, and plugins read side files inside `createNodes` and hash them into their cache key
- Inferred targets hold one configuration on every machine of a platform, as Nx hashes every target of a project into each of its tasks
- Changed files matching a `createNodes` glob reconfigure their owner (`rasm` if unowned); deleted or renamed matches select every task
- `Plugin.readTsconfigEmit` of `@rasm/nx/plugin` walks `extends` and local `references` for every plugin reading TypeScript emit
- `@rasm/nx/plugin` and `@rasm/nx/evaluate` hold graph-time code (import tracing, tsconfig walks, input joins, config evaluation), and `@rasm/nx/workspace` holds the paths, files, and data executors read
- Graph plugins parse project metadata in pure TypeScript where possible (`@rasm/nx-typescript` `Tsconfig`, `@rasm/nx-rust` `CargoConfig`, `@rasm/nx-swift` `XcodeProject`, `@rasm/nx-rhino` MSBuild XML) to avoid spawning language toolchains during graph construction
- `@rasm/nx-metal` infers macOS Metal static analysis (`check--metal`) and shader benchmarks from `metal.cfg` and `Package.swift` manifests
- `@rasm/nx-rhino` infers Rhino `.rhp`/`.gha` packaging and Yak publishing directly from `.csproj` XML and `Directory.Build.props` without spawning MSBuild
- `@rasm/benchmark` (`libs/typescript/developer/benchmark`) provides shared benchmark suites, paired `--base-ref` ABBA gating, baselines, and ledger records consumed by ecosystem plugins and `tests/benchmarks/`
- `@rasm/nx-typescript` infers Worker binding types from `cloudflare.config.*` through the Cloudflare SDK
- `@rasm/nx-dotnet` reads paths, configurations, and project kinds from MSBuild evaluation, and settings every build needs stay in MSBuild files
- .NET builds pass only switches with no property form (`-check`, `-mt`, `-bl`), a failed task keeps `<ArtifactsPath>/logs/<task>.binlog`
- C++ projects join graph creation after `configure`; `check--cpp` fails when a project joins late so the next run selects its tasks
- Stale CMake trees (an input vanished, changed, or newly globbed) warn with those paths and `nx run rasm:configure`, as an error stops it too
- Plugin `include` and `exclude` rows in `nx.json` filter graph creation, and root `.gitignore` filters `nx affected`
- `targetDefaults` rows accept `filter.projects` (`tag:release`, `tag:docker`) and merge into inferred targets without creating missing ones
- Configuration options merge over target defaults, and outputs vary per configuration only through `{options.<name>}`
- Add custom runners to `dependsOn` for `test` or `bench` while preserving inferred dependencies with `"..."`
- `dependsOn` entries naming projects that lack the target, or self/`^<target>` entries naming nonexistent workspace targets, fail conformance; Nx skips a self or `^<target>` entry only when its project or dependency omits a target that exists elsewhere
- Conformance rules under `tools/conformance/<rule>/rule.ts` load directly via Node's native TypeScript type stripping once `nx.json` `conformance.rules` lists them, refuse invalid task/cache combinations (`continuous: true` with `cache: true` or `parallelism: false`, cached `build`/`pack` without outputs, unaligned `catalog:` groups, broken plugin executor/generator schemas), and apply safe deterministic fixes (`exports` ordering, redundant `tsconfig` fields, leaf clean/noop `inputs: []`) via `nx conformance` fix generators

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
- Executor import closures follow static and dynamic imports, skip type-only imports and declarations, and hold only modules a task runs
- Target `dependsOn` and inputs stay out of other tasks' hashes, and task hashes include configuration names and overrides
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
- Nx enables its daemon locally (`useDaemonProcess: true`) with `.config/patches/pnpm/nx@*.patch` truncating `daemon.log` in place at 1 MiB, disables it in CI (`NX_DAEMON=false`), and loads plugins in-process (`NX_ISOLATE_PLUGINS=false`)
- In-process plugins share one config evaluation pool of up to 8 workers, and a `fresh` evaluation runs in a worker of its own
- On macOS, the patched Nx local cache restores plain task outputs via APFS `COPYFILE_FICLONE` rather than byte copies
- `-c <configuration>` applies to each dependency declaring that configuration, and other dependencies run their default
- Nx refuses task cycles and continuous dependencies with `parallelism: false` at either end
- Nx finishes each batch before dispatching other tasks, restores cache hits per batch wave, and records results before the next wave
- SwiftPM and Xcode lock the scratch or DerivedData directory for each invocation, including across Nx processes
- CMake tasks lock their source tree across concurrent Nx runs from configure through build and test
- Nx reuses local Xcode test products when their stamp matches the cached one. Otherwise it runs `build-for-testing` first
- Xcode runs the built `.xctestrun` with `test-without-building`, so test execution never needs to resolve the workspace again
- `clean -c cache` runs `nx reset` in `postTasksExecution`, after Nx writes the clean task's terminal output
- Nx shares task outputs and their database under `~/.nx/<id>/`. Each checkout keeps its graph in `.nx/workspace-data`
- To isolate a run, set `NX_WORKSPACE_DATA_DIRECTORY="$dir/workspace-data"` and `NX_CACHE_DIRECTORY="$dir/cache"` under one scratch directory
- Setting only the workspace data directory disables sharing and sends task output to `.nx/cache`, even with `--skipNxCache`

## [05]-[REMOTE_CACHE]

Remote cache clients and machine-sharing inputs:
- Nx reads `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` and `NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN`, which Forge sets on workstations
- CI reads the server from an Actions variable Pulumi sets from Forge's inventory, with a read-write token on `main` pushes and `NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY=true` elsewhere
- .NET, Vitest, and Playwright targets omit `CI` from inputs because builds normalize paths, forbid `.only`, and disable snapshot writes everywhere
- Vitest, Playwright `pack`, Cargo (`rustc -vV`), and Python targets hash platform, keeping Linux, macOS, and Windows caches isolated
- Swift targets hash compiler version, SDK build, and platform rather than `swift --version` macOS build strings
- Xcode targets add `xcodebuild -version`, `XCODE_XCCONFIG_FILE`, and only linked SwiftPM package targets
- Root project `rasm` holds no Docker targets, allowing macOS and Linux to share root cache entries
- Each CI runner checks the cache service once before running affected tasks. An unreachable cache leaves that runner on local caching for the step
