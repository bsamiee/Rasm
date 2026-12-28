# [MSBUILD]

Order of MSBuild's work, shown by one project that picks a schema per slot and locale, stages the files, and writes an index per locale.

Use [DotNet](../DotNet.md) for this workspace's files, properties, and commands. Skills hold the reference tables: `msbuild:evaluation` for properties, items, and conditions, `msbuild:execution` for targets, tasks, and SDK hooks, `msbuild:packaging` for restore and packages, and `msbuild:diagnostics` for logs and slow builds.

## [01]-[EVALUATION]

Each project configuration evaluates whole before a target runs: imports and properties first, then item definitions, then items. `Dialects/compact.props` sets `CatalogExtension` and `OverlayDialect`, and callers pass `Edition` as a global property.

```xml
<PropertyGroup>
    <Dialect>compact</Dialect>
</PropertyGroup>

<Import Project="Dialects/$(Dialect).props" />

<ItemDefinitionGroup>
    <SelectedAsset Dialect="$(Dialect)" />
</ItemDefinitionGroup>

<PropertyGroup>
    <Dialect>canonical</Dialect>
    <CatalogStore>$([MSBuild]::NormalizeDirectory('$(MSBuildProjectDirectory)', 'obj', 'catalog', '$(Edition)'))</CatalogStore>
</PropertyGroup>

<ItemGroup>
    <SelectedAsset Include="Assets/**/*$(CatalogExtension)" />
    <SelectedAsset Include="Brand/$(Edition)/**/*$(CatalogExtension)" Layer="Overlay" Dialect="$(OverlayDialect)" />
    <SelectedAsset Update="@(SelectedAsset)" Slot="%(RecursiveDir)" Locale="%(Filename)"
        StagePath="$(CatalogStore)%(Identity)" IndexPath="$(CatalogStore)%(Filename).txt" />
    <Overlay Include="@(SelectedAsset->WithMetadataValue('Layer', 'Overlay'))" />
    <SelectedAsset Remove="@(Overlay)" MatchOnMetadata="Slot;Locale" MatchOnMetadataOptions="PathLike" />
    <SelectedAsset Include="@(Overlay)" />
</ItemGroup>
```

- Import reads `compact`, the value above it. Item definitions read `canonical`, the last one, as they evaluate after every property
- Base rows take `canonical` from the definition, and brand rows state their own dialect over it
- Moving the second `Dialect` above the import loads another props file, and with it another extension and other inputs
- Global properties win over both assignments, so `-p:Dialect=strict` changes the import and the rows together
- `Choose` picks its branch in the property pass, even around an `ItemGroup`
- Paths of `Import` and `UsingTask` resolve beside the file stating them, and item globs from the project
- `$(MSBuildThisFileDirectory)` roots a file that sits beside an import
- Targets named again in a later file replace the earlier one whole. Give added work a target of its own

