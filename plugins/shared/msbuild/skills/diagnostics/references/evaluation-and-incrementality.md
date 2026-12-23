# [EVALUATION_AND_INCREMENTALITY]

Evaluation time, projects with repeated evaluations, and the work a no-change build still executes.

## [01]-[EVALUATION]

MSBuild evaluates a project before it executes targets, once per project instance, walking every import, property, item glob, and property function in order.

### [01.1]-[MEASUREMENT]

```bash
dotnet build <project>.csproj --artifacts-path <dir>/artifacts -profileEvaluation:<dir>/evaluation.md
```

- `-profileEvaluation` prints one row per import, property, item, and target
- `-profileEvaluation` reports inclusive and exclusive time grouped by evaluation pass, the glob rows include the directory enumeration cost
- `-clp:PerformanceSummary` on a replay counts evaluations per project under `Project Evaluation Performance Summary`
- SDK files produce most `Property reassignment:` lines of a diagnostic replay, lines naming a repository file matter

### [01.2]-[DIAGNOSIS]

1. Read the evaluation count of each project from the performance summary
2. Compare the `Global Properties:` of a project evaluated more than once in the diagnostic replay
3. Run the query the evidence selects:
   - `-getProperty` when an evaluated value is in question
   - `-getItem` for the count and content of one item type
   - `-pp` for the import chain and the file declaring a glob or property function

Change a glob, an import, or a property function when the measured evaluation cost names it.

[GLOBS]:
- `EnableDefaultItems` and `EnableDefaultCompileItems` include `**/*.cs` minus `DefaultItemExcludes` and `DefaultExcludesInProjectFolder`
- `None` and `EmbeddedResource` follow the same pattern
- `DefaultItemExcludes` holds `$(BaseOutputPath)/**`, `$(BaseIntermediateOutputPath)/**`, `**/*.user`, and the project and solution file patterns
- Large directories no item type reads append to `DefaultItemExcludes`
- Custom `Include` attributes take `Exclude` on the same element
- Disable a default item type when the project declares every item of that type

```xml
<PropertyGroup>
    <DefaultItemExcludes>$(DefaultItemExcludes);fixtures/**</DefaultItemExcludes>
</PropertyGroup>
```

[REPEATED_EVALUATIONS]:
- Restore pass, outer build, and each inner build of a multi-targeting project are expected evaluations
- Differences in global-property sets the requested build does not need are the finding

[PROPERTY_FUNCTIONS]:
- Property functions inside a property or item expression run on every evaluation, design-time builds and `-getProperty` queries included
- Evaluation expressions stay deterministic and free of file reads

## [02]-[INCREMENTALITY]

Diagnosis finds targets that break incremental rules. Use `msbuild:execution` for `Inputs`, `Outputs`, and `FileWrites`.

### [02.1]-[DIAGNOSIS]

```bash
dotnet build <project>.csproj --artifacts-path <dir>/artifacts
dotnet build <project>.csproj --artifacts-path <dir>/artifacts -bl:<dir>/second.binlog
dotnet msbuild <dir>/second.binlog -noConLog '-flp:LogFile=<dir>/second.txt;Verbosity=diagnostic'
rg -A4 'Building target "' <dir>/second.txt
rg 'Deleting file' <dir>/second.txt
```

Targets with work left in the second build print `Building target "<name>"` and the reason under it:
1. Read each reason, `Input file "<a>" is newer than output file "<b>"` or `Output file "<b>" does not exist`
2. Read the `Deleting file` lines `IncrementalClean` writes for a file a skipped target had declared
3. Order the rebuilt targets by cost through `-clp:PerformanceSummary` on the same log
4. Read the target's `Inputs` and `Outputs` in `-pp` when the reason leaves them in question

- Targets without `Inputs` and `Outputs` run on every build and print neither line
- Files `IncrementalClean` deletes vanish on every second build

### [02.2]-[COMPILATION]

`CoreCompile` declares its sources, references, and analyzers as `Inputs` and the assembly, reference assembly, and documentation file as `Outputs`, a no-change build skips it.
- `Deterministic` is `true` by default, identical inputs produce an identical assembly
- `ProduceReferenceAssembly` is `true` by default for `.NETCoreApp` 5.0 and later, `false` for every other framework
- `Csc` writes `refint/<name>.dll` in the intermediate directory, `<ArtifactsPath>/obj/<project>/<pivot>/` under the artifacts layout
- `CopyRefAssembly` updates `ref/<name>.dll` when the public API changes
- Changes inside a method body recompile the library and leave every consumer's `CoreCompile` skipped
- New public types rewrite the reference assembly and recompile every consumer

### [02.3]-[COMMON_DEFECTS]

- Output paths contain a timestamp, build number, or random value
- Targets write a file `Outputs` does not declare
- Declared inputs omit a file that affects the output
- Changed properties alter a declared input or output path
- Tasks rewrite unchanged output content and change its timestamp
