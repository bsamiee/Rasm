---
name: antipatterns
description: "Use when changing or reviewing an MSBuild file, covering smells and their fixes"
---

# [MSBUILD_ANTIPATTERNS]

Review catalog for project and build files, each entry names smell, failure, rule, and a `BAD` form beside its `GOOD` form:
- `OK` marks a form to leave
- `ERROR` names a build failure, a wrong value, or a wrong output
- `STYLE` names a form that builds and costs maintenance or time
- Entries naming a `BC` code are BuildCheck diagnostics
- Use `msbuild:diagnostics` for the BuildCheck baseline
- Use `msbuild:evaluation` for the evaluation rule behind an entry

[REFERENCES]:
- [01]-[WORKED_EXAMPLES](references/worked-examples.md): Corrections that span more than one element

## [01]-[EVALUATION]

### [01.1]-[AP-01]-[ERROR]-[UNQUOTED_CONDITION_OPERANDS]

- SMELL: `Condition="$(Foo) == net10.0"`, a comparison side without single quotes
- WHY:
    - `MSB4092` on a literal with `.`, `-`, `,`, or a space, `MSB4090` on `:`, `"`, or a backtick, `MSB4101` on an unclosed quote
    - Unquoted empty properties compare equal, an unquoted property expands to one token and never fails
    - Empty values fail `MSB4113` in a condition with no operator and `MSB4086` in a numeric comparison
- RULE: Quote both sides of `==` and `!=`

BAD:

```xml
<Optimize Condition="$(TargetFramework) == net10.0">true</Optimize>
```

GOOD:

```xml
<Optimize Condition="'$(TargetFramework)' == 'net10.0'">true</Optimize>
```

### [01.2]-[AP-02]-[ERROR]-[SIDE_EFFECTS_DURING_PROPERTY_EVALUATION]

- SMELL: Property functions that read or write the file system inside a `PropertyGroup`
- WHY:
    - Evaluation repeats on every design-time build and `-getProperty` query
    - Files a target writes are one build stale at evaluation
    - Writes fail `MSB4185`, `MSBUILDENABLEALLPROPERTYFUNCTIONS=1` enables every property function
- RULE: Read files inside a target, a read of a file no target writes is STYLE

BAD:

```xml
<GitHead>$([System.IO.File]::ReadAllText('$(MSBuildThisFileDirectory).git/HEAD'))</GitHead>
```

GOOD:

```xml
<Target Name="ReadGitHead" BeforeTargets="CoreCompile">
    <ReadLinesFromFile File="$(MSBuildThisFileDirectory).git/HEAD">
        <Output TaskParameter="Lines" PropertyName="GitHead" />
    </ReadLinesFromFile>
</Target>
```

### [01.3]-[AP-03]-[ERROR]-[GLOBAL_PROPERTY_REASSIGNED_IN_PROJECT_XML]

- SMELL: Project XML assigns a property the command line or an `<MSBuild>` task can supply
- WHY:
    - Global properties are read-only in evaluation, MSBuild skips the assignment under `-p:`
    - `$(ToolRoot)bin/` reads `/usr/toolbin/` under `-p:ToolRoot=/usr/tool`
- RULE: Derive the normalized value into a `_` property, or declare `TreatAsLocalProperty` on `Project` when the file wins over the command line

BAD:

```xml
<ToolRoot>$([MSBuild]::NormalizeDirectory('$(ToolRoot)'))</ToolRoot>
```

GOOD:

```xml
<_ToolDir>$([MSBuild]::NormalizeDirectory('$(ToolRoot)'))</_ToolDir>
<ToolBin>$(_ToolDir)bin/</ToolBin>
```

## [02]-[PLACEMENT]

### [02.1]-[AP-04]-[ERROR]-[PROPERTY_DEFAULTS_IN_TARGETS_FILES]

- SMELL: `.targets` file alone setting a default a `.props` file or project body reads
- WHY: `.targets` imports after the project body, every earlier reader sees an empty value
- RULE: `.props` owns overridable defaults, `.targets` owns targets and values derived from properties the SDK sets later

BAD in `custom.targets`:

```xml
<ToolVersion>2.0</ToolVersion>
```

GOOD in `custom.props`:

```xml
<ToolVersion>2.0</ToolVersion>
```

### [02.2]-[AP-05]-[STYLE]-[EMPTY_CHECK_ON_A_PROPS_DEFAULT]

