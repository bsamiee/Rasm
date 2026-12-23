# [NX]

Workspace configuration and operations for Nx plugins.

## [01]-[PLUGINS]

- Register a workspace plugin in `nx.json`. Its `createNodes` glob matches project markers, and its inferred targets read the tool’s own configuration
- `@rasm/nx/plugin` assembles inferred targets. `@rasm/nx/workspace` provides paths and file operations for executors
- Rows stating `merge: true` keep their own executor, inputs, weight and prerequisites under a target of their own, which the operation's target runs
- Operation targets are uncached `nx:noop` joins stating every file one of their rows reads. `nx check <project>` is the one call, and reruns changed rows alone
- `variant` separates rows of one tool on different systems or programs
- `@rasm/nx:run` rows holding one plain command become `nx:run-commands`, which Nx runs in its own process with no module of ours in the key
- Set `merge` where another tool can contribute, as a second executor under one name replaces the first. Other rows are the operation itself
- Tasks reading another task's files depend on the row writing them, as a join writes nothing
- Rows of suites, benchmarks and stated `channels` name `@rasm/nx/launch` in `metadata.launch`, which prepares their home, channels and seed and leaves out the host's `OTEL_*`
- `hk check` runs file checks. Nx runs TypeScript programs and project checkers
- One batch compiles every TypeScript project of a run. Its executor hashes a member after its dependencies are written and restores it from the cache where their declarations stayed the same
- Editor suggestions require the TypeScript language service
- Nx resolves workspace-plugin executors from source outside `node_modules`, so `executors.json` keeps published `./dist` paths with no setup build
- Nx's `package-json` plugin adds `@nx/js:release-publish` to non-private manifests, and a row naming another executor replaces the inferred target
- Projects carry the tags Nx infers from a manifest (`npm:*`) and those `release` in `nx.json` selects by (`release`)
- OS, technology, host, and engine facts live in project `metadata` (`platforms`, `technologies`, `host`, `engines`)
- Rows only some systems can run state them in `platforms`, and other systems leave them out of the graph
- Projects take the tag `release` where every release row of theirs runs, so `nx release` versions what the running system delivers
- Publish rows state the variables they read in `credentials`
- Publish rows wait on the publishing of their dependencies
- Track files a plugin reads while inferring targets. Use glob listings when the target depends on which paths exist
- Deleting a project marker can affect every task. Keep plugin globs scoped to the markers they read
- `@rasm/nx-dotnet` reads paths, configurations, and project kinds from MSBuild evaluation, and settings every build needs stay in MSBuild files
- .NET builds use SDK scheduling
- `@rasm/nx-cpp` reads projects, targets and edges from CMake list files and presets. Its tasks configure the preset they need
- Plugin `include` and `exclude` rows in `nx.json` filter graph creation, and root `.gitignore` filters `nx affected`
- `targetDefaults` rows accept `filter.projects` (`tag:release`) and merge into inferred targets without creating missing ones
- Configuration options merge over target defaults, and outputs vary per configuration only through `{options.<name>}`
- Add custom runners to `dependsOn` for `test` or `bench` while preserving inferred dependencies with `"..."`
- Nx skips implicit dependencies when their targets are absent. Conformance reports an explicit project dependency that resolves to no task
- Run `nx conformance:check` for graph rules and `ast-grep test` for rule fixtures
- TypeScript conformance reports missing package export files. TypeScript reports compiler configuration and program errors

## [02]-[HASHING]

