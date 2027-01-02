# [NX]

Workspace configuration and operations for Nx plugins.

## [01]-[PLUGINS]

- Register a workspace plugin in `.config/nx.json`, with a `createNodes` glob matching project markers
- Inferred targets read the tool’s own configuration
- `@rasm/nx/plugin` assembles inferred targets. `@rasm/nx/workspace` provides paths and file operations for executors
- Rows stating `merge: true` keep their own executor, inputs, weight and prerequisites under a target of their own, which the operation's target runs
- Operation targets are uncached `nx:noop` joins. `nx check <project>` runs each changed row once
- `variant` separates rows of one tool on different systems or programs
- `@rasm/nx:run` rows holding one plain command become `nx:run-commands`, which Nx runs in its own process with no module of ours in the key
- Rows stating `platforms` keep `@rasm/nx:run`, as one executor runs or ends them on every system
- Set `merge` where another tool can contribute, as a second executor under one name replaces the first. Other rows are the operation itself
- Tasks reading another task's files depend on the row writing them, as a join writes nothing
- Vite builds wait for `implicitDependencies` and for packages whose `exports` name files neither the checkout nor `codegen` holds
- Suites, benchmarks and rows with `channels` use `@rasm/nx/launch` for a private home, channels and seed. The host's `OTEL_*` stays outside
- Run `hk check` once to repair and format edited files. Nx runs compilers and project checkers
- TypeScript batches compile projects in dependency order. A consumer reads the declarations its dependencies emit
- Consumers reading the outputs of a dependency in their batch run with it and take their hash once it ends
- Such consumers wait and look up first where outputs on disk give a cached key, or are absent while other batch members hit
- Tests take their seed from the task hash or an explicit `--seed`. The `explore` target draws and prints a fresh seed
- Editor suggestions require the TypeScript language service
- Nx resolves workspace-plugin executors from source outside `node_modules`, so `executors.json` keeps published `./dist` paths with no setup build
- Nx's `package-json` plugin adds `@nx/js:release-publish` to non-private manifests, and a row naming another executor replaces the inferred target
- Projects carry the tags Nx infers from a manifest (`npm:*`) and those `release` in `.config/nx.json` selects by (`release`)
- OS, technology, host, and engine facts live in project `metadata` (`platforms`, `technologies`, `host`, `engines`)
- Rows only some systems can run state them in `platforms`, and every system keeps them in its graph
- Other systems keep these rows uncached, and their executor ends each without running it
- `test`, `test-host` and their `explore` and qualified targets keep their file inputs and `^default` so `nx affected` selects changed suites and lists those awaiting another system under `not run:`. Other kept rows have no inputs
- Kept rows depend on upstream rows alone (`^` entries), as an ended row needs no producer in its own project or a named one
- Plugins state one row per system where a system changes its content, and rows of one name join into one target on every system
- Rows the running system takes give that target its options, and each configuration of the other rows stays with its own systems
- Rows state the systems of a configuration only some run in `configurations`, written to `metadata.configurations.<name>.platforms`
- Tasks naming such a configuration elsewhere end as kept rows do, in place of Nx's fall back to the default configuration
- Release rows whose systems each make a part name those systems in `systems`, written to `metadata.systems` of `attach`. [Release](Workflows.md#02-release) gives each a job
- Release projects list projects whose output they pack in `packs` of `versionActionsOptions`, so a change there releases them too
- `NxWorkspace.system` reads any spelling of a platform (`darwin-arm64`, `macos-arm64`, a wheel tag) as its Nix system
- Runs fail only where every row a command names is one no system of that run takes, and each run lists rows it did not run
- `unchecked:` lists requested rows awaiting results from other systems. A final `unchecked:` identifies rows that still have no result
- `local: true` lets the executor return a command to a caller on the same platform, as `context.install` rows do
- `local: 'target'` hands the whole target back, including when both systems run Linux. Pulumi uses it for local stacks
- Sandbox runs read their caller's system from `CALLER_PLATFORM` and hand rows only that system can run back to it as their original call
- `REMOTE_PLATFORMS` names systems the caller reaches with `run-on`, which takes rows of such a system that a call names by project and target
- Named projects with one target set and configuration on a remote system run as one `run-on <system> nx run-many -t <targets> -p <projects>`
- That call takes the arguments of the original one
- Each of those calls runs, and the whole one ends with the status of a call that failed
- Other rows of such a system are listed with the command that runs them, dependencies of a named target included
- Calls whose own targets ran keep their status where the other machine gave no result, and take the status of a row that failed there
- `@rasm/nx/workspace` drops `NAVGAN_ROUTE` so non-interactive child processes stay with Nx
- Use [Compute](Compute.md#021-linked_programs) for where the top-level call runs
- `install` of `@rasm/nx/delivery/install` hands a build output it places outside the checkout to a caller of the sandbox's own system
- Executors of `local` rows pass `host` their effect on this machine and the command line a sandbox hands a caller of its own system
- Handed-back commands run at the caller's checkout root, with each checkout path they name written under that root
- Handed-back `run-many` and `affected` calls select the projects of those rows and each dependent that ran, by one `--exclude` list
- That list names excluded projects or negates selected ones, the shorter form, and takes the place of the caller's own
- Build outputs a handed-back command names are fetched first, as Git ignores them on the caller
- `@rasm/nx:run` hands the commands of a `local` row back as they are, each in its `cwd` with its `env`
- Projects take the tag `release` where every release row of theirs runs, so `nx release` versions what the running system delivers
- `attach` stays beside release rows other systems run, as a row the executor ends
- Projects made of parts state a list under `clean`, one contribution per part with its own `cwd`, and the plugin joins them into one target
- Publish rows state the variables they read in `credentials`
- Publish rows wait on the publishing of their dependencies
- Track what a plugin reads while inferring targets, tools it looked for in vain included
- Use glob listings when the target depends on which paths exist
- `Plugin` tracks each matched file, the matches and manifests beside it, and whether its folder is a workspace project
- Name other folders an entry depends on in `folders`, and `Plugin` tracks their manifests and whether each is a workspace project
- Deleting a project marker can affect every task. Keep plugin globs scoped to the markers they read
- `@rasm/nx-dotnet` reads paths, configurations, and project kinds from MSBuild evaluation, and settings every build needs stay in MSBuild files
- .NET builds use SDK scheduling
- `@rasm/nx-cpp` reads projects, targets and edges from CMake list files and presets. Its tasks configure the preset they need
- A `<project>_pictures` target gives the project `metadata.pictures`. [Release](Workflows.md#02-release) finds these projects in the build and pack dependencies of each delivery and the packages it carries
- For a CMake project with `target_metal_archive`, `nx capture <project>` on a Mac writes the pipeline script beside its CMake list. Commit the script with the shaders it describes
- `nx archive <project> -c release` compiles that script for every GPU. Mac releases of CPack packages, wheels, Blender extensions, NuGet packages and Yak plug-ins request the archive through `-c release`. An ordinary build, suite or install skips the step
- Plugin `include` and `exclude` rows in `.config/nx.json` filter graph creation, and root `.gitignore` filters `nx affected`
- `targetDefaults` rows accept `filter.projects` (`tag:release`) and merge into inferred targets without creating missing ones
- Configuration options merge over target defaults, and outputs vary per configuration only through `{options.<name>}`
- Add custom runners to `dependsOn` for `test` or `bench` while preserving inferred dependencies with `"..."`
- Nx skips dependencies whose targets are absent
- Run `nx conformance:check` for graph rules and `nx test @rasm/test-ast-grep` for the samples of ast-grep rules
- Conformance rule `boundaries` limits the projects of each `layers` folder to dependencies in the folders its row lists
- `boundaries` exempts compiler plug-ins a build loads, and otherwise refuses a library that depends on a product
- Conformance rule `package-exports` reports `exports` rows naming a file nobody has or writes

## [02]-[HASHING]

- Plugins retain one inference per workspace, options and host settings, each entry with the files and environment it read
- `context.answers` stores one program answer per file, stamped by the inputs `tracks` states for it, under a `key` naming that program
- Plugins of one graph naming one store share its answers, and a program runs for files without a current answer alone
- Edits to a plugin infer its projects again and keep those answers
- Use `{projectRoot}` for the project’s files and `{workspaceRoot}` for files elsewhere in the checkout
- Use JSON field inputs for commands that read specific manifest fields
- Nx hashes the root ignore files and `nx.json` in every task. Each edit changes every key. Keep runtime settings in their own files
- Root `.gitignore` reserves output directories. TypeScript packages share the `generated/` convention for generated sources
- Generators own their output tree. Keep it separate from compiler output and declare it once, beside its inputs
- Root `nx.json` holds only `extends`. Read the resolved settings with Nx. A root property replaces its entire section in `.config/nx.json`
- Nx patch selects all requested tasks when `.config/nx.json` changes, and tasks with unchanged inputs reuse their cached results
- Declare settings read at execution time as JSON field inputs
- Targets with a launch policy hash `pluginsConfig` of that file, which `@rasm/nx/launch` reads for host channels
- Nx hashes the root `tsconfig.json` into every task of every language, which holds references alone
- Use `^` or `{ input, projects }` when the task reads a dependency or an explicit group of projects
- Declare external dependencies and hash tool identities such as compiler versions or SDK builds
- Patched TypeScript tools hash provider and tool release on every system, and file bytes where an installed file differs from its provider's copy
- New linters alone leave the compiler key intact
- `Plugin` adds modules and packages an executor loads to its inputs. Manifest targets take them through `"..."` among their inputs
- Declared `externalDependencies` add to what an executor loads, and an empty list states that a command reads no package
- Only targets with a launch policy load and hash that module, so an edit to it reruns suites and leaves builds, packs and checks cached
- Nx applies an exclusion to every fileset of its scope and merges the joins of each plugin, so a row states its own exclusions and a join drops them
- Executor import closures skip declaration files, `import type` and `export type`. Inline type specifiers such as `import { type A } from './a.ts'` still load the module for its side effects
- Generators depend on `^codegen` by default. Pulumi generates SDKs from provider specifications independently of the program's dependencies
- Runtime inputs hash stdout and stderr. Environment inputs hash the selected variable’s value
- `{ fileset, includeIgnored: true }` hashes tracked, gitignored and symlinked paths on disk
- `nx affected` selects tasks of such filesets by changes to tracked paths
- Projects owning no tracked file hold no file-map entry and fail hashing if reached through a graph edge
- Cargo tasks hash the digest `resolve` writes for their crate in place of `Cargo.lock` and the root manifest
- Python editable builds hash declared import links and typing markers, and wheel builds hash packaged sources

## [03]-[SELECTION]

- `nx affected -t build check test` selects tasks whose inputs match the changes and runs their scheduled dependencies
- `nx run-many -t <targets> -p <projects>` selects each listed target a listed project declares, under one configuration and one set of arguments
- Named projects without a listed target get a warning there, and the call can exit 0 with nothing run
- `nx <target> <project>` fails in that case and lists the targets the project has, so run a single suite in that form
- Selection propagates to dependent tasks only through `dependentTasksOutputFiles` inputs, never through plain `dependsOn`
- Aggregate targets a manifest states need the inputs of each tool. A checker with no outputs cannot pass changes through `dependentTasksOutputFiles`
- Runtime and environment values change cache keys. Nx compares package and lockfile changes to find tasks that use the changed external dependencies
- `pnpm-lock.yaml` alone decides what an edited override moved
- Dependencies moved between installed versions or peer variants select their readers
- Dependencies one project adds or drops select tasks by the edit of its `package.json`
- Edits of `nx.json`, the file it extends or an ignore file select every task, and tasks whose key stays the same hit
- `nx show projects --affected --withTarget=<target>` lists affected owners of a target, and `nx affected --explain --verbose` explains selection
- Shared Metal headers can reach shaders in several projects
- `nx run-many -t check--metal -- <path>` considers each selected project and reports every matching compilation context on its owning task
- `check--metal` of `rasm` follows the compiler's header extensions under `libs/cpp`, `tests/libs/cpp`, `tests/support/cpp` and beside other native shaders. The plugin's `includes` supply search paths. Its `headerRoots` add inputs without changing header resolution
- `check--metal` analyzes the shaders of a Swift target under the `.config/metal.cfg` of its package, or the one beside `MetalShaderPlugin` where its package holds none
- Markdown is outside the default task inputs
- `pack` hashes the README and license files it publishes, and Claude Code plugins hash all of theirs, as skills are Markdown
- Task cache hits restore declared outputs when the inputs match
- CMake build outputs belong to the member's preset output directories
- Runtime shader libraries and listings stay with the build of the member generating them, which consumers reach through a build dependency

## [04]-[EXECUTION]

- On Ogden, start portable tasks and mixed-platform requests with the checkout's linked `nx` command
- Named projects can hand work to Darwin as [Compute](Compute.md) describes
- Nx supplies the initiating tasks after sharding and sync, and only projects named explicitly trigger remote work
- Excluded projects appearing as a dependency stay a dependency
- For `nx affected` and wildcard selections, use `not run:` to identify outstanding Darwin targets
- One coordinator runs project commands on the combined edits and sends each diagnostic to the owner of the source file
- Group compatible targets with their original arguments in one `nx run-many` graph so Nx schedules shared prerequisites once
- Keep successful results for unchanged inputs. After a fix, run the affected targets and any consumers the failure blocked
- For a shader error, use `nx check--metal rasm -- <shader>` to isolate the failing unit before rebuilding the host
- Run Darwin consumers that share outputs in dependency order in one `run-on darwin` shell. Separate calls can rebuild the same inputs
- Off Darwin, [surface baking](../tests/libs/python/blender/imaging/textures/test_surface_baking.py) cases skip. On it they need the library on disk
- Off Darwin, [Metal baking](../tests/libs/python/blender/imaging/textures/test_metal_baking.py) cases skip
- Until pytest hashes the outputs of the library, keep its build cached and run both suites uncached in one Darwin shell
- Baking command: `run-on darwin sh -c 'nx build rasm-materials -c xcode && nx test rasm-textures-tests --skip-nx-cache -- -rs'`
- Nx runs without its daemon (`useDaemonProcess: false`) on every machine and loads plugins in-process (`NX_ISOLATE_PLUGINS=false`)
- Run `nx sync` to write generated workspace configuration. Local tasks apply their own sync generators before Nx hashes the first task
- `-c <configuration>` applies to each dependency declaring that configuration, and other dependencies run their default
- `dependsOn` entries naming a `configuration` run their dependency under it, whatever the command names
- `nx run-many` and `nx affected` take `--shard=<index>/<count>`, keeping one part of their tasks by task ID order, with dependencies
- Tasks of such a part run whole under their usual key, so a part's results serve a run without `--shard`
- `nx <target> <project> --shard=<index>/<count>` hands that word to the task's executor, and `@rasm/nx/executor` keeps it from each tool
- Batch executors state which tasks split through their runner: Vitest by `--shard`, Cargo commands stating `partition` by nextest `--partition`
- Tasks of other executors run whole on one shard their task ID selects, and end on every other shard as kept rows do
- Parts of a suite holding no test pass, and Nx keys such a task by its `shard` option, so no part's result stands for a whole suite
- Nx refuses task cycles and continuous dependencies with `parallelism: false` at either end
- The dev shell defaults `NX_PARALLEL` to the processor count available to the current process, as reported by `nproc`
- Tasks hold as many slots as their `weight`, 1 without one, and start while any slot is free
- `weight` estimates busy threads from CPU time divided by elapsed time. Single-threaded tools use the default
- Batches hold the slots of members whose dependencies ended, so slots return as members finish. Continuous tasks hold none
- Batches cache each member when it ends, so a crash or an interrupt keeps what finished. Dependents outside the batch start once it ends
- Plugins use `context.cores` for tools that fill every thread and the configured worker count for smaller pools. No key holds a weight
- Vitest and Playwright targets weigh the workers their matched files can fill, up to the configured count
- Plugin and executor contexts hold `parallel`, the count of processes or workers their code starts at once
- Nx interprets counts and percentages in `NX_PARALLEL` for both the scheduler and plugin workers. `--parallel` changes one run's scheduler slots
- Without `--parallel`, CMake uses the caller's `CMAKE_BUILD_PARALLEL_LEVEL`, then the build preset's `jobs`, then Ninja's default
- Material previews use `CMAKE_BUILD_PARALLEL_LEVEL` to set the processor share for each bake. Without a limit they use the scheduler’s shared pace
- Nx weighs CMake builds by the job count or `context.cores`, whichever is smaller. A smaller compile pool lowers the weight
- Batched Vitest suites share `parallel` workers, each suite running on as many as its weight
- Batch executors return the text of a task in `terminalOutput`, which Nx prints and caches, and write to the console text belonging to no task alone
- Vitest projects with a browser provider run in a task apart from their Node siblings under one `test`
- Playwright targets set `parallelism: false` where Playwright starts the `webServer` itself, as its address belongs to the whole machine
- Playwright targets use Chromium’s headless shell for ordinary pages. `-c headed` opens a browser on the display
- SwiftPM locks its scratch directory, and Swift executors lock the DerivedData of each `xcodebuild` run
- Tasks waiting 5 seconds for a file lock another task holds print its path once
- `--verbose` lists the fibers of a task once none of them moved for 5 seconds, each with its `Effect.fn` name and what it waits on
- Commands of a cancelled task end at `SIGTERM` in their own time, until Nx kills the task's process tree after `NX_PROCESS_KILL_GRACE_PERIOD`
- Tool caches go in the folder `cacheDirectory` names in `pluginsConfig["@rasm/nx"]`, then in `CACHE_DIR`, then in `.cache`
- `clean` removes outputs of every configuration and patterns a plugin states, tracked files excepted. Other files in shared folders stay
- After `nx clean rasm -c cache` succeeds, `nx reset` clears this checkout's workspace data and daemon state
- Task results, package stores and compiler servers serve every checkout and stay, as Forge maintains them
- Graph and plugin state stay per checkout in the ignored `.nx/workspace-data`
- To isolate a run, set `NX_WORKSPACE_DATA_DIRECTORY="$dir/workspace-data"` and `NX_CACHE_DIRECTORY="$dir/cache"` under one scratch directory

## [05]-[CODE_GENERATION]

`@rasm/nx-typescript` gives Oxlint a `typegen` target with the same source files and generator dependencies as the project's lint task. Nx selects those projects by file and runs each required `codegen` once, including generators in other packages. Compilation stays with the build and check targets.

`codegen.ts` at a package root default-exports a record of output paths to producers, and `@rasm/nx` derives the whole `codegen` target from it:

```ts
export default {
    dist: { source: { package: 'icu4x', inputs: ['rustWasm', '{projectRoot}/rewrites.yml'], system: 'x86_64-linux' } },
    types: { source: { file: 'schema' }, commands: [['tsc', '--project', 'types']] },
    tables: { sources: { data: { package: 'typesetting-data', inputs: ['flake'], system: 'x86_64-linux' } }, make: ({ data }) => render(data) },
};
```

| [INDEX] | [PRODUCER]             | [WRITES]                                                            |
| :-----: | :--------------------- | :------------------------------------------------------------------ |
|  [01]   | `{ source }`           | Output path inside a tree laid out like the project root            |
|  [02]   | `{ source, commands }` | Same path after commands ran in a private copy of that tree         |
|  [03]   | `{ sources, make }`    | Text, bytes or a record of files `make` returns, or files it staged |

| [INDEX] | [SOURCE]                      | [NAMES]                                                             |
| :-----: | :---------------------------- | :------------------------------------------------------------------ |
|  [01]   | `{ package, inputs }`         | Flake package of the running system                                 |
|  [02]   | `{ package, inputs, system }` | Flake package one system builds for every host                      |
|  [03]   | `{ file }`                    | File or folder of the project                                       |
|  [04]   | `{ project, target, output }` | Output of another task, `output` its file name where it writes more |
|  [05]   | `{ project }`                 | Files of another project                                            |

- `make(sources, stage)` returns an Effect. Private folder `stage` stands for the project root, with the packages the project resolves beside it
- Generators name at least one output, or the graph fails
- Outputs name one path each, from the project root or an Nx token (`{workspaceRoot}/.artifacts/<tool>/{projectName}`), and a glob fails the graph
- Tasks publish all outputs together, or none once one fails
- Batches build their flake packages in one evaluation, and each alone once one of them fails
- Keys hold the imports and sources of a generator, and with `commands` the npm packages the project declares
- Each flake package names its Nx inputs. The graph needs no Nix installation
- `flake` covers the root flake, package recipes and lock entries outside the development shell. `rustWasm` adds the Rust toolchain
- Add patches and data beside the named input in `codegen.ts` so editing one recipe leaves other packages cached
- Nix decides reuse of the flake package itself
- Packages with an `os` field run `codegen` on those systems alone, and the row states them everywhere else
- Generators import nothing from `@rasm/nx`, as a manifest dependency keys each consumer of the generated package on the plugin SDK
- Plugin modules (`@rasm/nx-pulumi/sdks`) export a function from options to the same record, and `context.codegen` derives their row

## [06]-[REMOTE_CACHE]

- Forge configures the workstation cache with `NX_SELF_HOSTED_REMOTE_CACHE_SERVER` and `NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN`
- GitHub Actions reads its cache server from repository variables
- Every machine can read debug and release results. Nx uploads results only when the machine supplies the cache token
- Runs outside CI end once results are in the local cache. A process they start uploads the results beside and after them, pinned against eviction
- Each upload is tried once. Outside CI the first failure ends the run's uploads, and the next run that writes results reports it
- CI jobs wait for their uploads, as a runner stops every process its job leaves behind
- Nx packs an upload with gzip on one thread, so a build costs its size in CPU
- Vitest, Playwright, Cargo and pytest hash the platform. Mypy and refurb hash it when their settings omit it
- Browser keys include font configuration, patched Playwright and the OS release outside Linux
- Swift targets hash compiler version, SDK build, and platform rather than `swift --version` macOS build strings
- Xcode targets add `xcodebuild -version`, `XCODE_XCCONFIG_FILE`, and only linked SwiftPM package targets

## [07]-[RUN_RECORDS]

`@rasm/nx-workspace` reads the results Nx passes its hook after a run:
- `nx.tasks` counts tasks by outcome, `local_kept` naming a hit with outputs already in place
- `compiler.cache.requests` repeats counters of `RUSTC_WRAPPER` sccache after runs executing compiled targets or starting `SCCACHE_SERVER_UDS`
- Outcomes `timeout`, `read_error` and `write_error` of `compiler.cache.requests` sit beside `miss`, which counts a timeout too
- `compiler.cache.level.requests` repeats sccache hits, misses and writes at each cache level, hits at Derby's level being restored results
- `clang-tidy-cache --print-stats` states hits and misses per level after runs touching lint targets or `CTCACHE_DIR`. `compiler.cache.tool` names it
- Each run records its targets, command, checkout, process CPU time and a span per task. Spans supply run and task durations and explain waits
- Task spans separate `nx.task.input` digests by project, dependencies, packages, workspace and environment to show why keys changed
- Failed tasks write one log each inside their span. `nx.task.hash` names their output in `terminalOutputs` of the Nx cache on `host.name`
- Traces, metrics and logs go to `OTEL_EXPORTER_OTLP_ENDPOINT` within `OTEL_EXPORTER_OTLP_TIMEOUT` of run end, 500 ms when unset
- `sum_over_time` totals the metric deltas. Both sccache metrics are running totals of one server, read by their growth
- `process.creation.time` on both sccache metrics holds the time `SCCACHE_SERVER_UDS` was bound, so each server restart starts a series at zero
