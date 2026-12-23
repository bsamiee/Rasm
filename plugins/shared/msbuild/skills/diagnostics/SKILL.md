---
name: diagnostics
description: "Use when diagnosing a .NET build that fails, runs slow, or repeats work, covering binary logs, evaluated values, and BuildCheck"
argument-hint: "[binlog or request]"
---

# [MSBUILD_DIAGNOSTICS]

Builds are diagnosed through the SDK's own reads: a binary log replayed as text, evaluated values as JSON, and BuildCheck reports.

[REFERENCES]:
- [01]-[EXECUTION_PERFORMANCE](references/execution-performance.md): Scheduling and task cost measured as a delta between comparable captures
- [02]-[EVALUATION_AND_INCREMENTALITY](references/evaluation-and-incrementality.md): Evaluation cost, repeat evaluations, and no-change build work

## [01]-[CAPTURE]

`dotnet build <project> -bl:<dir>/<purpose>.binlog` records every message of one run in one file:
- Caching task runners restore a stored result with no MSBuild run and no log, their cache bypass runs MSBuild
- `--artifacts-path <dir>/artifacts` builds into an empty folder, `-t:Rebuild` rebuilds the project and every reference
- MSBuild replaces `{}` in a `-bl` path with a UTC date, time, process id, and random string
- `-f` and `-p:TargetFramework=` run restore as a separate invocation, which overwrites a fixed log name
- `-bl` alone writes `msbuild.binlog` in the current directory, and a value without the `.binlog` extension fails `MSB1029` before the build
- `-bl:LogFile=<path>.binlog;ProjectImports=ZipFile` puts each imported file, as the build read it, in `<path>.ProjectImports.zip`
- Failed builds keep the log. Delete `<dir>` once the cause is fixed
- `--no-restore` needs an assets file, `NETSDK1004` without one

`MSBuildDebugEngine=1` with `MSBUILDDEBUGPATH=<dir>` records a build a tool starts without `-bl`:
- Every MSBuild process writes a log under `<dir>/.MSBuild_Logs/`, the central node's named `CentralNode_*`
- `--disable-build-servers` gives the new process both variables, whose names are case-sensitive on macOS and Linux

## [02]-[REPLAY]

`dotnet msbuild <log>.binlog` sends each recorded message through the loggers its switches name, with no build. One replay writes the text every later question searches:

```bash
dotnet msbuild <log>.binlog -v:q -tl:off -clp:Summary
dotnet msbuild <log>.binlog -noConLog '-flp:LogFile=<log>.txt;Verbosity=diagnostic'
```

| [INDEX] | [SWITCH]                                   | [PRINTS]                                                       |
| :-----: | :----------------------------------------- | :------------------------------------------------------------- |
|  [01]   | `-v:q -tl:off -clp:Summary`                | Errors and warnings with file and line, then their counts      |
|  [02]   | `-v:q -tl:off -clp:PerformanceSummary`     | Time and calls per evaluation, project, target, and task       |
|  [03]   | `-tl:on -v:m`                              | Terminal logger: one line per project with its own diagnostics |
|  [04]   | `-flp1:LogFile=<file>;ErrorsOnly`          | Errors alone, `WarningsOnly` for warnings, up to `-flp9`       |
|  [05]   | `-flp:LogFile=<file>;Verbosity=diagnostic` | Every property, item, target reason, and task parameter        |

Replayed runs exit 0 whatever the recorded result, and the summary line states it. Search the diagnostic text by the form each fact takes:

| [INDEX] | [QUESTION]                              | [PATTERN]                                                       |
| :-----: | :-------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Why a target ran or skipped             | `(Skipping\|Building) target "<name>"` and the lines under it   |
|  [02]   | Who set a property, over what value     | `Property reassignment: \$\(<name>\)`                           |
|  [03]   | Which file imports another, or why not  | `Importing project "[^"]*<file>`, `<file>" was not imported by` |
|  [04]   | What a task received                    | `Task "<name>"`, then `Task Parameter:` under the same `TaskId` |
|  [05]   | Which instances of a project exist      | `is building "[^"]*<project>" \(`, one `(id)` per instance      |
|  [06]   | Which global properties split instances | `Global Properties:` under the `MSBuild` task that builds them  |
|  [07]   | Why a hook never ran                    | `does not exist in the project, and will be ignored`            |
|  [08]   | Which program ran with which arguments  | `Task "Exec"`, `Task "Csc"`, then the command line below        |