- Use `{projectRoot}` for the project’s files and `{workspaceRoot}` for files elsewhere in the checkout
- Use JSON field inputs for commands that read specific manifest fields
- Nx includes the root ignore files and `nx.json` in task hashes. Keep runtime options in the configs their tools read
- Nx hashes the root `tsconfig.json` into every task of every language, which holds references alone
- Use `^` or `{ input, projects }` when the task reads a dependency or an explicit group of projects
- Declare external dependencies and hash tool identities such as compiler versions or SDK builds
- A patched TypeScript tool keys its own installed files and the patch provider. Changing the linter binary alone leaves the compiler key intact
- `Plugin` adds modules and packages an executor loads to its inputs. Manifest targets take them through `"..."` among their inputs
- Declared `externalDependencies` add to what an executor loads, and an empty list states that a command reads no package
- Only targets with a launch policy load and hash that module, so an edit to it reruns suites and leaves builds, packs and checks cached
- Nx applies an exclusion to every fileset of its scope and merges the joins of each plugin, so a row states its own exclusions and a join drops them
- Executor import closures follow static and dynamic imports, skip type-only imports and declarations, and hold only modules a task runs
- Rows reading generated files run after `codegen` and `^codegen`, as `Plugin.configInputs` states. Generators state `^codegen` too, so Nx reaches every one upstream
- Runtime inputs hash stdout and stderr. Environment inputs hash the selected variable’s value
- `{ fileset, includeIgnored: true }` hashes gitignored or symlinked paths on disk and affects `nx affected` only where it overlaps declared outputs
- Projects owning no tracked file hold no file-map entry and fail hashing if reached through a graph edge
- Cargo tasks hash the digest `resolve` writes for their crate in place of `Cargo.lock` and the root manifest
- Python editable builds hash declared import links and typing markers, and wheel builds hash packaged sources

## [03]-[SELECTION]

- `nx affected -t build check test` selects tasks whose inputs match the changes and runs their scheduled dependencies
- Selection propagates to dependent tasks only through `dependentTasksOutputFiles` inputs, never through plain `dependsOn`
- Aggregate targets a manifest states need the inputs of each tool. A checker with no outputs cannot pass changes through `dependentTasksOutputFiles`
- Runtime and environment values change cache keys. Nx compares package and lockfile changes to find tasks that use the changed external dependencies
- Dependencies moved between installed versions or peer variants select their readers. An importer dropping one selects the readers of that package
- Edits of `nx.json` or an ignore file select every task, and tasks whose key stays the same hit
- `nx show projects --affected --withTarget=<target>` lists affected owners of a target, and `nx affected --explain --verbose` explains selection
- Markdown is outside the default task inputs, and `pack` hashes the README and license files it publishes
- Task cache hits restore declared outputs when the inputs match

## [04]-[EXECUTION]

- Nx runs without its daemon (`useDaemonProcess: false`) on every machine and loads plugins in-process (`NX_ISOLATE_PLUGINS=false`)
- Run `nx sync` to write generated workspace configuration. Local tasks apply their own sync generators before Nx hashes the first task
- `-c <configuration>` applies to each dependency declaring that configuration, and other dependencies run their default
- Nx refuses task cycles and continuous dependencies with `parallelism: false` at either end
- `NX_PARALLEL=50%` of the dev shell gives a run half the host's threads as slots. Nx takes 3 where nothing states them
- Tasks of `weight` w hold `min(p, max(1, ceil(w × p / threads)))` of p slots, 1 without a weight
- Work starts while a slot is free, whatever its weight, and holds back later work until its slots are free again
- `weight` states the threads a tool keeps busy, its CPU time over its wall time. Tools busy on one or two state none
- Batches hold the summed weight of their tasks and run beside other work, one slot where none states a weight. Continuous tasks hold none
- Results of a batch enter the cache on arrival and stay finished when the batch stops
- Plugins use `context.cores` for tools that fill every thread and the configured worker count for smaller pools. No key holds a weight
- Vitest and Playwright targets weigh the workers their matched files can fill, up to the configured count
- Batched Vitest suites share the CPUs, each suite running on as many workers as its weight
- Vitest projects with a browser provider run in a task apart from their Node siblings under one `test`
- Playwright targets set `parallelism: false` where Playwright starts the `webServer` itself, as its address belongs to the whole machine
- SwiftPM locks its scratch directory, and Swift executors lock the DerivedData of each `xcodebuild` run
- `clean` removes outputs of every configuration and patterns a plugin states, tracked files excepted. Other files in shared folders stay
- After `nx clean rasm -c cache` succeeds, `nx reset` clears this checkout's workspace data and daemon state
- Task results, package stores and compiler servers serve every checkout and stay, as Forge maintains them
- Graph and plugin state stay per checkout in the ignored `.nx/workspace-data`
- To isolate a run, set `NX_WORKSPACE_DATA_DIRECTORY="$dir/workspace-data"` and `NX_CACHE_DIRECTORY="$dir/cache"` under one scratch directory