- SMELL: `.props` default wrapped in `Condition="'$(Name)' == ''"` where a project body sets the override
- WHY: Project bodies evaluate after every `.props` and win unconditioned, an empty check guards against an environment variable alone
- RULE:
    - `.props` defaults stay unconditioned, the project assigns another value in its body
    - `OutputPath` and `IntermediateOutputPath` take no `.props` default, an assigned value drops the `Configuration` segment
    - `BaseOutputPath` or `ArtifactsPath` sets the root

BAD in `Directory.Build.props`:

```xml
<Nullable Condition="'$(Nullable)' == ''">enable</Nullable>
```

GOOD in `Directory.Build.props`:

```xml
<Nullable>enable</Nullable>
```

### [02.3]-[AP-06]-[ERROR]-[PROPS_CONDITION_ON_A_LATER_VALUE]

- SMELL: `.props` condition on `$(TargetFramework)`, `$(OutputType)`, an SDK-computed path, or a property the project body sets
- WHY:
    - `.props` imports before project body and SDK `.targets`, the condition compares an empty string
    - Multi-targeting inner builds receive `TargetFramework` as a global property and match, the outer build leaves it empty
- RULE:
    - Condition in `Directory.Build.targets` or after the assignment in the project
    - Item, `PackageVersion`, and `Target` conditions are OK

BAD in `Directory.Build.props`:

```xml
<PropertyGroup Condition="'$(TargetFramework)' == 'net10.0'">
    <DefineConstants>$(DefineConstants);MY_FEATURE</DefineConstants>
</PropertyGroup>
```

GOOD in `Directory.Build.targets`:

```xml
<PropertyGroup Condition="'$(TargetFramework)' == 'net10.0'">
    <DefineConstants>$(DefineConstants);MY_FEATURE</DefineConstants>
</PropertyGroup>
```

OK in `Directory.Packages.props`:

```xml
<ItemGroup Condition="'$(TargetFramework)' == 'net10.0'">
    <PackageVersion Include="Some.Package" Version="10.0.0" />
</ItemGroup>
```

### [02.4]-[AP-07]-[ERROR]-[PROPERTY_THE_SDK_READS_BEFORE_THE_PROJECT_BODY]

- SMELL:
    - `ArtifactsPath`, `UseArtifactsOutput`, `ArtifactsProjectName`, `BaseIntermediateOutputPath`, or `MSBuildProjectExtensionsPath` in a project
    - `Configuration` default, `SuppressImplicitGitSourceLink`, or `ImportDirectoryPackagesProps` in a project body or an import inside it
- WHY:
    - SDK reads them before the project body, `ArtifactsPath` and `UseArtifactsOutput` fail `NETSDK1199`
    - `BaseIntermediateOutputPath` warns `MSB3539` after restore used the default
    - `MSBuildProjectExtensionsPath` fails `MSB3540`, the top import read the default and the bottom import reads the body value
    - `ArtifactsProjectName` reaches `bin/` and `publish/` while `obj/` keeps the project name
    - `Microsoft.NET.Sdk.props` derives `Optimize` and `DebugSymbols` from the `Configuration` it sees, a body default keeps the `Debug` values
- RULE:
    - Set them in `Directory.Build.props`, a project-specific default in a `Directory.Build.props` beside the project that imports its parent first
    - `ArtifactsPivots` and output name properties stay project-level

BAD in `MyProject.csproj`:

```xml
<ArtifactsPath>$(MSBuildThisFileDirectory)artifacts</ArtifactsPath>
```

GOOD in `Directory.Build.props`:

```xml
<ArtifactsPath>$([MSBuild]::NormalizePath('$(MSBuildThisFileDirectory)', 'artifacts'))</ArtifactsPath>
```

### [02.5]-[AP-08]-[STYLE]-[RESTATING_AN_SDK_DEFAULT_OR_A_ROOT_VALUE]

- SMELL:
    - SDK defaults in a project, `OutputType=Library`, `EnableDefaultItems=true`, `RootNamespace` equal to the project name
    - `LangVersion` at the framework default, or a `Directory.Build.props` value repeated in a project
- WHY:
    - Copies hide the real override and keep the old value after an SDK or root change
    - `LangVersion` defaults to the C# release of the target framework, so an older framework compiles an older language
- RULE:
    - Projects hold values that differ from the SDK default and the root file
    - `LangVersion` appears where the framework default is below what the sources need

BAD in `MyProject.csproj`:

```xml
<OutputType>Library</OutputType>
<Nullable>enable</Nullable>
```

GOOD in a `netstandard2.0` analyzer project:

```xml
<LangVersion>latest</LangVersion>
```

### [02.6]-[AP-09]-[STYLE]-[DIAGNOSTIC_SUPPRESSION_SCOPE]

- SMELL: `NoWarn` replacing inherited settings, a one-site exception in shared build properties, or a project working around a tool defect
- WHY:
    - Replacement discards earlier project and package values, C# targets append compiler defaults inside `CoreCompile`
    - Workarounds in one project leave every other project on the defect
- RULE:
    - Fix each diagnostic at its source or dependency cause, and a tool defect in that tool's configuration or package, which every project reads
    - `NoWarn` assignments append through `$(NoWarn);`

### [02.7]-[AP-10]-[ERROR]-[PROJECT_SETTING_PASSED_AS_A_SWITCH]

- SMELL:
    - `-p:Name=Value` on a task runner's or pipeline's argv for a value every build of the project needs
    - Switches restating a project property (`-warnaserror` for `TreatWarningsAsErrors`, `--locked-mode` for `RestoreLockedMode`)
    - Any `.rsp` file, or a project value in a solution-level props file
- WHY:
    - `-p:` values are global properties that win over every assignment, and editors, design-time builds, and a bare `dotnet build` lack them
    - Response files load silently into command-line builds alone, so the same project evaluates differently in each entry point
    - Solution-level props import into the generated solution project, which passes none of its properties to the projects it builds
- RULE:
    - Project values go in `Directory.Build.props` or the project, where every entry point evaluates them
    - Engine switches with no property form (`-check`, `-mt`, `-bl`, `-nodeReuse`) go on the argv of a task runner's executor or a pipeline step

BAD on a pipeline step:

```bash
dotnet build Product.slnx -p:TreatWarningsAsErrors=true -warnaserror
```

GOOD in `Directory.Build.props`, with the step passing `dotnet build Product.slnx -check -mt:false`:

```xml
<TreatWarningsAsErrors>true</TreatWarningsAsErrors>
<MSBuildTreatWarningsAsErrors>true</MSBuildTreatWarningsAsErrors>
```

## [03]-[ITEMS_AND_REFERENCES]

### [03.1]-[AP-11]-[ERROR]-[ITEM_UPDATE_OR_REMOVE_BEFORE_THE_SDK_INCLUDE]

- SMELL: `Update` or `Remove` in `Directory.Build.props`, an `Update` matching no item, or an `Include` of a file the default glob matches
- WHY:
    - `Update` and `Remove` act on items that exist at that point, SDK globs import after `Directory.Build.props`
    - `Update` or `Remove` before the globs matches nothing and reports nothing
    - Duplicate `Compile` items fail `NETSDK1022`, a full-path duplicate warns `CS2002`, a duplicate `None` copies twice silently
- RULE: `Update` and `Remove` go in the project or `Directory.Build.targets`, an exclusion goes to `DefaultItemExcludes` in `.props`

BAD in `Directory.Build.props`:

```xml
<None Update="appsettings.json" CopyToOutputDirectory="PreserveNewest" />
<Compile Remove="Generated/**" />
```

GOOD in `Directory.Build.props`:

```xml
<DefaultItemExcludes>$(DefaultItemExcludes);Generated/**</DefaultItemExcludes>
```

GOOD in `Directory.Build.targets`:

```xml
<None Update="appsettings.json" CopyToOutputDirectory="PreserveNewest" />
```

### [03.2]-[AP-12]-[ERROR]-[REFERENCE_WITH_HINTPATH_FOR_A_PACKAGE_OR_PROJECT]

- SMELL: `Reference` with a `HintPath` into `packages/` or another project's `bin/`, or a host-supplied assembly without `Private="false"`
- WHY:
    - Nothing restores `packages/` for an SDK project, `MSB3245`
    - `Reference` items to a project output lose the build order, `BC0104`
    - Host assemblies without `Private="false"` copy into the output and the host loads that copy
- RULE:
    - Packages are `PackageReference`, projects are `ProjectReference`
    - Host assemblies are `Reference` items with `HintPath` from a property and `Private="false"`

BAD:

```xml
<Reference Include="Newtonsoft.Json" HintPath="../packages/Newtonsoft.Json.13.0.3/lib/netstandard2.0/Newtonsoft.Json.dll" />
```