- Events open with their time and project instance (`2:6>`), and their messages follow indented

## [03]-[EVALUATED_VALUES]

Queries evaluate one project or `.props` file and build nothing unless `-t` names a target:

| [INDEX] | [SWITCH]                       | [EFFECT]                                                     |
| :-----: | :----------------------------- | :----------------------------------------------------------- |
|  [01]   | `-getProperty:A,B -getItem:C`  | Values and items with metadata as JSON, one property as text |
|  [02]   | `-t:X -getTargetResult:X`      | Runs `X` and prints its result and returned items            |
|  [03]   | `-getResultOutputFile:<file>`  | Writes the JSON to `<file>`                                  |
|  [04]   | `-pp:<file>.xml`               | Every import expanded in place between file boundaries       |
|  [05]   | `-p:Name=Value`                | Global property for restore and build passes                 |
|  [06]   | `-restoreProperty:Name=Value`  | Restore-pass global property in place of every `-p:` value   |
|  [07]   | `-profileEvaluation:<file>.md` | Evaluation time per element as a table, a build beside it    |

- `DefiningProjectFullPath` in `-getItem` metadata names the file that added the item
- Values of an artifacts layout need `-p:ArtifactsPath=<dir>`, as `dotnet msbuild` takes no `--artifacts-path`
- Solution paths fail `MSB1063`, and `Directory.Build.props` evaluates the root values without a project

## [04]-[FAILED_BUILD_TRIAGE]

Failed restores stop every project, and failed references block their dependents. Read the replay's summary, fix the first error, then capture again. Each class starts at its own evidence:
- `MSB3073` -> the reason is a plain message under the task, which no error list holds, so read the lines above it in the diagnostic text
- `MSB4019` import not found -> import path in `-pp`, and the property that builds it in `-getProperty`
- `MSB4057` target does not exist -> `Target "` lines of that project
- `MSB4092` or `MSB4113` condition -> condition form at the file and line named
- `MSB4252` under `-isolate` -> requested targets and global properties against the graph
- `MSB4254` under `-isolate` -> missing `ProjectReference` the message names
- `MSB3026` copy retry or file lock -> `-check`, then shared output paths
- `NU1*` restore -> `dotnet nuget why <project> <package>`, then the version graph
- `NETSDK1005` no target for framework -> global properties of each instance, then duplicate evaluations
- Other `NETSDK*` -> reassignments of the property it names
- `MSB3277` assembly version conflict -> messages of `ResolveAssemblyReference` above it, then `dotnet nuget why` on both chains
- Projects writing one file, or one target run twice -> `-check`, then shared output paths
- Failed summary with no error -> `-- FAILED` lines of the diagnostic text name the target
- Native asset missing at run time -> `-t:ResolvePackageAssets -getItem:NativeCopyLocalItems`
- One analyzer dominates the build -> `-p:ReportAnalyzer=true`, then `Total analyzer execution time` in a `detailed` replay
- Slow build -> `-clp:PerformanceSummary`, then `references/execution-performance.md`

Native assets a package holds under `build/` alone reach direct consumers through the package `.targets`, transitive consumers receive none.

## [05]-[BUILDCHECK]

`-check` runs every inbox check and reports each finding as a build diagnostic with a `BC` code. Checks belong to MSBuild. A build target, `dotnet msbuild`, and a replay run one set. `-check` has no property form, so the build argv of the invoking tool (task runner executor, pipeline step) carries it beside `-mt:false`: checks keep unlocked state per process, and project threads of one process corrupt it, with exit code 0 in some runs.