## [05]-[CODE_GENERATION]

`codegen.ts` at a package root default-exports a record of output paths to producers, and `@rasm/nx` derives the whole `codegen` target from it:

```ts
export default {
    dist: { source: { package: 'icu4x', system: 'x86_64-linux' } },
    types: { source: { file: 'schema' }, commands: [['tsc', '--project', 'types']] },
    tables: { sources: { data: { package: 'typography-data' } }, make: ({ data }) => render(data) },
};
```

| [INDEX] | [PRODUCER]             | [WRITES]                                                                         |
| :-----: | :--------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `{ source }`           | Output path inside a tree laid out like the project root                         |
|  [02]   | `{ source, commands }` | Same path after commands ran in a private copy of that tree                      |
|  [03]   | `{ sources, make }`    | Text, bytes or a record of files `make` returns, or files it staged              |

| [INDEX] | [SOURCE]                      | [NAMES]                                                            |
| :-----: | :---------------------------- | :----------------------------------------------------------------- |
|  [01]   | `{ package }`                 | Flake package of the running system                                |
|  [02]   | `{ package, system }`         | Flake package one system builds for every host                     |
|  [03]   | `{ file }`                    | File or folder of the project                                      |
|  [04]   | `{ project, target, output }` | Output of another task, `output` its file name where it writes more |
|  [05]   | `{ project }`                 | Files of another project                                           |

- `make(sources, stage)` returns an Effect. Private folder `stage` stands for the project root, with the packages the project resolves beside it
- Generators name at least one output, or the graph fails
- Outputs name one path each, from the project root or an Nx token (`{workspaceRoot}/.artifacts/<tool>/{projectName}`), and a glob fails the graph
- Tasks publish all outputs together, or none once one fails
- Batches build their flake packages in one evaluation, and each alone once one of them fails
- Keys hold the imports and sources of a generator, and with `commands` the npm packages the project declares
- Keys of flake packages hold every file recipes name by a path literal from `flake.nix`, read without Nix. Recipes name no file through `self`, which no key follows
- Nix decides reuse of the flake package itself
- Packages with an `os` field have a `codegen` target on those systems alone
- Generators import nothing from `@rasm/nx`, as a manifest dependency keys each consumer of the generated package on the plugin SDK
- Plugin modules (`@rasm/nx-pulumi/sdks`) export a function from options to the same record, and `context.codegen` derives their row

## [06]-[REMOTE_CACHE]

- Forge configures the workstation cache with `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` and `NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN`
- GitHub Actions reads its cache server from repository variables
- Vitest, Playwright, Cargo and pytest targets hash platform, and mypy and refurb where their settings state none. Browser runs also hash the font configuration, Playwright’s patched package and, off Linux, the OS release
- Swift targets hash compiler version, SDK build, and platform rather than `swift --version` macOS build strings
- Xcode targets add `xcodebuild -version`, `XCODE_XCCONFIG_FILE`, and only linked SwiftPM package targets

## [07]-[RUN_RECORDS]

`@rasm/nx-workspace` reads the results Nx passes its hook after a run:
- `nx.tasks` counts tasks by target and outcome, `local_kept` naming a hit with outputs already in place
- `nx.run.duration` times runs by outcome
- `nx.task.duration` times each target a run executed, counting overlapping tasks and batch members once. Restored tasks add no time
- `compiler.cache.requests` repeats the counters of the sccache server `RUSTC_WRAPPER` names, after a run that executed tasks
- Each run is one trace, named after the targets asked for, with its command, its checkout, on Linux its CPU seconds, and a span per task. The spans show what ran while a task waited, which Nx's own report gives as a total
- Cacheable tasks that ran state one digest per kind of input (`nx.task.input.project`, `dependencies`, `packages`, `workspace`, `environment`), so two spans of a task show which kind changed its key
- Failed tasks write one log each inside their span. `nx.task.hash` names their output in `terminalOutputs` of the Nx cache on `host.name`
- All three export where `OTEL_EXPORTER_OTLP_ENDPOINT` states a collector, within 500 ms at the end of a run. Metrics are deltas, which `sum_over_time` totals
- `NX_TASK_RECORD` names a file that receives the run's `TaskRecord` by rename. Runs nested in a task write none
