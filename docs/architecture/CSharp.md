# [CSHARP]

Assembly boundaries, SDK-style projects, typed failures, native bindings, and build checks for `libs/dotnet/`.

## [01]-[TAXONOMY]

.NET libraries use `libs/dotnet/<category>/<AssemblyName>/` and mirror those paths in [`Workspace.slnx`](../../Workspace.slnx). Library props derive NuGet `PackageTags` from the category folder.

| [INDEX] | [CATEGORY] | [PROJECTS]                                                                | [BOUNDARY]                              |
| :-----: | :--------- | :------------------------------------------------------------------------ | :-------------------------------------- |
|  [01]   | `drawing`  | `Rasm.Drafting`                                                           | Technical drafting and annotations      |
|  [02]   | `geometry` | `Rasm.Geometry`                                                           | Host-independent computational geometry |
|  [03]   | `graphics` | `Rasm.Imaging`, `Rasm.Metal`                                              | Pixel pipelines and Metal execution     |
|  [04]   | `rhino`    | `Rasm.Rhino`, `Rasm.Rhino.Modeling`, `Rasm.Grasshopper`, `Rasm.Rhino.Rui` | Rhino SDKs and toolbar generation       |
|  [05]   | `runtime`  | `Rasm.Hosting`, `Rasm.Telemetry.Api`, `Rasm.Telemetry`                    | Hosting, typed faults, and telemetry    |
|  [06]   | `ui`       | `Rasm.UI`, `Rasm.UI.Eto`                                                  | Skia UI primitives and Eto integration  |

## [02]-[PROMOTION]

- Keep host adapters in their own assemblies. `Rasm.UI.Eto` depends on `Rasm.UI`, and `Rasm.Rhino.Modeling` depends on `Rasm.Rhino`
- Fold a single-file assembly into its sole consumer when it owns no separate SDK boundary

## [03]-[PROJECT_LAYOUT]

Use the SDK-style layout in `libs/dotnet/rhino/`.

- Keep `<AssemblyName>.csproj` and foundation files at the project root. Use SDK default compile items for domain folders
- Use file-scoped namespaces derived from the assembly and relative folder for handwritten source (`namespace Rasm.Rhino.Display;`)
- `Directory.Packages.props` sets NuGet versions and `Directory.Build.props` enables locked restore
- [`Directory.Build.targets`](../../Directory.Build.targets) adds global usings for selected direct package and project references
- Place transitive MSBuild imports and their supporting files under `buildTransitive/` in the owning package
- Set shared host SDK properties in the category `Directory.Build.props`

```text
libs/dotnet/rhino/
├── Directory.Build.props       # Sets <RhinoHost>true</RhinoHost>
├── Rasm.Rhino/
│   ├── Rasm.Rhino.csproj
│   ├── buildTransitive/
│   ├── Errors.cs               # namespace Rasm.Rhino;
│   ├── Display/                # namespace Rasm.Rhino.Display;
│   ├── Document/               # namespace Rasm.Rhino.Document;
│   ├── Objects/                # namespace Rasm.Rhino.Objects;
│   └── Widgets/                # namespace Rasm.Rhino.Widgets;
├── Rasm.Rhino.Modeling/
├── Rasm.Rhino.Rui/
└── Rasm.Grasshopper/
```

Rhino app builds reference the toolbar writer with `ReferenceOutputAssembly="false"`. `BuildPlugInRui` runs it on the compiled plug-in and adds the `.rui` file to build and publish outputs.

## [04]-[NAMING_AND_VISIBILITY]

Assembly, file, type, and member names follow Microsoft C# guidelines and [Naming](../Naming.md).

- Assembly folders and `.csproj` names use `Rasm.<Domain>` or `Rasm.<Domain>.<Subdomain>` matching root namespace
- Name files for their primary `PascalCase` type (`TexturePool.cs`, `PassEncoder.cs`) and folders for their domain
- Use `public` for SDK contracts and `internal` for implementation. `Rasm.Rhino` grants internal access to modeling, the toolbar writer, and tests

## [05]-[ERRORS]

`Rasm.Telemetry.Api` defines `IFaultReason`, `Fault<TReason>`, `Fault.Of`, and `Fault.Unless`. Domain assemblies own their reason types (`DraftingReason`, `GeometryReason`, `RhinoReason`).

`ErrorDiagnostics` in the same project records LanguageExt errors through `ILogger` and `ActivitySource`. `Rasm.Telemetry` configures providers and exporters.

Use [C# functional design](../functional/CSharp.md) for composing failures and effects.

## [06]-[NATIVE_BINDINGS]

[`ClangSharp.targets`](../../.config/ClangSharp.targets) generates C# from `BindingHeader` items in the intermediate output directory. Headers found by Clang's dependency scan trigger regeneration.

- Declare ABI changes in C headers and use `BindingRemap` for layout-compatible managed types. Update callers against the generated bindings
- Rhino session and Metal denoiser creation compare the managed and native digests computed from the C interface headers
- `Native.cs` maps Rhino statuses to `Fin<T>`, scopes registrations to their originating session, and dispatches `Native.Call` on the UI thread
- `NativeLibrary` items declare Nx dependencies. MSBuild follows copy-local project references and selects native assets by SDK RID and preset
- `Rasm.Metal` generates shader types from headers. `EmbedMetalLibrary` enables shader compilation and embeds the `.metallib` resource

[Metal host suite](../../tests/libs/dotnet/graphics/Rasm.Metal/Rasm.Metal.Tests.csproj) needs an Apple silicon .NET SDK with the `macos` workload installed and the workload resolver enabled. The project evaluates as a source-free library when those conditions fail.

## [07]-[ENFORCEMENT]

Roslyn and MSBuild BuildCheck report C# and project configuration diagnostics as build errors.

| [INDEX] | [CHECKER]        | [SOURCE]                                                                                                       |
| :-----: | :--------------- | :------------------------------------------------------------------------------------------------------------- |
|  [01]   | `dotnet build`   | `Directory.Build.props` `TreatWarningsAsErrors` and `MSBuildTreatWarningsAsErrors`                             |
|  [02]   | BuildCheck       | `build_check.*` rows of `.editorconfig`                                                                        |
|  [03]   | Roslyn analyzers | `AnalysisLevel` in `Directory.Build.props`, `GlobalPackageReference` rows of `Directory.Packages.props`        |
|  [04]   | Code style       | `dotnet_analyzer_diagnostic.severity` in `.config/.globalconfig`, naming and namespace rows of `.editorconfig` |
|  [05]   | `Rasm.Analyzers` | Rules in `products/developer/roslyn/Rasm.Analyzers/`                                                           |
|  [06]   | `ast-grep`       | Rules in `tools/ast-grep/rules/csharp/`                                                                        |