| [INDEX] | [CODE]   | [REPORTS]                                                            | [DEFAULT]           |
| :-----: | :------- | :------------------------------------------------------------------- | :------------------ |
|  [01]   | `BC0101` | Projects sharing one `OutputPath` or `IntermediateOutputPath`        | Warning             |
|  [02]   | `BC0102` | Tasks writing one file, across projects or instances                 | Warning             |
|  [03]   | `BC0103` | Property values read from an environment variable                    | Suggestion, project |
|  [04]   | `BC0104` | `Reference` to a project output in place of `ProjectReference`       | Warning             |
|  [05]   | `BC0105` | `EmbeddedResource` without `Culture` or `WithCulture=false` metadata | Warning             |
|  [06]   | `BC0106` | `CopyToOutputDirectory="Always"` on an item                          | Warning             |
|  [07]   | `BC0107` | `TargetFramework` and `TargetFrameworks` both set                    | Warning             |
|  [08]   | `BC0108` | `TargetFramework` or `TargetFrameworks` in a project without the SDK | Warning             |
|  [09]   | `BC0201` | Property reads no declaration precedes                               | Warning, project    |
|  [10]   | `BC0202` | Property reads before the declaration that follows them              | Warning, project    |
|  [11]   | `BC0203` | Properties declared in the project and never read                    | None, project       |
|  [12]   | `BC0301` | Project under the Downloads folder or another untrusted directory    | Error, project      |
|  [13]   | `BC0302` | `Exec` that runs `dotnet`, `msbuild`, or `nuget` to build a project  | Warning             |
|  [14]   | `BC0303` | `WriteLinesToFile` without an explicit `Overwrite`                   | None                |

- `BC0201` and `BC0202` skip self-references and emptiness checks, report `Condition` reads at every `AllowUninitializedPropertiesInConditions` value
- `BC0201`, `BC0202`, and `BC0203` report project-file reads alone under every `scope` value
- Under `MSBuildTreatWarningsAsErrors` the reports print as `error BC` and fail the build
- `-check` reports on an incremental build, the checks read declared paths and task inputs
- Logs captured with `-check` hold its reports, which a replay prints

`.editorconfig` configures each code under a section header, MSBuild ignores a key outside a section:

```ini
[*.csproj]
build_check.BC0101.severity = error
```

- `severity` takes `default`, `none`, `suggestion`, `warning`, or `error`, `scope` takes `project_file`, `work_tree_imports`, or `all`

`BC0201` and `BC0202` name `file(line,col)`, `BC0101` and `BC0102` name the path and both projects.

## [06]-[SHARED_OUTPUT_PATHS]

MSBuild creates one project instance per project path and global-property set. Instances sharing one `OutputPath` or `IntermediateOutputPath`, or projects sharing one directory, fail by build order: one project consumes another's `project.assets.json`, `MSB3026` copy retries and file locks appear in parallel builds, outputs come from the wrong instance. A successful build's console reports none of them without `-check`, the steps detect them:
1. Run `dotnet build <project> -check -mt:false`, read `BC0101` per shared directory and `BC0102` per double-written file
2. Compare `-getProperty:IntermediateOutputPath,OutputPath` of the projects, as an absolute value they share is one directory
3. Count `is building "[^"]*<project>" \(` instances in the diagnostic replay, and compare the `Global Properties:` that made each
4. Read the differing global property in the table, which names the extra instance
5. Run `dotnet restore` into the build's `--artifacts-path`, then rerun with `--no-restore -graph -isolate`

- `BC0101` naming `Library.csproj and Library.csproj` reports a second instance of one project
- Relative SDK defaults read alike in every project and name different directories