GOOD:

```xml
<PackageReference Include="Newtonsoft.Json" />
```

OK:

```xml
<Reference Include="HostCore" HintPath="$(HostAssemblyDir)HostCore.dll" Private="false" />
```

### [03.3]-[AP-13]-[STYLE]-[REDUNDANT_PROJECTREFERENCE_TO_A_TRANSITIVE_DEPENDENCY]

- SMELL: `Core` references `Utils`, the project references both and names no `Utils` type
- WHY: Project references are transitive through `project.assets.json` unless `DisableTransitiveProjectReferences` is `true`
- RULE: Reference the projects with types the sources name

BAD:

```xml
<ProjectReference Include="../Core/Core.csproj" />
<ProjectReference Include="../Utils/Utils.csproj" />
```

GOOD:

```xml
<ProjectReference Include="../Core/Core.csproj" />
```

### [03.4]-[AP-14]-[ERROR]-[IMPORT_WITHOUT_EXISTS_GUARD]

- SMELL: `<Import Project="...">` of an optional file without `Condition="Exists('...')"`
- WHY:
    - Missing files fail `MSB4019`
    - Unguarded imports inside a package `build/` or `buildTransitive/` folder are the package contract
- RULE: Guard optional imports, a required import stays unguarded

BAD:

```xml
<Import Project="$(MSBuildThisFileDirectory)eng/custom.props" />
```

GOOD:

```xml
<Import Project="$(MSBuildThisFileDirectory)eng/custom.props" Condition="Exists('$(MSBuildThisFileDirectory)eng/custom.props')" />
```

OK:

```xml
<Project Sdk="Microsoft.NET.Sdk">
```

### [03.5]-[AP-15]-[ERROR]-[ASSEMBLYINFO_WITH_GENERATEASSEMBLYINFO]

- SMELL: `AssemblyInfo.cs` with an attribute the SDK generates while `GenerateAssemblyInfo` is `true`
- WHY: Compiler sees the attribute twice, `CS0579`
- RULE: Delete the file, set the values as properties, add an attribute the SDK lacks as an `AssemblyAttribute` item

BAD in `Properties/AssemblyInfo.cs`:

```csharp
[assembly: AssemblyTitle("Library")]
```

GOOD:

```xml
<AssemblyTitle>Library</AssemblyTitle>
```

### [03.6]-[AP-16]-[ERROR]-[TARGETFRAMEWORK_PLURAL_SINGULAR_CONFUSION]

- SMELL: List in `TargetFramework`, both properties in one project, or one value in `TargetFrameworks`
- WHY:
    - Lists in `TargetFramework` fail `NETSDK1046`, both together take the singular and report `BC0107`
    - One value in `TargetFrameworks` runs an outer and an inner build and adds `_net10.0` to the pivot, STYLE
- RULE: One framework goes in `TargetFramework`, a list in `TargetFrameworks`, the project sets one

BAD:

```xml
<TargetFramework>net10.0;netstandard2.0</TargetFramework>
```

GOOD:

```xml
<TargetFrameworks>net10.0;netstandard2.0</TargetFrameworks>
```

### [03.7]-[AP-17]-[ERROR]-[PROJECTREFERENCE_UPWARD_EDGE]

- SMELL: A library referencing an application, tool, or test project
- WHY: Upward edges build with no MSBuild check, STYLE until a validation target errors on them
- RULE:
    - Every edge points to a lower layer
    - Validation targets before `PrepareForBuild` error on a `ProjectReference` outside the layer root

BAD in `libs/Library/Library.csproj`:

```xml
<ProjectReference Include="../../apps/Application/Application.csproj" />
```

GOOD in `Directory.Build.targets`:

```xml
<Error Condition="'@(_UpwardReference)' != ''" Text="Project '$(MSBuildProjectName)' references outside its layer: @(_UpwardReference, ', ')" />
```

## [04]-[TARGETS]

### [04.1]-[AP-18]-[STYLE]-[CUSTOM_TARGETS_MISSING_INPUTS_AND_OUTPUTS]

- SMELL: Targets writing files without `Inputs` and `Outputs`, or targets combining unrelated work
- WHY: Targets without both attributes run on every build, one stale input reruns every step of a large target
- RULE:
    - Group outputs sharing a dependency and regeneration step
    - `Inputs` lists every driving file, `Outputs` lists every written file, the written file joins `@(FileWrites)` inside the target

BAD:

```xml
<Target Name="GenerateBuildInfo" BeforeTargets="CoreCompile">
    <Copy SourceFiles="BuildInfo.cs.in" DestinationFiles="$(IntermediateOutputPath)BuildInfo.g.cs" />
</Target>
```

GOOD:

```xml
<Target Name="GenerateBuildInfo" BeforeTargets="CoreCompile" Inputs="BuildInfo.cs.in" Outputs="$(IntermediateOutputPath)BuildInfo.g.cs">
    <Copy SourceFiles="BuildInfo.cs.in" DestinationFiles="$(IntermediateOutputPath)BuildInfo.g.cs" />
    <ItemGroup>
        <Compile Include="$(IntermediateOutputPath)BuildInfo.g.cs" />
        <FileWrites Include="$(IntermediateOutputPath)BuildInfo.g.cs" />
    </ItemGroup>
</Target>
```

### [04.2]-[AP-19]-[ERROR]-[CALLTARGET_FOR_A_DEPENDENCY]

- SMELL: `CallTarget` or an `MSBuild` call on `$(MSBuildProjectFullPath)` without `Properties`, before a task reading a value the called target sets
- RULE: Name the dependency in `DependsOnTargets`

BAD:

```xml
<Target Name="Report">
    <CallTarget Targets="Compute" />
    <Message Text="$(Computed)" />
</Target>
```

GOOD:

```xml
<Target Name="Report" DependsOnTargets="Compute">
    <Message Text="$(Computed)" />
</Target>
```

### [04.3]-[AP-20]-[ERROR]-[COPY_TASK_FOR_AN_OUTPUT_ITEM]

- SMELL: `Copy` or `Move` into an output property's folder, or a target taking an SDK `Before` or `After` target name in a `.csproj` or `.props` file
- WHY: `Copy` in a custom target reaches the project's own output, a referencing project and `dotnet publish` receive nothing
- RULE: Output files are `None` or `Content` items with `CopyToOutputDirectory` or `CopyToPublishDirectory`, custom steps attach with `AfterTargets`

| [INDEX] | [OUTPUT_PROPERTY]   |
| :-----: | :------------------ |
|  [01]   | `$(OutDir)`         |
|  [02]   | `$(OutputPath)`     |
|  [03]   | `$(TargetDir)`      |
|  [04]   | `$(BaseOutputPath)` |
|  [05]   | `$(PublishDir)`     |

BAD:

```xml
<Target Name="AfterBuild">
    <Copy SourceFiles="settings.ini" DestinationFolder="$(OutDir)" />
</Target>
```

GOOD:

```xml
<None Update="settings.ini" CopyToOutputDirectory="PreserveNewest" />
```

### [04.4]-[AP-21]-[ERROR]-[WRITELINESTOFILE_WITHOUT_OVERWRITE]

- SMELL: `WriteLinesToFile` without `Overwrite="true"` and `WriteOnlyWhenDifferent="true"`
- WHY: Task appends, the file grows by one copy of `Lines` per build, `-check` reports `BC0303` once `.editorconfig` raises its severity
- RULE:
    - Set `Overwrite="true"` and `WriteOnlyWhenDifferent="true"`, the timestamp then holds for the next incremental check
    - Appends after a same-target task writing the file, and targets with `Outputs`, are OK

BAD:

```xml
<WriteLinesToFile File="$(IntermediateOutputPath)version.txt" Lines="$(Version)" />
```

GOOD:

```xml
<WriteLinesToFile File="$(IntermediateOutputPath)version.txt" Lines="$(Version)" Overwrite="true" WriteOnlyWhenDifferent="true" />
```

### [04.5]-[AP-22]-[ERROR]-[DESTINATIONFOLDER_FLATTENS_A_TREE]

- SMELL: `Copy` with `DestinationFolder` over a recursive glob
- WHY: Every file lands in one directory, files sharing a name overwrite each other
- RULE: Transform the items with `%(RecursiveDir)` into `DestinationFiles`

BAD:

```xml
<Copy SourceFiles="@(Asset)" DestinationFolder="$(OutDir)assets/" />
```

GOOD:

```xml
<Copy SourceFiles="@(Asset)" DestinationFiles="@(Asset->'$(OutDir)assets/%(RecursiveDir)%(Filename)%(Extension)')" />
```

## [05]-[EXECUTION_AND_PATHS]

### [05.1]-[AP-23]-[STYLE]-[HARDCODED_ABSOLUTE_PATHS]