[Evaluation order](https://learn.microsoft.com/en-us/visualstudio/msbuild/build-process-overview) · [Imports by directory](https://learn.microsoft.com/en-us/visualstudio/msbuild/customize-by-directory)

## [02]-[ITEM_IDENTITY]

Items are rows with a path and metadata, and most losses come from matching or copying the path alone:
- `Update="@(SelectedAsset)"` reads each row's own metadata, `%(RecursiveDir)` being the folder below the glob that found it
- Removal matches `Slot` and `Locale` together. Brand `dark/logo/fr-CA` replaces the base row of that pair, and base `dark/logo/ja-JP` stays
- `PathLike` treats `dark/./logo/` and `dark/logo/` as one key, and `CaseSensitive` compares exact names
- `Exclude` narrows one `Include`, and `Remove` drops rows any earlier line added
- Transforms keep metadata and change identity, so `%(FullPath)` follows the new path while `Slot` stays
- `DistinctWithCase` keeps the first of equal paths and drops the metadata of the rest
- Lists joined into a property lose their rows, and a `;` inside a file name then splits it. `%3B` survives while the list stays items

[Metadata matching](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-items#matchonmetadata-attribute) · [Item functions](https://learn.microsoft.com/en-us/visualstudio/msbuild/item-functions)

## [03]-[BATCHING]

```xml
<Target Name="StageCatalog" Inputs="@(SelectedAsset)" Outputs="@(SelectedAsset->'%(StagePath)')">
    <Copy SourceFiles="@(SelectedAsset)" DestinationFiles="@(SelectedAsset->'%(StagePath)')">
        <Output TaskParameter="DestinationFiles" ItemName="StagedAsset" />
    </Copy>
</Target>

<Target Name="WriteIndexes" DependsOnTargets="StageCatalog" Condition="'@(SelectedAsset)' != ''" Outputs="%(StagedAsset.IndexPath)">
    <WriteLinesToFile File="%(StagedAsset.IndexPath)" Lines="@(StagedAsset->'%(Slot)%(Dialect)')" Overwrite="true" WriteOnlyWhenDifferent="true" />
    <ItemGroup>
        <CatalogIndex Include="%(StagedAsset.IndexPath)" />
    </ItemGroup>
</Target>

<Target Name="IndexCatalog" DependsOnTargets="WriteIndexes" Returns="@(CatalogIndex)" />
```

- Transform of the inputs as `Outputs` pairs each file with its own result, so one changed source copies one file
- Plain paths beside the transform in `Inputs` (a script, a tool) rerun every pair once they change
- `DestinationFiles` returns every row, copied or current. `CopiedFiles` lists what the task copied, and the index would lose the rest
- `%(StagedAsset.IndexPath)` in `Outputs` runs the target once per locale, each run seeing the rows of its bucket
- `%()` inside a transform reads each row and starts no batch
- Metadata named on a task splits that task alone. Named on the target, `Dialect` would write one index from 2 batches, the second over the first
- Buckets start from the same properties and hand on items when the target ends, so `IndexCatalog` returns all of them once
- Empty item lists skip the body and return nothing, so the index target states its own condition

Deleting the brand file brings the base row back. Its stage path differs, so no newer stage file hides it. Files staged for rows that no longer exist stay on disk, and the returned items leave them out, so package the items and never the folder.

[Batching](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-batching) · [Incremental builds](https://learn.microsoft.com/en-us/visualstudio/msbuild/incremental-builds)

## [04]-[PROJECT_GRAPH]

```xml
<ItemGroup>
    <CatalogEdition Include="standard;extended;standard" AdditionalProperties="Edition=%(Identity)" />
    <ProjectReference Include="@(CatalogEdition->'Catalog.proj')" Targets="IndexCatalog" />
    <ProjectReferenceTargets Include="CollectCatalogs" Targets=".projectReferenceTargetsOrDefaultTargets" />
</ItemGroup>

<Target Name="CollectCatalogs" Returns="@(CollectedIndex->DistinctWithCase())">
    <MSBuild Projects="@(ProjectReference)" Targets="%(ProjectReference.Targets)" BuildInParallel="true">
        <Output TaskParameter="TargetOutputs" ItemName="CollectedIndex" />
    </MSBuild>
</Target>
```

- Path and global properties identify a project, so `standard` twice is one build, and `extended` is another that writes to its own folder
- `AdditionalProperties` adds to the caller's global properties, `Properties` replaces them, and `RemoveProperties` drops one
- Items keep the metadata of their reference, so the caller reads `Edition` beside each returned path
- `Targets` holds one list for every edge, so `BuildInParallel` starts them together. Naming `%(Edition)` on the task would split the call
- `-graphBuild` reads `ProjectReferenceTargets` for what each edge runs, and `-isolateProjects` fails a request no row states
- Targets run once per project instance, so a later `Prepare;Build` reuses the first `Build`. Make preparation a dependency of its reader
- Settings that change generated code need their own intermediate folder, and ones that change packages their own `MSBuildProjectExtensionsPath`

[Static graph](https://github.com/dotnet/msbuild/blob/main/documentation/specs/static-graph.md) · [Reference protocol](https://github.com/dotnet/msbuild/blob/main/documentation/ProjectReference-Protocol.md)

## [05]-[TASKS]

- Built-in tasks and property functions come before an inline task, and an inline task before a compiled one
- Inline tasks compile once per project run through `RoslynCodeTaskFactory`, with typed parameters and `Output`
- Task parameters accept `AbsolutePath`, `FileInfo`, and `ITaskItem<T>`, resolved against the project
- Under `-mt` projects share a process. Tasks that read the working directory or environment take both from `IMultiThreadableTask`
- `[MSBuildMultiThreadableTask]` states a task is safe to share, and one without it runs in a process of its own
- Outputs a skipped target must still return come from declared parameters. Values a task computes need the task to run, or a file that holds them

[Thread-safe tasks](https://github.com/dotnet/msbuild/blob/main/documentation/specs/multithreading/thread-safe-tasks.md) · [Task parameters](https://github.com/dotnet/core/blob/main/release-notes/11.0/preview/preview7/msbuild.md)

## [06]-[COMPILER_INPUTS]

- `CompilerVisibleProperty` and `CompilerVisibleItemMetadata` rows name what a generator reads from the build
- Metadata of an `AdditionalFiles` row reaches the generator under that file, so one file can state its own dialect
- Files a target generates join `Compile` or `AdditionalFiles` before `CoreCompile` reads them, in editor builds too
- `-getItem:SelectedAsset` and `-getProperty:CatalogStore` print evaluated values, and `-getTargetResult:IndexCatalog` runs the target first

[Command line](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-command-line-reference)