| [INDEX] | [GLOBAL_PROPERTY]                      | [IN_THE_PATH] | [MEANING]                                                                |
| :-----: | :------------------------------------- | :------------ | :----------------------------------------------------------------------- |
|  [01]   | `Configuration`                        | Always        | One path per configuration                                               |
|  [02]   | `TargetFramework`                      | Conditional   | Appended while `AppendTargetFrameworkToOutputPath` is `true`             |
|  [03]   | `RuntimeIdentifier`                    | Conditional   | Appended while `AppendRuntimeIdentifierToOutputPath` is `true`           |
|  [04]   | `Platform`                             | Conditional   | Non-default platforms add a segment, none under the artifacts layout     |
|  [05]   | `SolutionFileName`, `SolutionPath`     | No            | Different values mark one project built from separate solutions          |
|  [06]   | `CurrentSolutionConfigurationContents` | No            | Project entries of the solution, the entry count tells solutions apart   |
|  [07]   | `MSBuildIsRestoring`                   | No            | Restore pass, expected and discarded                                     |
|  [08]   | `BuildProjectReferences`               | No            | Reference queries where `Get*` targets alone ran, or `--no-dependencies` |
|  [09]   | `_IsPublishing`                        | No            | Set by `dotnet publish`, an `<MSBuild>` call passing it builds twice     |
|  [10]   | `PublishReadyToRun`                    | No            | Publish setting adding an instance without a path change                 |

| [INDEX] | [SIGNAL]                                    | [CAUSE]                                   | [FIX]                                        |
| :-----: | :------------------------------------------ | :---------------------------------------- | :------------------------------------------- |
|  [01]   | `BC0102` names `Csc` twice from one project | `AppendTargetFrameworkToOutputPath=false` | Remove the append property                   |
|  [02]   | Projects at one absolute `obj` or `bin`     | One `Base*OutputPath` for every project   | One directory per project                    |
|  [03]   | `SolutionFileName` is the one difference    | One project across solutions of one build | One solution per build, or a filter          |
|  [04]   | `_IsPublishing` is the one difference       | `<MSBuild>` passes `_IsPublishing=true`   | `DependsOnTargets="Publish"` in one instance |
|  [05]   | `TargetFramework` differs, single-targeting | `SetTargetFramework` on the reference     | Remove `SetTargetFramework`                  |
|  [06]   | Properties outside the path differ          | Extra `Properties` on an `<MSBuild>` call | `GlobalPropertiesToRemove` on the edge       |

- `GlobalPropertiesToRemove` on a `ProjectReference` strips a property from the referenced build, none a project passes to itself

BAD:

```xml
<TargetFrameworks>net10.0;netstandard2.0</TargetFrameworks>
<AppendTargetFrameworkToOutputPath>false</AppendTargetFrameworkToOutputPath>
<OutputPath>bin/$(Configuration)/</OutputPath>
```

GOOD:

```xml
<TargetFrameworks>net10.0;netstandard2.0</TargetFrameworks>
```

- `AppendTargetFrameworkToOutputPath=false` drops the framework from `IntermediateOutputPath` and `OutputPath` both
- `OutputPath` values containing `$(TargetFramework)` still share `obj/`, and reading `$(TargetFramework)` in the project body adds `BC0202`

### [06.1]-[SHARED_DIRECTORY_ACROSS_PROJECTS]

Restore writes `project.assets.json` under `MSBuildProjectExtensionsPath`, by default `BaseIntermediateOutputPath` with no framework segment. Projects with one `obj` share one assets file the last restore overwrites. One shared `bin` lets the second project's copy of a common dependency skip as unchanged, the build succeeds with `BC0102` as the one report.

BAD in `Directory.Build.props`:

```xml
<BaseOutputPath>../SharedOutput/</BaseOutputPath>
<BaseIntermediateOutputPath>../SharedObj/</BaseIntermediateOutputPath>
```

GOOD in `Directory.Build.props`:

```xml
<BaseIntermediateOutputPath>$(MSBuildThisFileDirectory)obj/$(MSBuildProjectName)/</BaseIntermediateOutputPath>
<BaseOutputPath>$(MSBuildThisFileDirectory)bin/$(MSBuildProjectName)/</BaseOutputPath>
```

Each project takes its own output directory, or `ArtifactsPath` lays out the whole tree. Use `msbuild:packaging` for the artifacts layout.
