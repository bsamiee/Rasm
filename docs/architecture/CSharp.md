# [CSHARP]

Categories, assembly boundaries, and project layout of `libs/dotnet/`.

## [01]-[CATEGORIES]

Assemblies sit at `libs/dotnet/<category>/<AssemblyName>/` under these categories:

| [INDEX] | [CATEGORY] | [FIELD]                                          |
| :-----: | :--------- | :----------------------------------------------- |
|  [01]   | `drawing`  | Technical drafting and annotation                |
|  [02]   | `geometry` | Host-independent computational geometry          |
|  [03]   | `graphics` | Pixel pipelines and Metal execution              |
|  [04]   | `rhino`    | RhinoCommon and Grasshopper SDK adapters         |
|  [05]   | `runtime`  | Process hosting and telemetry                    |
|  [06]   | `ui`       | Skia interface primitives and their toolkit host |

## [02]-[ASSEMBLIES]

Libraries are SDK-style class libraries listed in [`Workspace.slnx`](../../Workspace.slnx):
- Assembly name, folder, project file, and root namespace take one `Rasm.<Domain>` or `Rasm.<Domain>.<Subdomain>` value
- `libs/dotnet/Directory.Build.props` makes every library packable and derives its NuGet `PackageTags` from its category folder
- Category `Directory.Build.props` files set properties every assembly of one host SDK shares
- Assemblies split where a part needs its own package reference, and the part's assembly extends its parent's name
- Executables and build-time tools sit in `products/`
- `public` marks SDK contracts, `internal` the rest, and `InternalsVisibleTo` names test projects and assemblies extending this one
- Each assembly declares its reason type in root `Errors.cs` over `Fault<TReason>` and `IFaultReason` from `Rasm.Telemetry.Api`

## [03]-[PROJECT_LAYOUT]

Projects compile SDK default items:
- Project roots hold the `.csproj`, `Errors.cs`, and foundation types domain folders read
- Domain folders add one namespace segment each
- `buildTransitive/` holds MSBuild props and targets a package imports into its consumers

## [04]-[ENFORCEMENT]

| [INDEX] | [CHECK]        | [REFUSES]                                           | [SOURCE]                                |
| :-----: | :------------- | :-------------------------------------------------- | :-------------------------------------- |
|  [01]   | `IDE0130`      | Namespace departing from its folder                 | `.config/dotnet/.globalconfig` severity |
|  [02]   | `tests-layout` | BenchmarkDotNet outside benchmark and support roots | `nx.json` `conformance.rules`           |
