# [CSHARP]

Assembly taxonomy, SDK-style project layout, namespace parity, error isolation, and MSBuild 18 checks for `libs/dotnet/`.

## [01]-[TAXONOMY]

.NET libraries use 2-level paths, `libs/dotnet/<category>/<AssemblyName>/`, matching solution folders in `Workspace.slnx`. Category folders stamp NuGet `<PackageTags>` automatically in `libs/dotnet/Directory.Build.props`.

| [INDEX] | [CATEGORY]      | [ASSEMBLIES]                                            | [BOUNDARY]                                       |
| :-----: | :-------------- | :------------------------------------------------------ | :----------------------------------------------- |
|  [01]   | `data`          | `Rasm.Errors`                                           | Domain fault contracts (`IFaultReason`, `Fault`) |
|  [02]   | `drawing`       | `Rasm.Drafting`                                         | 2D technical drafting, sheets, annotations       |
|  [03]   | `geometry`      | `Rasm.Geometry`                                         | Host-agnostic computational geometry             |
|  [04]   | `graphics`      | `Rasm.Imaging`, `Rasm.Metal`                            | Scene-linear pixel pipelines, Metal 4 bindings   |
|  [05]   | `observability` | `Rasm.Telemetry`                                        | Structured logging, NLog, OpenTelemetry          |
|  [06]   | `rhino`         | `Rasm.Rhino`, `Rasm.Rhino.Modeling`, `Rasm.Grasshopper` | Rhino 9.2+ and Grasshopper 2 SDKs                |
|  [07]   | `system`        | `Rasm.Hosting`                                          | Process bootstrap and application hosting        |
|  [08]   | `ui`            | `Rasm.UI`, `Rasm.UI.Eto`                                | Pure Skia UI primitives and Eto host bindings    |

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`), banning mechanism buckets (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`):
- `libs/dotnet/runtime/` retires; its projects move to `data/Rasm.Errors`, `observability/Rasm.Telemetry`, and `system/Rasm.Hosting`
- Pure libraries (`Rasm.Geometry`, `Rasm.Drafting`, `Rasm.Imaging`, `Rasm.UI`, `Rasm.Rhino.Modeling`) reference zero-logging `data/Rasm.Errors`
- Build-time executables (`<OutputType>Exe</OutputType>`, `<IsPackable>false</IsPackable>`) belong in `products/developer/` or `tools/`

## [02]-[PROMOTION]

Assembly splits, folds, promotions, and renames follow host dependency boundaries, proven by `libs/dotnet/rhino/`:

| [INDEX] | [ACTION]           | [CONDITION]                                        | [EXAMPLE]                                                |
| :-----: | :----------------- | :------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Create category    | Assembly enters an unrepresented shared domain     | Fault extraction opens `data/`, never `runtime/`         |
|  [02]   | Split pure vs host | Core math or UI runs without a desktop toolkit     | `Rasm.UI` (Skia) vs `Rasm.UI.Eto` (Eto host)             |
|  [03]   | Split off host     | Modeling builds on host bindings without chrome    | `Rasm.Rhino` (host) vs `Rasm.Rhino.Modeling`             |
|  [04]   | Extract faults     | Logging package blocks pure libs sharing `Fault`   | `Rasm.Telemetry.Api` -> `data/Rasm.Errors`               |
|  [05]   | Fold thin project  | Single-file assembly has one consumer and no SDK   | Merge into owning assembly; dissolve single-file folders |
|  [06]   | Evict build CLI    | Project builds an `<OutputType>Exe</OutputType>`   | `Rasm.Rhino.Rui` -> `products/developer/`                |
|  [07]   | Rename misnomer    | File or folder uses `Types`, `Bases`, or `Runtime` | `Types.cs` -> `ValueAssistants.cs`                       |

## [03]-[PROJECT_LAYOUT]

