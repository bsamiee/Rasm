# MSBuild

## Evaluation stages and import scope

MSBuild evaluates each project configuration into a project instance. Evaluation establishes the inputs to target selection and project graph construction. Execution can modify that instance’s properties and items, and those modifications can affect later targets in the same configuration.

| Stage | Binding rule |
|---|---|
| Properties and imports | Follow document order with each import expanded in place. An import condition and a top-level `Choose` select using values available at that point. |
| Item definitions | Establish default metadata per item type after the property pass. Explicit item metadata overrides defaults. |
| Items | Evaluate item operations in imported document order with the completed property table. An item vector can depend on earlier evaluated item operations. |
| Task and target registration | Register applicable `UsingTask` declarations and construct targets and hook mappings. Dependencies and task arguments can still depend on execution-time state. |

Given `Dialect=compact` followed by `Early=$(Dialect)`, an item declaration with `Dialect="$(Dialect)"`, then `Dialect=canonical`, the property `Early` captures `compact` and the item metadata captures `canonical`. A top-level `Choose` at the same position as the item declaration would see `compact`. A global `-p:Dialect=strict` normally supersedes both assignments. `TreatAsLocalProperty` lets evaluation assign to that name from its declaration onward. A child request still inherits the caller’s original global value unless the edge changes or removes it. [Evaluation passes](https://learn.microsoft.com/en-us/visualstudio/msbuild/build-process-overview) · [Local property semantics](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-properties#local-properties) · [Evaluator](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/Evaluation/Evaluator.cs#L751-L907)

`<Project Sdk="…">` contributes a top `Sdk.props` import and a bottom `Sdk.targets` import. Explicit `<Import Project="Sdk.props" Sdk="…"/>` and `<Import Project="Sdk.targets" Sdk="…"/>` expose both insertion points. Set a property upstream of the import that consumes it. Extend a `*DependsOn` property after its owning SDK assignment. The last definition of a target name wins, so a new named hook composes with a supplied target without redefining it. `Directory.Build.props` and `Directory.Build.targets` each discover the nearest matching file by walking upward from the project. A nested file can explicitly import its parent to compose the two. [SDK imports](https://learn.microsoft.com/en-us/visualstudio/msbuild/how-to-use-project-sdk) · [Directory import order](https://learn.microsoft.com/en-us/visualstudio/msbuild/customize-by-directory) · [Target extension points](https://learn.microsoft.com/en-us/visualstudio/msbuild/how-to-extend-the-visual-studio-build-process)

Relative item includes in an import usually belong to the consuming project directory. `Import Project="…"` and a relative `UsingTask AssemblyFile="…"` use the file that declares them. `$(MSBuildThisFileDirectory)` roots arbitrary paths in the current imported file, including an adjacent tool passed as a task argument. `%(DefiningProjectFullPath)` identifies the file that declared an item. A package can use these separate coordinates to read bundled tools and consumer data in the same target. [Reserved properties](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-reserved-and-well-known-properties) · [Imports](https://learn.microsoft.com/en-us/visualstudio/msbuild/import-element-msbuild) · [UsingTask](https://learn.microsoft.com/en-us/visualstudio/msbuild/usingtask-element-msbuild) · [Well-known item metadata](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-well-known-item-metadata)

`Condition` has its own grammar. String equality is case-insensitive, relational version operands follow `System.Version`, and a missing property expands to the empty string. Quote operands that may expand empty and parenthesize combinations of `And` and `Or`. `[MSBuild]::VersionEquals` and its ordering counterparts treat omitted components as zero and ignore prerelease and build suffixes. Use `[MSBuild]::IsTargetFrameworkCompatible` where compatibility depends on framework family and platform. Property-function chains can pass a typed intermediate value to a member before final string expansion. `NormalizePath` returns a normalized full path, while `NormalizeDirectory` also supplies a trailing separator. Files read during evaluation can affect graph shape. Files produced during execution arrive after graph discovery. [Condition grammar](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-conditions) · [Property and version functions](https://learn.microsoft.com/en-us/visualstudio/msbuild/property-functions)

## Item identity, projection and overlay precedence

An item vector is an ordered collection of item specifications and metadata. Repeated specifications can carry different rows of metadata. Choose the equivalence relation at the operation that uses it. Source path, destination path and destination name in a case-sensitive package namespace can produce different matches.

```xml
<ItemGroup>
  <Asset Include="Assets/**/*" Exclude="Assets/**/*.draft">
    <Destination>%(RecursiveDir)%(Filename)%(Extension)</Destination>
  </Asset>
  <BrandAsset Include="Brand/**/*">
    <Destination>%(RecursiveDir)%(Filename)%(Extension)</Destination>
  </BrandAsset>
  <Asset Remove="@(BrandAsset)" MatchOnMetadata="Destination"
         MatchOnMetadataOptions="PathLike" />
  <SelectedAsset Include="@(Asset);@(BrandAsset)" />
</ItemGroup>
```

`Assets/dark/logo.svg` and `Brand/dark/logo.svg` share a destination. The removal subtracts base rows whose destination appears in the overlay. Duplicates within either surviving set remain, so an archive writer receives the underlying multiplicity unless the project chooses a separate uniqueness rule. `MatchOnMetadata` can use multiple metadata names as a composite key. `PathLike` normalizes separators, relative paths and lexical path segments. `CaseSensitive` compares spelling directly. [Metadata matching](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-items#matchonmetadata-attribute) · [SDK overlay implementation](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Tasks/Microsoft.Common.CurrentVersion.targets)

| Operation | Result |
|---|---|
| `Include` with `Exclude` | Add the candidates from one inclusion after subtracting its exclusions |
| `Remove` with `MatchOnMetadata` | Subtract existing members using selected metadata in place of item specification |
| `Update` | Change metadata on existing evaluation-time items that match the specification |
| `@(Asset->WithMetadataValue('Kind','icon'))` | Retain matching items and metadata. `WithoutMetadataValue` and `HasMetadata` distinguish rejection by value from presence. |
| `@(Asset->'%(Destination)')` | Transform the item specification and retain copied metadata on item-to-item expansion |
| `@(Asset->Metadata('Destination')->DistinctWithCase())` | Project destination values and collapse equal item specifications with a case-sensitive comparison |
| `KeepMetadata`, `RemoveMetadata`, `KeepDuplicates` | Control metadata and duplicate membership when copying items inside a target |

`%(Identity)` is the item specification, `%(FullPath)` is its rooted file path, and `%(RecursiveDir)` carries the portion matched by `**`. A task parameter declared `ITaskItem[]` receives items and metadata when bound directly to a vector. Interpolating a vector with a custom separator or routing it through a scalar property instead selects a text representation. Escaped `%3B` can survive an item-list split as a literal semicolon. Unescaping before the split alters vector cardinality. `ITaskItem2.EvaluatedIncludeEscaped` and `GetMetadataValueEscaped` preserve the wire spelling, and `SetMetadataValueLiteral` accepts an unescaped value. [Item functions](https://learn.microsoft.com/en-us/visualstudio/msbuild/item-functions) · [Transforms](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-transforms) · [Escaping](https://learn.microsoft.com/en-us/visualstudio/msbuild/how-to-escape-special-characters-in-msbuild) · [ITaskItem2](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Framework/ITaskItem2.cs)

## Target ordering, return values and failure

A project collects `InitialTargets` during import traversal. The explicit request selects entry targets, or MSBuild uses `DefaultTargets` and ultimately the first declared target. For each selected target, the engine evaluates its `Condition`, expands and visits `DependsOnTargets` in list order, runs applicable `BeforeTargets`, performs dependency analysis and runs or infers the body, then visits `AfterTargets`. A false target condition suppresses dependencies and body effects. Attached hooks can still run, so they own their applicability conditions. If a later request reaches a condition-skipped target, MSBuild can reevaluate the condition against changed state. Scalar metadata belongs in the target's batchable inputs and outputs or a task condition. A target `Condition` rejects naked metadata outside transforms. [Target order](https://learn.microsoft.com/en-us/visualstudio/msbuild/target-build-order) · [Target dependency expansion](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/Components/RequestBuilder/TargetEntry.cs#L344-L425)

`DependsOnTargets` expresses required target order. When a hook attaches to multiple targets, later visits reuse its completed result. A dependency target communicates through shared instance state. The `CallTarget` task runs its callee in a separate scope and exposes its outputs through `TargetOutputs`. Callee property and item mutations stay in that separate scope. The intrinsic `MSBuild` task uses a project configuration and returns the results of explicitly requested targets. [Target order](https://learn.microsoft.com/en-us/visualstudio/msbuild/target-build-order) · [CallTarget](https://learn.microsoft.com/en-us/visualstudio/msbuild/calltarget-task) · [MSBuild task](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-task)

`Outputs` specifies files for incremental scheduling. `Returns` specifies items for callers. The legacy `Outputs` fallback applies to a target only when its project file declares no `Returns` attributes. An explicit empty `Returns=""` returns no items. MSBuild captures return items when the target completes, so an `AfterTargets` hook can change later instance state without changing the completed result. `KeepDuplicateOutputs="true"` controls multiplicity when collecting results. [Target element](https://learn.microsoft.com/en-us/visualstudio/msbuild/target-element-msbuild) · [Return collection](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/Components/RequestBuilder/TargetEntry.cs#L610-L686)

`ContinueOnError="ErrorAndStop"` stops normal execution and allows the target’s final `OnError` elements to dispatch error targets. `ErrorAndContinue` keeps errors and continues work. `WarnAndContinue` converts task errors to warnings and continues. Continuation policies govern scheduling and reporting. File writes and state changes that already occurred retain their effects, so an artifact produced in steps needs a coherent publication boundary when later consumers depend on its completeness. [OnError](https://learn.microsoft.com/en-us/visualstudio/msbuild/onerror-element-msbuild) · [ContinueOnError](https://learn.microsoft.com/en-us/visualstudio/msbuild/how-to-ignore-errors-in-tasks)

## Batching, correlation and output inference

A scalar metadata reference outside a transform can batch the element that owns it. A task containing both `@(SelectedAsset)` and `%(SelectedAsset.Culture)` runs per distinct culture with a restricted vector in each invocation. The target’s batchable attributes are `Inputs`, `Outputs` and `Returns`. A scalar reference there associates one body and one dependency analysis with each bucket. Metadata bound inside `@(SelectedAsset->'%(Culture)')` projects each item without introducing that batching boundary. Batches start from independent lookup scopes and merge their effects after execution. Item production can accumulate across scopes. A property that every bucket updates starts from the same pre-batch value each time. [Batching scopes](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-batching) · [Target execution](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/Components/RequestBuilder/TargetEntry.cs#L430-L609)

```xml
<Target Name="StageAssets"
        Inputs="@(SelectedAsset)"
        Outputs="@(SelectedAsset->'$(IntermediateOutputPath)bundle/%(Destination)')"
        Returns="@(StagedAsset)">
  <Copy SourceFiles="@(SelectedAsset)"
        DestinationFiles="@(SelectedAsset->'$(IntermediateOutputPath)bundle/%(Destination)')" />
  <ItemGroup>
    <StagedAsset Include="@(SelectedAsset->'$(IntermediateOutputPath)bundle/%(Destination)')" />
    <FileWrites Include="@(StagedAsset)" />
  </ItemGroup>
</Target>
```

An untransformed input vector and a transform of that vector in `Outputs` expose a file correspondence. The engine can execute the target for stale items and infer the item effects of the up-to-date subset. It handles a discrete `bundle.zip` as a shared output and compares it against all inputs. A transform in `Inputs` is treated as discrete even if both sides name the same vector. Appending a tool binary or options manifest to the `Inputs` expression, as a separate input alongside the correlated vector, lets a newer shared input invalidate all outputs. A culture archive can use `Outputs="$(IntermediateOutputPath)bundle/%(SelectedAsset.Culture).zip"` to give each culture its own all-inputs-to-one-output relation. [Incremental target analysis](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/Components/RequestBuilder/TargetUpToDateChecker.cs#L155-L241) · [Transforms](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-transforms)

Output inference reconstructs declarative item and property effects and can bind an `Output` from a matching task input parameter. The copy body declares `StagedAsset` by projection, so the same return contract holds on both execution paths. A task that opens an archive to discover entries needs a durable manifest and a reader reachable on incremental builds, since arbitrary outputs of `Execute` are unavailable during inference. A false target condition or a declared input or output vector that expands to an empty file set can skip the body without inference. With neither file specification, a reached target executes once for the configuration. [Output inference](https://learn.microsoft.com/en-us/visualstudio/msbuild/incremental-builds) · [Empty-vector analysis](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/Components/RequestBuilder/TargetUpToDateChecker.cs#L455-L514)

Timestamp comparison sees current membership. Removing a source removes its old destination from the comparison, and a removed overlay can reveal an older base file while leaving a newer overlay output on disk. An ordered manifest of source-to-destination pairs and options can represent the transition. `WriteLinesToFile Overwrite="true" WriteOnlyWhenDifferent="true"` leaves its timestamp stable for unchanged content. A coarse rebuild can replace an owned staging directory on a manifest change. A selective build can compare the previous manifest with the current mapping and invalidate changed pairs and remove orphaned paths. `FileWrites` participates in the common targets’ clean accounting when integrated into their build and clean chain. [WriteLinesToFile](https://learn.microsoft.com/en-us/visualstudio/msbuild/writelinestofile-task) · [Common targets’ file-write accounting](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Tasks/Microsoft.Common.CurrentVersion.targets)

## Configuration identity, references and graph scheduling

A build request asks for targets in a configuration identified by project path, tools version and global properties. Equivalent configurations share a mutable `ProjectInstance` and cached target results. If one caller asks for `Build` and another asks for `AddGeneratedSources;Build`, the first completed `Build` result can satisfy both. Adding generated sources as a declared dependency of compilation gives the transformation one meaning per configuration. Where callers intentionally need different bytes, a global configuration dimension and disjoint output paths express that variation. [Multi-request target crosstalk](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/Multi-request-Target-Crosstalk.md)

The common targets implement the `ProjectReference` protocol around the intrinsic `MSBuild` task. `GetTargetFrameworks` exposes candidate frameworks, framework and platform monikers, and metadata including `HasSingleTargetFramework` and `IsRidAgnostic`. `GetReferenceNearestTargetFrameworkTask` selects a compatible framework where needed. `ResolveProjectReferences` requests outputs according to the build context. With `ReferenceOutputAssembly="false"`, the reference can still build while its assembly stays out of compiler references. `OutputItemType="Analyzer"` can route the returned assembly to `Analyzer` items instead. [ProjectReference protocol](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/ProjectReference-Protocol.md) · [Common item metadata](https://learn.microsoft.com/en-us/visualstudio/msbuild/common-msbuild-project-items)

| Control | Request effect |
|---|---|
| `MSBuild Properties` and project-item `Properties` | Set properties for the group. An item’s `Properties` replaces that task-level map. |
| Project-item `AdditionalProperties` | Add or override individual settings for one project in the same invocation |
| `ProjectReference GlobalPropertiesToRemove` and `MSBuild RemoveProperties` | Discard inherited dimensions when constructing child requests through their respective protocols |
| `SetConfiguration`, `SetPlatform`, `SetTargetFramework` | Supply configuration assignments through the common project-reference protocol |
| `InnerBuildProperty` and `InnerBuildPropertyValues` | Name the varying global property and the property containing its values. The .NET SDK uses `TargetFramework` and `TargetFrameworks`. |

A multi-targeting outer instance coordinates inner instances keyed by framework, while an inner instance performs framework-specific work. If explicit and outer-expanded references reach the same inner configuration, the 18.13.1 engine preserves direct-reference metadata and merges required targets. An unnecessary `SetTargetFramework` on a single-targeting project can create a second configuration because the global-property map differs even when the effective framework and output paths coincide. [MSBuild task parameters](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-task) · [Cross-targeting targets](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Tasks/Microsoft.Common.CrossTargeting.targets) · [Inner-build edge merge](https://github.com/dotnet/msbuild/pull/14395)

```xml
<ItemGroup>
  <ProjectReference Include="Catalogs/Europe.proj" AdditionalProperties="Locale=fr-CA" />
  <ProjectReference Include="Catalogs/Asia.proj" AdditionalProperties="Locale=ja-JP" />
  <ProjectReferenceTargets Include="CollectBundles" Targets="StageAssets" />
</ItemGroup>

<Target Name="CollectBundles" Returns="@(Bundle)">
  <MSBuild Projects="@(ProjectReference)" Targets="StageAssets" BuildInParallel="true">
    <Output TaskParameter="TargetOutputs" ItemName="Bundle" />
  </MSBuild>
</Target>
```

For single-targeting children, the evaluated `ProjectReference` items declare graph edges and `ProjectReferenceTargets` maps `CollectBundles` to `StageAssets` on those edges. A multi-targeting protocol can declare separate outer-build mappings with `OuterBuild="true"` and inner-build mappings without it. `.default` resolves against each child’s own default targets. Static graph target propagation combines per-node target lists before scheduling. An explicit `DependsOnTargets` relationship still owns ordering between targets when the combined list contains independent requests. Runtime-generated references or target names outside that mapping can fall back to just-in-time scheduling in nonisolated builds. [Static graph protocol and isolation](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/static-graph.md) · [Project interpretation](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/Graph/ProjectInterpretation.cs)

`BuildInParallel` submits a group of project requests within one task batch. Replacing item-local `AdditionalProperties` with `Properties="Locale=%(ProjectReference.Locale)"` makes scalar metadata split the task into successive invocations and reduces the work visible to the scheduler. `-maxCpuCount` caps the available nodes. `-graphBuild` discovers work before executing target bodies. In a strict isolated graph build, requests to other projects must find matching target results. `-inputResultsCaches` and `-outputResultsCache` carry result records, including artifact paths and metadata. The caller or a project cache plugin owns artifact restoration. A `ProjectCachePluginBase` can return target results or proxy target mappings for a cache hit. Spawning another MSBuild process through a command line creates an independent scheduler. [Parallel builds](https://learn.microsoft.com/en-us/visualstudio/msbuild/building-multiple-projects-in-parallel-with-msbuild) · [Command-line switches](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-command-line-reference) · [Project cache protocol](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/project-cache.md)

### Artifact and restore path ownership

Different project configurations can still write the same physical file. With `UseArtifactsOutput`, `ArtifactsProjectName` supplies the project directory and `ArtifactsPivots` partitions build outputs. The SDK derives the usual pivot from configuration, framework for multi-targeted inner builds and runtime identifier under its own conditions. An explicit pivot replaces that derivation. Select artifact layout early enough for SDK props to place project extensions and NuGet-generated imports. `MSBuildProjectExtensionsPath` holds restore artifacts such as `project.assets.json`, while `IntermediateOutputPath` can partition compiler artifacts by configuration. A custom dimension that changes the package graph needs separate restore state when both graphs must coexist. A dimension that changes generated source must partition compiler intermediates and the final binary. A suffix on `PublishDir` governs only published files. [Artifacts output layout](https://learn.microsoft.com/en-us/dotnet/core/sdk/artifacts-output) · [SDK path derivation](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/sdk/src/Tasks/Microsoft.NET.Build.Tasks/targets/Microsoft.NET.DefaultOutputPaths.targets) · [Early artifact layout](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/sdk/src/Tasks/Microsoft.NET.Build.Tasks/targets/Microsoft.NET.DefaultArtifactsPath.props)

## Task binding, runtime selection and concurrency

`UsingTask` registers an implementation. The first applicable declaration wins, with one `Override="true"` permitted per name. `AssemblyFile` binds by location, `AssemblyName` by assembly identity, and `TaskFactory` delegates construction. `Runtime` and `Architecture` constrain the eligible host, independently of the consumer project’s target framework and platform. A Framework MSBuild process can route `Runtime="NET"` tasks through `TaskFactory="TaskHostFactory"`. In recent hosts, a worker that cannot resolve the .NET task property type preserves supported scalar or array expansion shapes and delegates final conversion to the compatible host. This depends on the negotiated task parameter protocol. [UsingTask](https://learn.microsoft.com/en-us/visualstudio/msbuild/usingtask-element-msbuild) · [Cross-runtime task hosting](https://learn.microsoft.com/en-us/dotnet/core/whats-new/dotnet-10/sdk#use-net-msbuild-tasks-with-net-framework-msbuild) · [Cross-runtime parameter binding](https://github.com/dotnet/msbuild/pull/14913)

An `ITask` exposes public parameter properties, `Execute()`, `BuildEngine` and `HostObject`. `[Required]` participates in input binding and `[Output]` permits XML output collection. An `<Output>` chooses `ItemName` or `PropertyName`, with the former retaining item metadata for item results. Newer binders accept `AbsolutePath`, `FileInfo`, `DirectoryInfo` and generic `ITaskItem<T>` over supported path or directly parsed scalar types. `ITaskItem<T>.Value` is parsed from the item specification, while metadata remains accessible through `ITaskItem2`. MSBuild roots relative path values against `TaskEnvironment` at binding time. `AbsolutePath.GetCanonicalForm()` additionally resolves lexical components such as `..`. Both operations are distinct from filesystem identity. [Typed task parameters](https://github.com/dotnet/core/blob/main/release-notes/11.0/preview/preview7/msbuild.md#typed-task-parameters-absolutepath-fileinfo-directoryinfo-itaskitemt) · [Engine parameter conversion](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/TaskExecutionHost/TaskExecutionHost.cs#L978-L1054) · [Absolute paths](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/multithreading/thread-safe-tasks.md#path-handling)

```csharp
using System;
using System.IO;
using System.Linq;
using Microsoft.Build.Framework;

[MSBuildMultiThreadableTask]
public sealed class ReadCatalogKeys : Microsoft.Build.Utilities.Task
{
    [Required]
    public ITaskItem<FileInfo>[] Manifests { get; set; } = [];

    [Output]
    public string[] Keys { get; private set; } = [];

    public override bool Execute()
    {
        Keys = [.. Manifests
            .SelectMany(manifest => File.ReadLines(manifest.Value.FullName)
                .Select(key => $"{manifest.GetMetadata("Catalog")}/{key}"))
            .Distinct(StringComparer.Ordinal)
            .Order(StringComparer.Ordinal)];
        return true;
    }
}
```

The engine binds each input file to a rooted value and preserves its `Catalog` qualifier. The task owns file reads and returns a deterministic vector of qualified keys. The caller can consume that vector as items or flatten it into a property. The keys depend on file contents, so a target with timestamp skipping needs a persisted result if later targets need the keys after inference.

`-mt` runs project nodes on threads of one MSBuild process, subject to host support. `[MSBuildMultiThreadableTask]` opts the concrete type into in-process routing when runtime and architecture also match. Unannotated tasks go to a TaskHost sidecar. `IMultiThreadableTask` receives `TaskEnvironment` for path rooting, task-local variables and `ProcessStartInfo` construction. The engine can use a public single-parameter `TaskEnvironment` constructor when initialization needs the environment. A task that already receives rooted inputs and avoids ambient process state can use the routing attribute alone. A Roslyn inline task declared as `Code Type="Class"` can declare the attribute on its concrete type. Generated `Fragment` and `Method` tasks use isolated hosting. `IBuildEngine4` registered objects can be shared across in-process thread nodes, while different host processes have separate caches. Treat cached values as optional, concurrency-safe reuse. [Multithreaded execution](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/multithreading/multithreaded-msbuild.md) · [Task routing and environment](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/multithreading/thread-safe-tasks.md) · [TaskHost lifetime](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/multithreading/taskhost-threading.md)

### Hosted evaluation and task registration

`ProjectRootElement` represents editable project XML. `Project` represents its evaluated design-time model. `ProjectInstance` supplies execution state to `BuildManager` through `BuildRequestData`. Graph builds use `ProjectGraph` and `GraphBuildRequestData`. `ProjectOptions.EvaluationStage` lets a read-only `ProjectInstance` caller stop after properties, item definitions, items or task registration. Access requiring a later stage raises an error. Under change wave 18.10, `-getProperty` and `-getItem` without an explicit target use the relevant partial evaluation stage. `-getTargetResult` evaluates and executes the requested targets, and a property or item query in the same invocation observes post-target state. `-preprocess` shows import order and source boundaries. `-profileEvaluation` attributes evaluation time to elements. [Evaluation query implementation](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/MSBuild/XMake.cs#L1157-L1194) · [Evaluation object model](https://learn.microsoft.com/en-us/dotnet/api/microsoft.build.evaluation) · [Command-line switches](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-command-line-reference)

The snapshot implements host registration for trimmed and Native AOT execution. `SdkResolver.Register` supplies resolver instances, `Task.RegisterTask` supplies a task type or factory by invocation name, and `TaskItem.RegisterTaskParameterValueType<T>` or `RegisterTaskParameterItemType<T>` roots corresponding parameter types. A host-registered task name precedes `UsingTask` lookup and bypasses runtime and architecture selection through that table. Factory registration avoids reflective assembly discovery. Parameter binding can still require preservation of public properties. These contracts let a host execute a finite set of statically referenced tasks under trimming. [Resolver registration](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/sdk-resolver-host-registration-api.md) · [Task class registration](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/task-class-registration-api.md) · [Parameter type registration](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/specs/task-parameter-type-registration-api.md)

## Restore, compiler and publish protocols

Restore resolves the applicable framework and RID graphs and writes the assets file and generated NuGet imports for subsequent evaluation. Any reference that causes a package’s own build logic to be imported must exist before that import. The CLI `-restore` invocation schedules a restore evaluation before the requested build. `-restoreProperty` replaces the `-property` map for that restore evaluation. `RestoreUseStaticGraphEvaluation` changes how NuGet collects evaluated dependencies, independently of its dependency resolution algorithm and execution-time graph scheduling. [MSBuild restore behavior](https://learn.microsoft.com/en-us/nuget/reference/msbuild-targets#restore-target) · [Generated imports](https://learn.microsoft.com/en-us/nuget/concepts/msbuild-props-and-targets) · [Global restore properties](https://learn.microsoft.com/en-us/visualstudio/msbuild/msbuild-command-line-reference)

| Boundary | Declaration | Consequence |
|---|---|---|
| Dependency requirements | `PackageVersion`, `VersionOverride` | The nearest `Directory.Packages.props` supplies central versions. An enabled override supplies a version for one reference. |
| Local use and propagation | `IncludeAssets`, `ExcludeAssets`, `PrivateAssets` | Local asset selection and downstream flow are separate. A private analyzer can run in its declaring project. |
| Package build logic | `build/`, `buildMultiTargeting/`, `buildTransitive/` | The package can target ordinary build evaluation, cross-targeting outer builds or transitive consumers. Framework-specific work requires the inner context. |
| Compile and runtime assets | `ref/<tfm>`, `lib/<tfm>`, `runtimes/<rid>` | Restore can choose reference assemblies for compilation and different managed or native files for deployment. |
| Pack extensions | `TargetsForTfmSpecificBuildOutput`, `TargetsForTfmSpecificContentInPackage` | Per-framework build output adds `BuildOutputInPackage` items. Framework-specific content adds `TfmSpecificPackageFile` items with package paths. |
| Copy and publish | `CopyToOutputDirectory`, `CopyToPublishDirectory`, `ResolvedFileToPublish.RelativePath` | Build and publish select separate file sets. Collisions become visible after projection to publish destination. |

[Central package management](https://learn.microsoft.com/en-us/nuget/consume-packages/central-package-management) · [PackageReference asset flow](https://learn.microsoft.com/en-us/nuget/consume-packages/package-references-in-project-files) · [NuGet pack extension points](https://learn.microsoft.com/en-us/nuget/reference/msbuild-targets#advanced-extension-points-to-create-customized-package) · [SDK item metadata](https://learn.microsoft.com/en-us/dotnet/core/project-sdk/msbuild-props)

```xml
<ItemGroup>
  <AdditionalFiles Include="Schemas/**/*.schema" Dialect="compact" />
  <CompilerVisibleProperty Include="RootNamespace" />
  <CompilerVisibleItemMetadata Include="AdditionalFiles" MetadataName="Dialect" />
</ItemGroup>
```

The compiler targets serialize `build_property.RootNamespace` into global analyzer configuration and `build_metadata.AdditionalFiles.Dialect` into the options for each `AdditionalText`. The interface carries text and file identity. An incremental generator can project each file and its options into an equatable semantic record before aggregating with `Collect()`. Parsing before aggregation preserves per-file invalidation, while whole-set operations belong downstream of the aggregate. Generator assemblies run in the compiler’s load context, so their runtime dependencies need delivery alongside the analyzer independently of application references. A target generating compiler inputs must finish before the consuming target captures its arguments, including in the applicable design-time build. [Compiler-visible metadata](https://github.com/dotnet/roslyn/blob/main/docs/features/source-generators.cookbook.md) · [Incremental pipelines](https://github.com/dotnet/roslyn/blob/main/docs/features/incremental-generators.md) · [Compiler targets](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/roslyn/src/Compilers/Core/MSBuildTask/Microsoft.Managed.Core.targets)

Publishing transforms resolved assets into output paths. `PreserveNewest` uses source and destination timestamps, while `IfDifferent` can also replace a destination changed after the source. File selection, destination conflict detection and single-file bundling are distinct operations. `ExcludeFromSingleFile` can keep a publish item loose while the remaining assets are bundled. Trimming and Native AOT require a sufficiently explicit reachability model, while ReadyToRun precompiles methods and keeps a managed runtime fallback. A concrete RID supplies runtime asset selection. Unbounded dynamic assembly discovery still depends on a runtime mechanism incompatible with Native AOT. An equivalent generated registry can bound the dependency set in code. [Publish targets](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/sdk/src/Tasks/Microsoft.NET.Build.Tasks/targets/Microsoft.NET.Publish.targets) · [Single-file deployment](https://learn.microsoft.com/en-us/dotnet/core/deploying/single-file/overview) · [ReadyToRun](https://learn.microsoft.com/en-us/dotnet/core/deploying/ready-to-run) · [Native AOT](https://learn.microsoft.com/en-us/dotnet/core/deploying/native-aot/)

## December 2026 engine features and proposals

| Status | Capability |
|---|---|
| Tagged engine release | MSBuild 18.13.1, published December 10, includes inner-build edge merging, cross-runtime task parameter binding and logger-scoped binlog filtering. |
| .NET 12 alpha source snapshot | December 18 daily SDK `12.0.100-alpha.1.26618.118` corresponds to revision `3a82b491c58a`, whose MSBuild version prefix is `18.15.0`. The snapshot contains the newer task hosting and partial evaluation APIs, with change waves governing specific behaviors. |
| Experimental engine mode | `-precompute` sets `BuildParameters.Precompute`, marked `Experimental("MSBUILD_PRECOMPUTE")` in the snapshot. |
| Open implementation work | `UsingTask DefaultPhase`, per-operation `MSBuildPhase`, and serializable precompute graph construction are under development in separate proposals. |

[Tagged 18.13.1 release](https://github.com/dotnet/msbuild/releases/tag/v18.13.1) · [Daily SDK version and source commit](https://ci.dot.net/public/Sdk/12.0.100-alpha.1.26618.118/productCommit-linux-x64.json) · [Engine version prefix](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/eng/Versions.props) · [Precompute API](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/src/Build/BackEnd/BuildManager/BuildParameters.cs#L592-L604)

**SDK and resolver versions.** The `sdk` entry in `global.json` selects the .NET SDK. `allowPrerelease` controls eligibility, `rollForward: disable` requires the exact SDK and `latestFeature` permits higher feature bands within the selected major and minor. CLI discovery starts at the working directory. The project SDK resolver uses the solution directory, the project directory or the working directory according to available context. A version on `Sdk` or an entry in `global.json` under `msbuild-sdks` can separately version NuGet-resolved project SDK imports. One version of a given project SDK applies per build. [global.json selection](https://learn.microsoft.com/en-us/dotnet/core/tools/global-json) · [Project SDK resolution](https://learn.microsoft.com/en-us/visualstudio/msbuild/how-to-use-project-sdk#how-project-sdks-are-resolved)

**Evaluation filesystem in wave 18.15.** `@(Item->Exists())`, `Exists()` conditions and selected file and directory property functions consult the evaluation context’s filesystem. A host can supply that filesystem with `EvaluationContext.Create`. Shared contexts cache existence results, so evaluating again with the same context can miss a newly created path. Under `-mt`, current-directory-dependent property functions root relative paths in the project’s thread working directory. `MSBUILDDISABLEFEATURESFROMVERSION` disables behaviors from the specified wave onward where the engine still carries their earlier implementations. [Change wave 18.15 source record](https://github.com/dotnet/dotnet/blob/3a82b491c58a94aa5d40387b47f3256d24f0f79d/src/msbuild/documentation/wiki/ChangeWaves.md#1815)

**Binary log filtering.** `'-bl:build.binlog;Exclude=Message;ProjectImports=None'` combines an exact record-kind exclusion with an independent import-content setting. Lifecycle records have protection, and evaluation start and finish records are filtered as a pair. Logger exclusions apply to the named binary logger for live builds or replay. `BinaryLogReplayEventSource.EventFilter` filters the event stream before it reaches all subscribers, so it affects an unfiltered companion logger as well. [Binary logger filtering](https://github.com/dotnet/msbuild/pull/14693)

**Precompute and deferred data.** The proposed model separates operations needed to construct a compute graph from operations captured for later execution. The parser proposal retains `DefaultPhase` on task declarations and `MSBuildPhase` expressions on invocations and in-target item and property declarations. A `Compute` operation can consume previously determined inputs or values produced by earlier compute operations. A precompute operation reading a deferred property or item reverses that dependency and cannot determine its value while constructing the graph. A separate draft describes classifying tasks without loading assemblies that the build has yet to produce. The open proposals describe intended semantics beyond the snapshot’s experimental switch. [Phase parsing](https://github.com/dotnet/msbuild/pull/15768) · [Deferred properties and items](https://github.com/dotnet/msbuild/pull/15834) · [Precompute graph proposal](https://github.com/dotnet/msbuild/pull/15893)