- SMELL: `C:\tools\`, `D:\packages\`, or `/usr/local/bin/` in a project file
- WHY: Path exists on one machine, a missing import or reference fails `MSB4019` or `MSB3245`
- RULE: Compose every path from `$(MSBuildThisFileDirectory)` or `$(MSBuildProjectDirectory)` with `NormalizeDirectory` or `NormalizePath`

BAD:

```xml
<ToolPath>C:\tools\mytool\mytool.exe</ToolPath>
```

GOOD:

```xml
<ToolPath>$([MSBuild]::NormalizePath('$(MSBuildThisFileDirectory)', 'tools', 'mytool'))</ToolPath>
```

### [05.2]-[AP-24]-[ERROR]-[BACKSLASHES_IN_PATHS]

- SMELL: Backslash separators in a file that builds on more than one operating system
- WHY:
    - On Unix, the evaluator converts `\` to `/` in a value whose first segment exists on disk, an item passed to a task converts in every case
    - `Exec` commands starting with a program name reach `sh` unconverted
- RULE: Write `/` in every path

| [INDEX] | [PLACE]                                                  | [SEVERITY] | [RESULT]                                                  |
| :-----: | :------------------------------------------------------- | :--------- | :-------------------------------------------------------- |
|  [01]   | `Exec` command                                           | ERROR      | `sh` deletes it, `cat data\file.txt` reads `datafile.txt` |
|  [02]   | `Lines` on `WriteLinesToFile`                            | ERROR      | Every item converts, the file receives `a/b` for `a\b`    |
|  [03]   | Custom task passing a path to file APIs                  | ERROR      | No conversion inside the task                             |
|  [04]   | `Import`, item glob, `Copy`, `MakeDir`, or `Delete` path | STYLE      | Converts                                                  |
|  [05]   | `$(MSBuildThisFileDirectory)tools/mytool`                | OK         | Reserved directory property ends with the host separator  |

BAD:

```xml
<Exec Command="cat data\file.txt" />
```

GOOD:

```xml
<Exec Command="cat data/file.txt" />
```

### [05.3]-[AP-25]-[STYLE]-[EXEC_FOR_A_BUILTIN_TASK_OR_A_PROPERTY_FUNCTION]

- SMELL:
    - `Exec` running `mkdir`, `copy`, `del`, `xcopy`, `touch`, or `echo text > file`
    - `Exec` with `ConsoleToMSBuild` running `sed` or `powershell -c` for a string or path value
- WHY:
    - Built-in tasks run everywhere, log each file, and report errors in one format
    - Property functions compute a value at evaluation without a process
- RULE:
    - Replace the command with its task, a string operation with a string function
    - Replace a path operation with a path function taking `$(MSBuildThisFileDirectory)` first
    - Relative arguments resolve against build process's working directory

| [INDEX] | [COMMAND]                         | [TASK]             |
| :-----: | :-------------------------------- | :----------------- |
|  [01]   | `mkdir`, `md`                     | `MakeDir`          |
|  [02]   | `copy`, `cp`, `xcopy`, `robocopy` | `Copy`             |
|  [03]   | `del`, `erase`, `rm`              | `Delete`           |
|  [04]   | `rmdir`, `rd`                     | `RemoveDir`        |
|  [05]   | `move`, `mv`                      | `Move`             |
|  [06]   | `echo text > file`                | `WriteLinesToFile` |
|  [07]   | `touch`                           | `Touch`            |

BAD:

```xml
<Exec Command="mkdir $(OutDir)logs" />
<Exec Command="echo $(Version) | sed 's/-preview//'" ConsoleToMSBuild="true">
    <Output TaskParameter="ConsoleOutput" PropertyName="CleanVersion" />
</Exec>
```

GOOD:

```xml
<MakeDir Directories="$(OutDir)logs" />
<CleanVersion>$(Version.Replace('-preview', ''))</CleanVersion>
```

### [05.4]-[AP-26]-[ERROR]-[PLATFORM_SPECIFIC_EXEC_WITHOUT_OS_CONDITION]

- SMELL: `<Exec Command="chmod +x ..." />` or `<Exec Command="cmd /c ..." />` without an operating system condition
- WHY: Commands fail on the other operating system
- RULE: Condition the task or its target on `$([MSBuild]::IsOSPlatform('...'))`

BAD:

```xml
<Target Name="MakeExecutable" AfterTargets="Build">
    <Exec Command="chmod +x $(OutDir)mytool" />