`libs/dotnet/rhino/` defines the reference SDK-style layout for every .NET library:
- Project root holds `<AssemblyName>.csproj` and foundation files (`Errors.cs`, entry types); sibling clusters group into domain folders
- Every `.cs` file uses file-scoped namespaces (`namespace Rasm.Rhino.Display;`) matching exact folder path (`Namespace == Assembly + RelativeFolder`)
- `src/`, `internal/`, and barrel files stay banned; SDK-style implicit globbing compiles `.cs` files directly
- Central Package Management (`Directory.Packages.props`: `ManagePackageVersionsCentrally=true`, `RestoreLockedMode=true`) pins NuGet versions
- Root `Directory.Build.targets` injects conditional `<Using>` directives only when a project declares a direct `<PackageReference>`
- `buildTransitive/<AssemblyName>.{props,targets,globalconfig}` holds reusable build integration inside the owning library package
- Category `Directory.Build.props` sets shared host SDK flags (`libs/dotnet/rhino/Directory.Build.props` sets `<RhinoHost>true</RhinoHost>`)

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
└── Rasm.Grasshopper/
```

## [04]-[NAMING_AND_VISIBILITY]

Assembly, file, type, and member names follow Microsoft C# guidelines and `docs/Naming.md`:
- Assembly folders and `.csproj` names use `Rasm.<Domain>` or `Rasm.<Domain>.<Subdomain>` matching root namespace
- Filenames match their primary `PascalCase` type (`TexturePool.cs`, `PassEncoder.cs`)
- Type-bag filenames take domain nouns: `Types.cs` -> `ValueAssistants.cs`, `ShaderTypes.cs` -> `ShaderParameters.cs`
- Host base filenames take domain nouns: `Bases.cs` -> `CommandHosts.cs`, `PlugIns/Bases.cs` -> `PlugInHosts.cs`
- Execution and generic output filenames take domain nouns: `GraphRuntime.cs` -> `GraphExecution.cs`, `Products.cs` -> `Effects.cs`
- `public` exposes SDK contracts and `internal` hides assembly internals; `<InternalsVisibleTo>` targets test assemblies alone

## [05]-[ERRORS]

Domain failures follow one typed algebraic model across all assemblies:
- `libs/dotnet/data/Rasm.Errors` defines `IFaultReason`, `Fault<TReason>`, `Fault.Of`, and `Fault.Unless` with zero logging dependencies
- Every throwing assembly declares `Errors.cs` at project root with a `<Domain>Reason` type (`DraftingReason`, `GeometryReason`, `RhinoReason`)
- `observability/Rasm.Telemetry` owns `ErrorDiagnostics.cs` and maps `Fault<TReason>` to structured log and OTel records at host boundaries
- Control flow uses `Option<T>`, `Fin<T>`, `IO<T>`, and `switch` expressions in place of throwing and catching `ErrorException`

## [06]-[ENFORCEMENT]

Roslyn, MSBuild BuildCheck, and custom analyzers enforce layout, style, and purity as build errors:

| [INDEX] | [CHECKER]                         | [ENFORCED_INVARIANTS]                                                                               |
| :-----: | :-------------------------------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | `dotnet build` (MSBuild 18)       | `TreatWarningsAsErrors`, `MSBuildTreatWarningsAsErrors`, `BC0101`–`BC0108`, `BC0301`–`BC0302`       |
|  [02]   | `.editorconfig` & `.globalconfig` | `dotnet_analyzer_diagnostic.severity = error`, `IDE1006`, `IDE0130`, file-scoped namespaces         |
|  [03]   | `Rasm.Analyzers`                  | `RASM1001`–`RASM3117` (LanguageExt, Thinktecture, RhinoCommon, Eto, switches, single-reader)        |
|  [04]   | Roslyn analyzers                  | `AnalysisLevel=latest-all`, `Meziantou`, `ErrorProne.NET`, `Roslynator`, `Threading`                |
|  [05]   | `ast-grep`                        | LanguageExt, Mapperly, RhinoCommon, Thinktecture, syntax (`tools/ast-grep/rules/csharp/`)           |
|  [06]   | `nx conformance:check`            | Target rules to add: ban `runtime/`/`src/`/`internal/` and `Exe` in `libs/`, check `Workspace.slnx` |
