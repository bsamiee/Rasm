# [EXECUTION_PERFORMANCE]

Covers target execution, project scheduling, and task cost in build duration. Findings are deltas between captures taken under one set of conditions.

## [01]-[COMPARABLE_CAPTURES]

Change the input or setting under measurement alone. Hold command, properties, node count, node reuse, restore state, and build server state constant across both captures. Binary logging has its own cost and stays on for both.

Captures build into their own artifacts folder:

```bash
dotnet build <project>.csproj --artifacts-path <dir>/<capture> -bl:<dir>/<capture>.binlog
```

| [INDEX] | [CAPTURE]     | [COMMANDS]                                                            | [MEASURES]                               |
| :-----: | :------------ | :-------------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | Clean build   | Command on an empty `<dir>/<capture>`                                 | Every target and task from empty outputs |
|  [02]   | Changed input | One successful build, one representative edit, the same command again | Work one edit causes                     |
|  [03]   | No change     | One successful build, then the same command                           | Targets that run with nothing changed    |
|  [04]   | Build only    | `dotnet restore` into `<dir>/<capture>`, then add `--no-restore`      | Execution without restore                |

- `dotnet build-server shutdown` stops the MSBuild and compiler servers before a capture, `--disable-build-servers` keeps them out of one capture
- Record server and node state with the capture, a warm server and reused nodes remove process startup from measured duration
- `diff` of both captures' `-getProperty` and `-getItem:PackageReference` output shows property and package drift

## [02]-[DIAGNOSIS]

```bash
dotnet msbuild <dir>/<capture>.binlog -v:q -tl:off -clp:PerformanceSummary
```

1. Read the project, target, and task totals, which sum elapsed time by name across the build
2. Follow the longest chain of project references, as its projects set the minimum build time
3. Read start and end times of a slow target's tasks in the diagnostic replay
4. Read the task's `Task Parameter:` lines when its input explains the cost

## [03]-[CRITICAL_PATH_AND_NODES]

Critical path is the duration-weighted chain of project dependencies setting minimum build time, off-path work delays it through contention for nodes and disks.

- `dotnet build` passes `-maxcpucount`, and `on node <n>` in the diagnostic replay names the node of each project
- Each node builds one project at a time, targets inside a project run one after another
- `ResolveProjectReferences` and `_GetProjectReferenceTargetFrameworkProperties` span referenced builds, exclusive duration is the project's own cost
- `-ds` on a live build prints project scheduling per node

## [04]-[PROJECT_GRAPH]

`ProjectReference` items are ordering edges and output dependencies.

- Remove the reference when the consumer needs neither the output nor the ordering edge
- Set `ReferenceOutputAssembly="false"` when the build needs the ordering edge and the compiler does not consume the output
- Replace a project reference with a package when the dependency is a prebuilt artifact
- Reduce the graph with a solution filter

## [05]-[STATIC_GRAPH]

`-graph` builds the project graph from declared references before execution and schedules referenced projects before their consumers. `-isolate` enforces the graph.

```bash
dotnet restore <project>.csproj --artifacts-path <dir>/artifacts
dotnet build <project>.csproj --no-restore -graph -isolate --artifacts-path <dir>/artifacts
```

- Run restore separately to measure graph build execution with `--no-restore`
- `<MSBuild Projects="...">` calls add no graph edge, `ProjectReference` or a `ProjectReferenceTargets` entry declares it
- `MSB4252` names a missing build result with the called project's targets and global properties
- `MSB4254` names a called project missing from `ProjectReference`
- `GraphIsolationExemptReference` with the full path of a project exempts one reference from the isolation check
- Both switches are experimental, for measurement and for finding edges

## [06]-[MSBUILD_TASK_PARALLELISM]

`<MSBuild>` submits the whole project list to the engine at once when one call receives the list and `BuildInParallel` is `true`, and builds each project alone in turn when it is `false`.

```xml
<MSBuild Projects="@(IndependentProjects)" Targets="Build" BuildInParallel="true" />
```

- `<MSBuild>` batched with `%(IndependentProjects.Identity)` makes one call per project, each call finishes before the next starts
- Task parameter `BuildInParallel` defaults to `false` and `$(BuildInParallel)` to `true`, so a call omitting `$(BuildInParallel)` runs serially

## [07]-[MULTITHREADED_MODE]

`-mt` (`-multithreaded`) builds projects on threads inside one MSBuild process in place of worker node processes, `-maxCpuCount` sets the thread count:
- Tasks carrying `[MSBuildMultiThreadableTask]` run in the entry process, every other task in a sidecar TaskHost process
- `IMultiThreadableTask` hands a task its `TaskEnvironment` in place of process-wide environment, working directory, and relative path reads
- Builds under `-check` set `-mt:false`, as BuildCheck state is unlocked between project threads
- Captures with and without `-mt` differ in process startup and TaskHost round trips, the task totals show the TaskHost cost

## [08]-[RESOLVE_ASSEMBLY_REFERENCE]

When the task totals show `ResolveAssemblyReference` cost, read its `Assemblies` and `SearchPaths` parameters in the slow project, then apply the project graph rules before a reference changes. The task runs in incremental builds, targeting packs and installed assemblies can change between builds.

## [09]-[COMPILER_AND_ANALYZERS]

`Csc` includes analyzer and source generator work. SDK builds send every compilation to the compiler server, and `UseSharedCompilation=false` runs `csc` as a process per project. `CompilerServer:` messages under the `Csc` task record `server processed compilation` or `using command line tool by design`.

```bash
dotnet build <project>.csproj --artifacts-path <dir>/artifacts -p:ReportAnalyzer=true -bl:<dir>/analyzers.binlog
```

- `Total analyzer execution time` in a `detailed` replay opens a table of time per analyzer assembly and rule for each `Csc`
- Analyzers run concurrently, the reported analyzer time can exceed the `Csc` duration
- `GlobalPackageReference` in `Directory.Packages.props` gives every project the analyzer, an outlier there costs every compilation
- Change analyzer coverage when the evidence and the quality policy permit it

## [10]-[COPY_TASKS]

When the task totals show `Copy` cost, read `SourceFiles`, `DestinationFiles`, and `DestinationFolder` of the slow target's `Copy`:
- Combine independent files in one `Copy` task
- Set `SkipUnchangedFiles="true"` when a size and timestamp comparison is valid for the files
- Remove a copy when nothing downstream reads the destination file

## [11]-[RESTORE]

`Restore` in the target totals states restore's share of the build. Build-only captures separate restore from execution without reducing combined duration.