</Target>
```

GOOD:

```xml
<Target Name="MakeExecutable" AfterTargets="Build" Condition="!$([MSBuild]::IsOSPlatform('Windows'))">
    <Exec Command="chmod +x $(OutDir)mytool" />
</Target>
```

### [05.5]-[AP-27]-[ERROR]-[EXEC_BUILDS_A_PROJECT]

- SMELL: `<Exec Command="dotnet build ..." />`, `dotnet msbuild`, `pack`, `publish`, `restore`, `test`, `run`, or `msbuild` inside a target
- WHY: Command starts a build process the engine cannot schedule or log, global properties reach it by hand, `-check` reports `BC0302`
- RULE: Order a project through `ProjectReference` with `ReferenceOutputAssembly="false"`, call a target through the `MSBuild` task

BAD:

```xml
<Target Name="BuildTool" BeforeTargets="Build">
    <Exec Command="dotnet build ../Tool/Tool.csproj -c $(Configuration)" />
</Target>
```

GOOD:

```xml
<ProjectReference Include="../Tool/Tool.csproj" ReferenceOutputAssembly="false" />
```

## [06]-[BUILD_GRAPH]

Repeated evaluations of one project outside restore share the output paths.

### [06.1]-[AP-28]-[ERROR]-[DUPLICATE_PROJECT_INSTANCE_WITH_SHARED_OUTPUT_PATH]

- SMELL: `<MSBuild>` call's `Properties` or item `AdditionalProperties` with a value the target project's output path lacks (`_IsPublishing=true`)
- WHY:
    - One instance exists per project path and global property set, the call creates `(project, {_IsPublishing=true})` beside `(project, {})`
    - Both run every target against one `bin/` and `obj/`, `CoreCompile` runs twice
    - `-check` reports `BC0102` for the copies and `BC0202` for the `_IsPublishing` read, a parallel build can report `MSB3026`
- RULE:
    - Pass `ArtifactsPivots` beside a property the build needs, `Configuration`, `TargetFramework`, and `RuntimeIdentifier` pivot the output path
    - Run `Publish` in the same instance through `DependsOnTargets`
    - Condition the target on `'$(_IsPublishing)' == ''`, no condition fails `dotnet publish` with `MSB4006`, a `!= 'true'` read reports `BC0201`
    - Leave `_IsPublishing` to the SDK, a build under `_IsPublishing=true` with `PublishRuntimeIdentifier` set moves to that runtime's output path

BAD:

```xml
<Target Name="PublishOnBuild" AfterTargets="Build" Condition="'$(_IsPublishing)' == ''">
    <MSBuild Projects="$(MSBuildProjectFullPath)" Targets="Publish" Properties="_IsPublishing=true" />
</Target>
```

GOOD:

```xml
<Target Name="PublishOnBuild" AfterTargets="Build" DependsOnTargets="Publish" Condition="'$(_IsPublishing)' == ''" />
```

### [06.2]-[AP-29]-[ERROR]-[SETTARGETFRAMEWORK_ON_A_SINGLE_TARGETING_PROJECTREFERENCE]

- SMELL: `ProjectReference` with `SetTargetFramework="TargetFramework=net10.0"` to a project declaring `<TargetFramework>net10.0</TargetFramework>`
- WHY:
    - Global property from `SetTargetFramework` creates instance `(project, {TargetFramework=net10.0})` beside the solution's `(project, {})`
    - Both resolve to one `bin/Debug/net10.0/` and `obj/Debug/net10.0/`
    - `ProjectReference` protocol removes `TargetFramework` for a single-targeting reference, `SetTargetFramework` reintroduces it
- RULE:
    - Single-targeting references take no `SetTargetFramework`, a multi-targeting reference or a build under another framework takes it
    - Incompatible references take `SkipGetTargetFrameworkProperties="true"` with `UndefineProperties="TargetFramework"` or `SetTargetFramework`

BAD:

```xml
<ProjectReference Include="../Tool/Tool.csproj" SetTargetFramework="TargetFramework=net10.0" />
```

GOOD:

```xml
<ProjectReference Include="../Tool/Tool.csproj" />
```

OK:

```xml
<ProjectReference Include="../Tool/Tool.csproj" SkipGetTargetFrameworkProperties="true" UndefineProperties="TargetFramework" ReferenceOutputAssembly="false" />
```
