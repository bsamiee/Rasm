# [DOTNET]

SDK, MSBuild, NuGet, and solution files of the C# projects Nx manages.

## [01]-[LAYOUT]

Files of the .NET workspace and the change each owns:

| [INDEX] | [PATH]                                                     | [OWNS]                                                                     |
| :-----: | :--------------------------------------------------------- | :------------------------------------------------------------------------- |
|  [01]   | `global.json`                                              | `dotnet test` runner mode alone, never an SDK                              |
|  [02]   | `NuGet.config`                                             | Feeds, package source mapping, push destination                            |
|  [03]   | `Workspace.slnx`                                           | Solution membership, folders, configuration mapping of hosted suites       |
|  [04]   | `Directory.Solution.props`                                 | Restore settings shared with projects through root props                   |
|  [05]   | `Directory.Build.props`                                    | Properties every project reads, runtime lines, runtime identifiers         |
|  [06]   | `Directory.Build.targets`                                  | SDK-result properties and items, native and downloaded files, imports      |
|  [07]   | `Directory.Packages.props`                                 | Central package switches and every package version                         |
|  [08]   | `.config/dotnet/.globalconfig`                             | Analyzer severities of every C# file                                       |
|  [09]   | `.editorconfig` `[*.{cs,csx}]` and path sections           | C# style options, line width, naming, severities of one path               |
|  [10]   | `.editorconfig` `[*.{csproj,props,targets}]`               | BuildCheck severities (`build_check.*`)                                    |
|  [11]   | `.config/dotnet/{ClangSharp,Records}.targets`              | Bindings of C headers, and typed records of their listing, made at build   |
|  [12]   | `.config/dotnet/ClangSharp.Native{Library,Resource}.cs`    | Library resolver, handles and calls of projects binding a `LibraryPath`    |
|  [13]   | `.config/dotnet/ClangSharp.Rewrites.sed`                   | C# corrections after ClangSharp generates bindings                         |
|  [14]   | `.config/dotnet/Records.jq`                                | Typed records and parameter writers from the native listing                |
|  [15]   | `.config/dotnet/workloads.json`                            | Workload manifest versions and SDK feature bands                           |
|  [16]   | `.config/dotnet/RoslynComponent.props`                     | Roslyn components: `netstandard2.0`, Roslyn references, no pinning         |
|  [17]   | `.config/dotnet/Analyzers.targets`                         | Taraz project references, fixes, and `Compile.Link` visibility             |
|  [18]   | `.config/dotnet/RhinoHost.targets`                         | Packages, internals and usings of projects Rhino loads                     |
|  [19]   | `.config/dotnet/Metal.targets`                             | Metal library compile, embed, and `AnalyzeMetal`                           |
|  [20]   | `Compiler Types` in root targets                           | `closed` and `union` types on frameworks older than `ToolTargetFramework`  |
|  [21]   | `.config/licenses/sixlabors.lic`                           | ImageSharp license `Rasm.Imaging` names in its project file                |
|  [22]   | `libs/dotnet/Directory.Build.props`                        | `LanguageExt.Core`, tags, packing, native headers, libraries and messages   |
|  [23]   | `libs/dotnet/Directory.Build.targets`                      | Exact versions among packages that bind C headers                          |
|  [24]   | `libs/dotnet/graphics/Directory.Build.props`               | Embedded metallib, image plans and shared records                          |
|  [25]   | `libs/dotnet/rhino/Directory.Build.props`                  | `RhinoHost`, the Rhino C library, its headers and renamed declarations     |
|  [26]   | `products/apps/rhino/Directory.Build.{props,targets}`      | Plug-ins: `.rhp`, publishable, license, macOS, toolbars, Yak folder        |
|  [27]   | `products/developer/roslyn/taraz/Directory.Build.*`        | Roslyn props, packability, linked engine, rule pages, package folders      |
|  [28]   | `tests/Directory.Build.{props,targets}`                    | Kind from name, Rhino host from folder, runner packages, launch, Verify    |
|  [29]   | `tests/benchmarks/dotnet/Directory.Build.props`            | Portable PDBs, settings of projects BenchmarkDotNet generates              |
|  [30]   | `tests/products/apps/rhino/Directory.Build.props`          | `SupportedPlatforms` of plug-in suites                                     |
|  [31]   | `tests/support/dotnet/Harness.props`                       | Shared references, fixtures and entry points, harness of a named host      |
|  [32]   | `tests/support/dotnet/RhinoHost/*.targets`                 | Suites inside Rhino, beside an installed Rhino, or on its assemblies alone |
|  [33]   | `tests/support/dotnet/MacOSHost/MacOSHost.{props,targets}` | App harness on macOS, unhosted library on other SDK hosts                  |
|  [34]   | `products/developer/rhino/Darbast/Sdk/`                    | Rhino MSBuild SDK: plug-in layout, icons, Yak manifest, `.rui` runner      |
|  [35]   | `products/developer/roslyn/taraz/*/Tables/`                | Embedded Taraz banned-symbol, argument, null-result, and member-role rows  |
|  [36]   | `products/developer/roslyn/taraz/*/AnalyzerReleases.*`     | Released and unreleased rules of each analyzer package                     |
|  [37]   | `<project>/<Name>.csproj`                                  | `Version`, `Description`, references, settings of one project              |
|  [38]   | `<project>/packages.lock.json`                             | Resolved package graph, written by restore alone                           |
|  [39]   | `products/developer/nx/dotnet/msbuild/`                    | `MsbuildAnalyzer`, run by `@rasm/nx-dotnet/msbuild` for both plugins       |
|  [40]   | `products/developer/nx/dotnet/`                            | `@rasm/nx-dotnet` plugin and executors                                     |
|  [41]   | `products/developer/nx/rhino/`                             | `@rasm/nx-rhino` plugin: Yak pack, install, push, registry versions        |

Placement rules:
- Properties every project reads go in root props, and properties or items reading SDK results or project items go in root targets
- Folder settings go in that folder's `Directory.Build.props` or `.targets`, which imports its parent through `GetPathOfFileAbove` first
- Properties root targets read from a nested `.targets` file go above that import
- Settings of one project go in its project file, and package versions go in `Directory.Packages.props` alone
- Severities of every C# file go in `.globalconfig`, severities of one path in an `.editorconfig` section naming that path
- Keep settings of one host or generator in `.config/dotnet/`. Nx keys a project by each file it imports
- Root targets import these files above their own items, which read the references a file adds
- ClangSharp loads for all projects. `EmbedMetalLibrary`, `RhinoHost` and `RecordForm` select Metal, Rhino and record generation respectively
- `MacOSDeploymentTarget` reads `.config/xcode/xcode.xcconfig` in projects that state `SupportedPlatforms`, host Rhino, compile Metal or target `-macos`
- `Metal.targets` reads `.config/metal.cfg` for each project that sets `EmbedMetalLibrary`
- Each Metal object tracks the headers its source includes. A change to the set of candidate headers rebuilds the library. `LinkMetal` links the current object list
- `ArtifactsPath` sends outputs to `.artifacts/dotnet/` (`bin`, `obj`, `publish`, `package`, `test`, `bench`, crash dumps)
- NuGet uses its per-user package folder. `FetchedResource` stores downloads under `dotnet/fetched/<sha256>` in local application data
- Use `docs/API.md` for public API design, and `docs/architecture/CSharp.md` for categories, assemblies, folders, and visibility
- Use `docs/dotnet/Rhino.md` for plug-in code, and `docs/dotnet/MSBuild.md` for the order MSBuild evaluates and runs in

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                         | [SUPPLIES]                                                                              |
| :-----: | :------------------------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | Forge `pkgs.local.dotnet-sdk`    | Daily SDK of the newest major and the ASP.NET Core runtime of Rhino's major             |
|  [02]   | Environment `dotnet`             | SDK, `yak`, Forge's patched ClangSharp, `resvg`, `svg_to_ico`                           |
|  [03]   | Environment `dotnet-diagnostics` | Crash dumps under `.artifacts/dotnet`, `dotnet-{dump,counters,stack,trace}`, `ilspycmd` |
|  [04]   | Forge `dotnet` row               | `DOTNET_ROOT`, `DOTNET_NOLOGO`, and MSBuild node reuse on Darwin                        |
|  [05]   | Environment `cpp`                | `clang++` binding targets probe                                                         |
|  [06]   | Environment `base`               | `CACHE_DIR`, `ARTIFACTS_DIR`                                                            |
|  [07]   | Forge Home Manager               | `DOTNET_CLI_HOME`, NuGet HTTP, plugin, and scratch caches                               |
|  [08]   | Forge system environment         | `DOTNET_ROOT` and `install_location` naming one SDK to editors and apps outside a shell |
|  [09]   | Environment `dotnet` folders     | `NUGET_LOCAL_SOURCE` feed, `RhinoMacAssemblies`, and `RhinoApplication` on Linux        |
|  [10]   | Environment `fonts`              | `FONTCONFIG_FILE`, which Skia text reads on Linux                                       |

Shells and workloads:
- Forge reads `legacyPackages.<system>.windows-toolchain` for the guest’s .NET SDK, runtimes of Rhino's major, ClangSharp, CMake, LLVM, Node, pnpm, resvg, svg_to_ico and uv
- Forge copies each entry of `windows-toolchain.folders` to the guest and sets the environment variable of that name to its path
- CMake and LLVM follow the guest architecture’s Scoop channels. Projects sharing a guest need compatible tool requests
- Shell `default` requires every environment above, and shell `release` requires `dotnet`
- `libSkiaSharp.so` links fontconfig, which the Linux `dotnet` host finds on its library path and app hosts on the path of the NixOS loader
- Shell `rhino` adds `dotnet-diagnostics` and `cpp` to `dotnet`
- `nx upgrade rasm` updates each manifest in `.config/dotnet/workloads.json` to the newest release in its feature band
- Restores install the workloads their projects state as `NxWorkload`, once per checkout, SDK and pin, and Forge maintenance removes older packs
- `NxWorkload` accepts feed names from `NuGet.config` or URLs in `Sources`. Workload installation uses the declared order
- The macOS workload sets the target platform version and `MicrosoftmacOSPackageVersion` for AppKit and Metal hosts. `Directory.Packages.props` uses that version for `Microsoft.macOS`, and `xcode.xcconfig` sets the deployment target

Nix and NuGet ownership:
- Nix owns the SDK and every CLI a build runs (`yak`, ClangSharp, `clang++`, `resvg`, `usvg`, `svg_to_ico`)
- NuGet owns every package, the Roslyn compiler and analyzers included, through `Directory.Packages.props` and each `packages.lock.json`
- Forge's `modules/packages/pins.json` row `dotnet-sdk` pins the daily SDK build, and `flake.lock` pins the Forge revision
- SDK moves are a Forge input update in `flake.lock`, and `global.json` names no SDK, as the shell's `DOTNET_ROOT` decides on every machine
- `RuntimeTargetFramework` takes its major and minor from the lower bound of `DotNetRuntimeLine`, the runtime Rhino loads
- `ToolTargetFramework` pins server libraries, `MsbuildAnalyzer`, their suites, and debugger fixtures to the runtime of the daily SDK
- Nix SDK is read-only, and `dotnet workload` writes into `DOTNET_CLI_HOME` for each feature band holding a `userlocal` marker
- Test and benchmark tasks run without `DOTNET_CLI_HOME`, so the SDK reads user-local workloads from `.dotnet` in their temporary `HOME`
- `@rasm/nx-dotnet` links installed packs and manifests into that folder and copies the install state selecting manifest versions
- `MacOSHost.props` lists nuget.org, the daily SDK feed and `macios` for the `macos` workload. The manifest also requires a .NET 11 SDK pack from `macios`
- macOS test and benchmark hosts run on CoreCLR and keep complete assemblies for discovery by reflection
- Forge's ClangSharp patches bind `flag_enum` as `[Flags]` and escape keyword enum members
- `ClangSharp.Rewrites.sed` corrects what the generator writes: C bodies it translates wrong, constants of unnamed enums as `int`, functions of a set without `LibraryPath`, annotations of the header
- Attributes meant for Swift expand to nothing for the generator, which refuses each it does not know. Add another beside `swift_name` in `ClangSharp.targets`
- Each binding set records its tools, arguments, interface headers and digest entry in `<Set>.inputs`. A change to that file regenerates the set
- `records/listing.inputs` tracks the listing tools and input files. The listing also depends on the digests declared by its project
- Editors look for generators in `.cache/listing-tools/bin` first and write bindings and records under `$(IntermediateOutputPath)design-time/` so a build can replace its own outputs independently

## [03]-[MANIFESTS]

Libraries declare metadata and direct dependencies in their project files.

```xml
<Project Sdk="Microsoft.NET.Sdk">

    <!-- [PROPERTIES] ──────────────────────────────────────────────────────────────── -->

    <PropertyGroup>
        <Version>0.1.0</Version>
        <Description>Measure distances along indexed paths</Description>
    </PropertyGroup>

    <!-- [ITEMS] ───────────────────────────────────────────────────────────────────── -->

    <ItemGroup Label="Packages">
        <PackageReference Include="UnitsNet" />
    </ItemGroup>

    <ItemGroup Label="Projects">
        <ProjectReference Include="../Geometry/Geometry.csproj" />
    </ItemGroup>
</Project>
```

Projects inherit `TargetFramework`. Override it for a different runtime. For cross-targeting, clear the inherited value with `<TargetFramework />` before setting `TargetFrameworks` so the SDK selects the outer build.

| [INDEX] | [PROJECT]                           | [TARGET_FRAMEWORK]                                                   |
| :-----: | :---------------------------------- | :------------------------------------------------------------------- |
|  [01]   | Library or plug-in Rhino loads      | `$(RuntimeTargetFramework)` from root props                          |
|  [02]   | Standalone tool or server library   | `$(ToolTargetFramework)` when set by the project                     |
|  [03]   | Roslyn component                    | `netstandard2.0` from `.config/dotnet/RoslynComponent.props`         |
|  [04]   | Metal or AppKit host, a macOS app   | `$(ToolTargetFramework)-macos` from `MacOSHost.props`                |
|  [05]   | Library Rhino and servers both load | `$(SharedTargetFrameworks)` in `TargetFrameworks`                    |
|  [06]   | In-process Rhino suite or benchmark | `$(RuntimeTargetFramework)` and its `-windows` form from `RhinoHost` |

Keep each project focused on its own settings.

- Combine unconditional project properties. Leave a blank line between purposes, such as assembly metadata and target frameworks
- Keep item groups under `ITEMS`. Label siblings by purpose and omit the label on a sole group
- Put `Frameworks`, `Packages` and `Projects` before platform filters, bindings, linked sources and resources
- Sort independent references by package ID or project name within each condition. Preserve dependent `Include`, `Update` and `Remove` operations
- Reference the packages and projects whose APIs the source uses, inferred receivers included, unless the framework or an import supplies them
- Reference generators, runtime assets and build inputs that do not flow transitively
- Leave `Version` and `VersionOverride` off `PackageReference`. The central catalog groups packages by capability
- Give each release project a single unconditional `Version`. The SDK emits `Description` as assembly metadata even for tests and benchmarks
- State `SupportedPlatforms` in a project or its folder props. Root targets derive the `SupportedPlatform` items, `SupportedOSPlatform` attributes and Nx `metadata.platforms`
- Folder and root files supply `LanguageExt.Core` to libraries, `RhinoCommon` to hosts, compiler types, binding settings and plug-in shells
- Group Rhino internals by assembly and declaring scope. The project expands those members into individual `Publicize` items and `RhinoHost.targets` adds the packages that open them
- Keep `Version` in each project, as `nx release` rewrites it there for one package at a time
- Root targets grant internals to `$(AssemblyName).Tests`, `.Pure.Tests` and `.Benchmarks`. Declare differently named friends explicitly
- Root targets `Package Usings` key global usings on a direct `PackageReference`, `Workspace Usings` on a `ProjectReference`
- Members needing an API newer than `net10.0` (`System.Text.Json` unions) sit under `NET11_0_OR_GREATER` in a multi-targeting project

Contracts the shared MSBuild files and `MsbuildAnalyzer` read:

| [INDEX] | [ITEM_OR_PROPERTY]                                    | [EFFECT]                                                                     |
| :-----: | :---------------------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `RhinoHost`                                           | `RhinoCommon` and Rhino build files, compile-only Rhino SDK assets           |
|  [02]   | `PlugInId`                                            | GUID of a Rhino plug-in, which selects the plug-in layout and Yak manifest   |
|  [03]   | `EmbedMetalLibrary` with `MetalSource`, `MetalHeader` | Metal library compiled, embedded, checked by `AnalyzeMetal`                  |
|  [04]   | `SupportedPlatforms`                                  | Systems a project runs on, with a `SupportedOSPlatform` attribute each       |
|  [05]   | `InterfaceLibrary`                                    | C library a package ships for every system in `SupportedPlatforms`           |
|  [06]   | `NativeLibrary` (`NxImplicitDependency`)              | Library a build copies and packs, with `RuntimeIdentifiers` of its own       |
|  [07]   | `NativeAsset`                                         | File to copy or pack for a runtime identifier                                |
|  [08]   | `BindingHeader`, `Binding{Remap,Access,Export}`       | Binding sets by `MethodClassName`, names in them, and functions beside plans |
|  [09]   | `FetchedResource` (`Sha256`)                          | URL a graphics library embeds, downloaded once and verified                  |
|  [10]   | `NxImplicitDependency` (`Configuration`)              | Implicit edge to a project, on every system, in the configuration it names   |
|  [11]   | `NxOutput`                                            | Generated file a build supplies to consumers from outside its output folder  |
|  [12]   | `NxRuntimeInput`                                      | Command with output joining task hashes (`clang++ -dumpversion`)             |
|  [13]   | `NxEnvironmentInput`                                  | Environment variable joining task hashes                                     |
|  [14]   | `NxTestPackage`                                       | Project whose `pack` target feeds `test` or `test-host`                      |
|  [15]   | `NxCheckTarget` (`Platforms`)                         | MSBuild target `check` runs (`AnalyzeMetal`), on the systems it names        |
|  [16]   | `TestHost`, `BenchHost`                               | `TestHost` selects `test-host`. `BenchHost` sets the benchmark host          |
|  [17]   | `NxBenchArguments`, `NxBenchSuite`                    | BenchmarkDotNet arguments and suite suffix of one configuration              |
|  [18]   | `MetalValidation`                                     | Metal validation variables on a host other than `metal`, which sets them     |
|  [19]   | `NxPlatforms`                                         | Systems that run the configuration it is set in (`macOS` for `xcode-asan`)   |
|  [20]   | `NxWorkload` (`Sources`)                              | Workload a restore of the project installs from the feeds it names           |
|  [21]   | `RecordHeader`, `RecordType`, `RecordForm`            | Typed records of listed headers by `Namespace`, the code filling them, both  |
|  [22]   | `RecordEnumeration`, `RecordName` (`Declaration`)     | .NET enum every binding takes for a C one, and name of a listed record       |

Catalog rules (`Directory.Packages.props`):
- Rows sit under `ItemGroup` labels named by field, each with one comment stating what the package supplies
- The catalog includes packages available to new consumers. A lock lists the resolved graph of one project. A package absent from every lock can still have a catalog entry
- Each package takes its own row, sorted by id, with versions in one column and comments in another, one space past the longest entry
- `nx upgrade` moves each row on its own and realigns comments
- `GlobalPackageReference` supplies shared analyzers. Projects outside central management receive the same analyzers as private package references
- `Version="$(<Line>)"` reads a range property from root props (`RhinoSdkLine`, `DotNetRuntimeLine`), and `nx upgrade` rewrites that property
- `Version="$(DotNetRuntimeVersion)"` reads the .NET runtime build on rows that build includes, as does the targeting pack of macOS apps
- `Rhino SDK` rows hold compile references, `Rhino Host` rows hold Rhino.Inside, and `Platform References` rows hold reference packs
- `assets/sdks/rhino/managed/` holds RhinoCommon, Eto and both Grasshopper APIs. The Mac switch writes XML and local DLLs. Git tracks the documentation and licenses
- Forge fills the NuGet packages with the Windows daily assemblies for each target framework. The separate Mac reference uses the pinned app and takes the missing Eto XML from the Windows SDK
- The panels in `Rasm.RhinoCommon` host Skia controls with the strong-named Eto assembly supplied by Rhino
- Below `ToolTargetFramework`, `Runtime Line` uses `DotNetRuntimeLineMinimum` and bounds OpenTelemetry
- `Transitive Pinning` rows hold packages no project names, pinned in every project but Roslyn components
- NuGet matches each package ID to an exact name, then the longest matching prefix, then `*`. The fallback source is nuget.org
- Source `dotnet12` is Microsoft's daily feed. It and nuget.org both map `Microsoft.*` and `System.*`, as Rhino's runtime line restores releases
- Source `local` maps RhinoCommon, Grasshopper, Grasshopper2, and LanguageExt.Core to `NUGET_LOCAL_SOURCE`
- Flake output `nuget-local` joins both feeds
- Shells link that tree at `.cache/nuget-local`, and `RestoreFallbackFolders` reads its expanded packages in place, inside a shell or out
- Checkouts without the link (the Windows guest, test workspaces) read the tree `NUGET_FALLBACK_PACKAGES` names
- Rhino SDK versions end in `-daily`. The Rhino host skill's `scripts/NuGet.config` selects nuget.org for the public releases in its own lock file

`Workspace.slnx` groups projects by field and host.

- Group suites and benchmarks under their subjects. Full folder paths imply their ancestors
- `Rhino Tests` and `Rhino Benchmarks` inherit C# defaults and map `Release` to `Interface` and `Headless` respectively
- `Workspace.slnx` becomes Nx project `rasm`, which owns `upgrade` and a `restore` of every member
- Builds, packs, formatters, tests and benchmarks restore the projects of their run and what those reference. Cache hits skip it
- Runs reuse a restore while its inputs, SDK, assets file and generated NuGet imports match the previous run. `nx restore` always restores
- Restores inside a suite or benchmark run outside its private home, as NuGet writes the package folder path into each project's assets

## [04]-[SETTINGS]

Prerelease channels in force:
- Forge's `dotnet-sdk` pins a daily SDK build of the newest major, and builds and tools run on that SDK's MSBuild and Roslyn
- `LangVersion` selects preview syntax. Experimental features can require separate compiler switches
- `nx upgrade rasm` counts prerelease packages as candidates, and `NoWarn` `NU5104` in root props lets packages pin prerelease dependencies

Settings in force that depart from SDK defaults, root props meaning `Directory.Build.props` and catalog `Directory.Packages.props`:

| [INDEX] | [SETTING]                                                     | [FILE]            | [ENABLES]                                      |
| :-----: | :------------------------------------------------------------ | :---------------- | :--------------------------------------------- |
|  [01]   | `AnalysisLevel<Category>` `latest-all`, `WarningLevel` `9999` | Root props        | CA rules but Security, every warning wave      |
|  [02]   | `AnalysisLevelStyle` `preview-all`                            | Root props        | Every IDE rule `dotnet format style` reports   |
|  [03]   | `Features` `strict`                                           | Root props        | Compiler strict mode                           |
|  [04]   | `TreatWarningsAsErrors`, `MSBuildTreatWarningsAsErrors`       | Root props        | Compiler and MSBuild warnings fail             |
|  [05]   | `dotnet_analyzer_diagnostic.severity` `error`                 | `.globalconfig`   | Every analyzer rule at error                   |
|  [06]   | `MeziantouAnalysisMode` `all-errors`                          | Root props        | Every Meziantou rule enabled at error          |
|  [07]   | `Nullable`, `CheckForOverflowUnderflow`                       | Root props        | Nullable analysis, checked arithmetic          |
|  [08]   | `ImplicitUsings`                                              | Root props        | SDK global usings                              |
|  [09]   | `Frozen` and `Immutable` usings in place of `Generic`         | Root targets      | Immutable collections by default               |
|  [10]   | `RestorePackagesWithLockFile`, `RestoreLockedMode`            | Root props        | Local restores write locks, CI matches them    |
|  [11]   | `RestoreUseStaticGraphEvaluation`                             | Solution props    | Static-graph restore of solutions and projects |
|  [12]   | `DisableImplicitAssetTargetFallback`, `NuGetAudit` `false`    | Root props        | No framework fallback, no audit fetch          |
|  [13]   | `RestoreEnableAnalyzerAssets`                                 | Root props        | Analyzers under each reference's asset rules   |
|  [14]   | `CentralPackageVersionOverrideEnabled` `false`                | Catalog           | One version per package                        |
|  [15]   | `CentralPackageTransitivePinningEnabled`                      | Catalog           | Pins in every project but Roslyn components    |
|  [16]   | `SuppressImplicitGitSourceLink`, `EmbedAllSources`            | Root props        | No commit stamp, sources inside each PDB       |
|  [17]   | `DebugType` `embedded`                                        | Root props        | PDB inside each assembly                       |
|  [18]   | `DeterministicTimestamp`                                      | Root props        | Identical packages from identical input        |
|  [19]   | `SatelliteResourceLanguages` `en`                             | Root props        | English satellite assemblies alone             |
|  [20]   | `Configuration` `Release` default                             | Root props        | Optimized builds unless `-c` names another     |
|  [21]   | `xcode-asan` configuration                                    | Props and targets | Address Sanitizer native libraries on macOS    |
|  [22]   | `CopyToPublishDirectory` `IfDifferent`                        | Root targets      | Publish compares file sizes and timestamps     |
|  [23]   | `build_check.BC0303` `error`                                  | `.editorconfig`   | `WriteLinesToFile` without `Overwrite` fails   |
|  [24]   | `Microsoft.Testing.Platform` runner                           | `global.json`     | `dotnet test` in MTP mode                      |
|  [25]   | `DeterministicSourcePaths`                                    | Root props        | `/_/` source paths on every machine            |
|  [26]   | `ProjectReference` `Private` `false` in libraries             | Root targets      | Compile-only references, no copied assembly    |
|  [27]   | `UseRoslynCompilerCache`                                      | Root props        | Compiler outputs reused by each user's builds  |

Facts the files cannot show:
- `.globalconfig` keeps that exact name, which gives it global level 100 over package configs (`Rasm.RhinoCommon.globalconfig`)
- Debug and Release .NET load one optimized native library, from preset `xcode` with its dSYM on macOS and from `release` elsewhere
- `xcode-asan` is the only other native preset
- `BC0203` stays a suggestion, as it reads one build alone and reports properties `pack` and Nx read
- `BC0103` stays a suggestion, as keys hold every environment variable evaluation reads
- `tests/benchmarks/dotnet` sets `DebugType` `portable` in place of embedded PDBs
- Nx commands set `DOTNET_CLI_USE_MSBUILD_SERVER=0`, as a server keeps the first copy of each task assembly it loads and a rebuilt one never runs
- On macOS, Nx runs the selected SDK's managed `dotnet.dll` directly. Loading both the native CLI and the managed runtime registers `NwFramerSessionQueue` twice and sends an Objective-C runtime message to the formatter's diagnostic stream
- Suites set it too, as MSBuild locks its server per home but opens one pipe per SDK, so a suite's server takes the pipe of the account's
- Nx builds pass `-check` and `-mt:false`, as BuildCheck keeps unlocked state in each process
- Nx builds start one compiler server per user and SDK, named in `SharedCompilationId`, as a server MSBuild starts ends with its build
- `Directory.Build.props` sets `RhinoEnableWindowsFormsTargeting` to `false`, as the Rhino SDK otherwise disables platform analysis (CA1416)

## [05]-[TARGETS]

`@rasm/nx-dotnet` infers projects from `**/*.{csproj,fsproj,vbproj,slnx,sln}` through `MsbuildAnalyzer`, and `@rasm/nx-rhino` reads the same evaluation to add Yak targets to publishable `.rhp` and `.gha` plug-ins:

| [INDEX] | [TARGET]             | [PROJECTS]                                 | [RUNS]                                                        |
| :-----: | :------------------- | :----------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `build`              | Every project                              | Batched MSBuild `Build`, or `Publish` if publishable          |
|  [02]   | `check`              | Every project                              | Build, C# and VB IDE diagnostics, declared check targets      |
|  [03]   | `fix`                | C# and Visual Basic projects               | `dotnet format` applies formatting, style, and analyzer fixes |
|  [04]   | `test`               | `IsTestProject` without `TestHost`         | `dotnet test`, cached                                         |
|  [05]   | `test-host`          | `IsTestProject` with `TestHost`            | `dotnet test`, uncached and serial                            |
|  [06]   | `bench`              | Optimized `Exe` with BenchmarkDotNet       | BenchmarkDotNet compared with the merge base                  |
|  [07]   | `pack`               | Packable, or publishable `.rhp` and `.gha` | MSBuild `Pack` to a `.nupkg`, or Yak archives                 |
|  [08]   | `install`            | Publishable `.rhp` and `.gha`              | `yak install` into Rhino                                      |
|  [09]   | `nx-release-publish` | Release projects                           | `dotnet nuget push` or `yak push`                             |
|  [10]   | `restore`            | Each solution and project                  | Uncached `dotnet restore`, one run per batch, locked in CI    |
|  [11]   | `upgrade`            | `rasm` from `Workspace.slnx`               | Catalog pin moves, then a restore re-resolving ranges         |

Graph evaluation:
- `MsbuildAnalyzer` evaluates projects in one process, using the SDK MSBuild Locator resolves from the workspace root
- Plugins of one graph share each project's evaluation, and a failed evaluation runs again on the next request
- Workspaces holding its source publish it once per SDK, platform and source digest beside Nx's shared cache, where every checkout finds it, and hash that source into each build and pack, which report through its logger
- Every other workspace, suite fixtures included, runs `msbuild/dist/`, the output of `MsbuildAnalyzer:build` that the package ships
- `RunAnalyzers=false` drops source references to `Taraz.CSharp` and `Taraz.Rhino` from the first build, so a broken analyzer leaves the graph intact
- `NX_DOTNET_PROJECT_GRAPH_TIMEOUT` sets one deadline in seconds for that build and the evaluation
- `NxExternalPath` selects installed paths per project. Nx hashes file contents, directory entry names and missing paths
- Edits to an ancestor `*.props`, `*.targets`, `global.json`, or `NuGet.config` of a project rebuild its graph node
- Inputs from other folders keep the glob their item states, so a file added, renamed or removed there changes keys with no evaluation
- Globs count without the `Exclude` of their item. State the folders an item reads in `Include` where an excluded file would move its key
- Keys name every `.editorconfig` and `.globalconfig` the compiler looks for above a source, whether it exists or not
- Evaluations read a solution only when the solution, a member or a file its restore reads changed

Inference rules:
- Project names are the `PackageId` of packable projects and the project file name of others
- Configurations come from each project's `Configurations` property, lowercased (`-c debug`, `-c interface`, `-c xcode-asan`)
- `NxPlatforms` names the systems that run a configuration, and every other system keeps its name on each row and ends its tasks
- Task hashes hold every MSBuild file a project imports but `Directory.Packages.props`, its items, lock files, and `dotnet --version`
- Library builds and every `check` hash reference assemblies of referenced projects, so an edit inside a method body keeps their keys
- Nx looks up a dependent whose references on disk give a cached key first, so an edit inside a method body builds its own project alone
- Builds that copy references or native libraries, and packs, hash the sources of the projects below them
- Native builds and Yak archives follow copied project references and their linked dependencies, including libraries that compile without copying
- Bindings hash the headers they read, so an edit in a native source leaves library builds cached
- Off macOS a library compiles without its native build. Projects copying or packing a native library wait for the `Configuration` its `NxImplicitDependency` states
- ClangSharp writes each binding set’s header digest without reading a native binary. Nx keeps the digest with the generated sources. Before copying a bound library or packing it for NuGet, MSBuild compares its adjacent `.digest` with the binding set’s digest. The binding still checks the interface of the library it loads
- Projects of other systems alone compile here and copy no native library
- Libraries the SDK calls RID-agnostic leave the platform out of `build` and `check` keys, so Linux and macOS share them
- Projects with a native dependency, a platform limit or an OS test in their own file keep it
- Set `IsRidAgnostic` to `false` for any other library with output that differs by OS
- Analyzer, generator and plug-in references hash their whole output
- Environment variables evaluation reads across the reference closure join task hashes
- Restores of projects write one solution of them in the workspace data of Nx, whose `Directory.Solution.props` selects static-graph evaluation
- Nx schedules project references before their consumers, and builds and publishes set `BuildProjectReferences=false`
- Pack reuses the build with `NoBuild=true`, and format passes `--no-restore`
- Build outputs hold output and publish folders, reference assemblies, application hosts, copied intermediate items and `NxOutput` files
- Nx caches each macOS test or benchmark bundle with its signing stamps. `DotNetRuntimeVersion` separates builds that use different native runtimes
- Other intermediates and NuGet's assets file stay in the checkout that wrote them
- `build` runs one project directly, and the projects of one command as one generated solution in one MSBuild run, each after its dependencies
- That solution states the configuration and platform of each project a run reaches, with `Build` off for projects outside it
- Lone projects reaching another configuration build through such a solution too
- Batches spanning commands take one run per command, more where commands depend on each other. Dependents of a failed project are skipped
- Logger `Outcomes` in the assembly of `MsbuildAnalyzer` reports each project of a shared run as it ends, with its own diagnostics
- Each project is locked while it builds, so another run in the same checkout waits in place of writing the same `obj` folder
- `nx build <project> -- -bl:<path>` keeps a log to read with `dotnet msbuild <path>`
- `check` and `fix` pass batched projects to `dotnet format` as one solution, covering every target framework and loading shared references once
- `--include` limits that run to the files its projects compile, as a solution load holds every referenced project too
- Each finding on standard error ends with its project, which fails that project alone. A run with any other line fails every project of its batch
- `check -c <configuration>` formats projects declaring that configuration in it, and other projects of its load in their own default
- `NxCheckTarget` targets run in `check--msbuild`, which hashes the sources below the project
- `Platforms` on an `NxCheckTarget` limits `check--msbuild` to the systems every such target names, and other systems keep it as a row they end
- `bench` depends on the project's `build` and adds profile configurations beside each optimized MSBuild configuration
- Use `docs/benchmarks/csharp.md` for profile support
- Projects foreign to this OS keep `build`, and keep their suites and `bench` as rows the executor ends
- `bench` states the systems of its frameworks, and frameworks other systems run keep their configurations beside the running system's
- Projects stating `TestHost` or `BenchHost` keep that row where their SDK cannot target the host's framework
- `MacOSHost.props` builds such a project as a library off macOS, so its row there holds the SDK's own framework
- That library compiles no source, so `MacOSHost.props` states macOS in `NxPlatforms` for it, and `check` on other systems hands the project to a Mac
- `clean` of a project removes `<ArtifactsPath>/*/<ArtifactsProjectName>`, every output type of that project, and its `test-host` results
- Compiler outputs sit in each user's `roslyn-cache`, keyed by content with no checkout path, so one checkout's compile serves the next
- Projects a diagnostic suppressor applies to print its absolute paths, and Roslyn reuses such a result inside the checkout that stored it alone
- `upgrade` restores updated versions and rewrites their lock files

`upgrade` candidates per catalog row:
- Prereleases count when published no earlier than the current pin, and labels holding a commit hash never count
- Each version must hold a dependency group for every framework consuming it, and dependency ranges must hold across pins
- Range pins move their lower bound inside the range, and Roslyn components stay at or below the Roslyn the SDK compiler holds

Commands:
- `nx build <project>` / `nx build <project> -c xcode-asan` -> builds, the second with Address Sanitizer native libraries
- `nx test <project>` / `nx test-host <project> -c headless` -> runs a suite, the second in windowless Rhino
- `hk check` formats changed C# files and builds changed file-based apps, whose warnings fail it
- `nx check <project>` -> builds the project and its dependencies, then runs `dotnet format style`
- `dotnet format style` reports `IDE0005` (unnecessary imports) and checks redundant qualifiers and inferred type arguments with `IDE0001` and `IDE0002`, which Roslyn never reports in a build
- Both rules take most of that run, as they bind each call chain again without the name they test
- `nx fix <project> -- --verify-no-changes --include <file.cs>` -> reports fixes for one saved file without editing it
- `nx fix <project>` prepares references and applies repairs even when the project fails analysis. Only `check` gives full diagnostics
- `nx bench <project>` -> compares benchmarks with the merge base
- `nx restore rasm` -> restores every project, rewriting stale locks outside CI and failing on them in CI
- `nx restore <project>` -> restores what one project references
- `nx upgrade rasm` -> moves catalog versions forward and rewrites every lock file
- `nx pack <project>` / `nx install <plug-in>` -> writes a `.nupkg` or one or more `.yak` files, or installs a plug-in into Rhino

## [06]-[TESTING]

Projects under `tests/` state their references and the host they run in. Names, folders and harnesses supply the rest:
- `*.Tests` projects are test applications (`Exe`, `IsTestApplication`, `IsTestProject`), `*.Benchmarks` projects are `Exe`, others are libraries
- Projects in a folder named `rhino` run in Rhino. `TestHost` or `BenchHost` names another host, and an empty `<TestHost />` none
- `*.Pure.Tests` projects there read Rhino's assemblies without starting it, as do suites that set `RhinoRuntimeAssetsOnly`
- `Harness.props` references `LanguageExt.Core` and `Rasm.Testing` for suites and registers `Fixtures`. Suites compiling with Roslyn get none of them
- `Harness.props` references `LanguageExt.Core`, BenchmarkDotNet and `Rasm.Benchmarking` for benchmarks and compiles their entry point
- `BeforeMicrosoftNETSdkTargets` loads `Harness.props` after the project body, so harnesses read what a project states before the SDK does
- `tests/Directory.Build.targets` adds xUnit and the hang dump and crash dump extensions
- Suites and benchmarks outside a host application start through `dotnet exec`, as a Linux app host's system loader loads a Nix runtime on NixOS alone
- MSBuild copies `tests/testconfig.json` beside each test assembly as `$(AssemblyName).testconfig.json`, so direct launches match `dotnet test`
- Suites fail on skips, warnings, or fewer than one test, which includes a filter that matches nothing
- Crashes and hangs write a dump, and the run prints its path
- Hosted suites have `test-host` and no `test`. Name both targets in a `run-many`, as `test` alone skips hosted suites and succeeds
- `test` and `test-host` seed xUnit from the task hash, `explore` prints a fresh seed uncached, and `--seed=<n>` on `test` replays it
- Each run stages reports privately, then the SDK's per-module results replace `.artifacts/dotnet/test/<project path>/<configuration>`
- `tests/support/dotnet/Rasm.Testing` owns test scope and assertions, and `Rasm.Benchmarking` owns benchmark execution and profiles
- `Rasm.Testing.Containers` owns image pins and shared server fixtures, and its cases hand out connection strings, buckets, and clients
- Suites mark the plug-in project reference with `OutputItemType="RhinoPlugIn"`. The SDK references the body DLL normally and the harness takes the shell path from the referenced project
- Suites compile against the plug-in's body assembly, and its native package assets are copied beside the suite

Subjects, what their projects state, and what a case opens:

| [INDEX] | [SUBJECT]                | [STATED]                               | [CASE_OPENS]                          | [TARGET]                |
| :-----: | :----------------------- | :------------------------------------- | :------------------------------------ | :---------------------- |
|  [01]   | Library any system runs  | Nothing further                        | Subject                               | `test`                  |
|  [02]   | Library macOS alone runs | `SupportedPlatforms` `macOS`           | Subject                               | `test`                  |
|  [03]   | Metal                    | `TestHost` or `BenchHost` `metal`      | `MTLDevice.SystemDefault`             | `test-host`             |
|  [04]   | AppKit                   | `TestHost` `appkit`                    | `DispatchQueue.MainQueue`             | `test-host`             |
|  [05]   | Rhino                    | Folder `rhino`                         | `RhinoHost.RunAsync`, with `Headless` | `test-host -c headless` |
|  [06]   | Grasshopper 2            | Folder `rhino`, package `Grasshopper2` | `RhinoHost.RunAsync`, with `Inert`    | `test-host -c headless` |

- `RhinoHost.Headless` opens a document for its body, and `GrasshopperHost.Inert` a Grasshopper document in the state `Inert`
- Rhino benchmarks open both in `[GlobalSetup]` through `RhinoBenchmark.Open`, after `GrasshopperHost.Loaded` for Grasshopper
- Suites naming `Grasshopper2` get `Rasm.Grasshopper`, and Grasshopper 2 loads before their first case

Take `Fixtures` in the constructor of a test class and open resources inside the test body. `TakeAsync` registers result-aware settlement and `OwnAsync` registers async disposal. The test scope settles resources in reverse registration order and attempts every settlement after cancellation or failure. Use `Expect.FailedReason` for an expected reason and `Expect.Close` for a numerical tolerance with its units and norm chosen by the case. Build image expectations from an independent sample function through `PixelSamples` so the implementation under test cannot generate its own oracle.

Rhino host harness:
- `Harness.props` imports `RhinoInstalled.targets` for Rhino suites and benchmarks. It selects the installed app and imports `RhinoHost.targets` for in-process runs
- Suites with `RhinoInProcess` false drive the installed app externally (`tests/e2e/rhino/`)
- `RhinoAssemblies.targets` gives suites Rhino's assemblies without Rhino, on every system
- `RhinoInstallation.targets` finds Rhino for each of them and takes its major and lowest build from `RhinoSdkLine`
- Installed-app drivers use ordinary solution entries, reference the Rhino SDK packages themselves and name the plug-ins under test in `NxTestPackage`
- In-process projects build the Windows framework form unless their `SupportedPlatforms` leave Windows out
- On the Mac, `nx test-host Rasm.RhinoCommon.Tests` runs the local suite first. With the Forge `windows` command and a running guest it then runs the Windows form headless with the same seed and filters. Mac-only configurations stay local
- Pass `--windows=only` to run just the guest suite or `--windows=off` to run just the local suite. Add `--excludeTaskDependencies` for a guest run without the Mac build, as in `run-on darwin nx test-host Rasm.RhinoCommon.Tests --windows=only --excludeTaskDependencies` from Ogden
- Parallels shares the checkout. Windows builds under `.artifacts/dotnet-windows` and places reports in the suite’s `windows` subdirectory. The Mac and guest run one after the other to share the seat
- `windows rhino` starts or resumes the guest for interactive sign-in. Close Rhino in Windows before the first batch run. `windows suspend` puts the guest to sleep
- Rhino.Inside boots the target framework form matching this OS, the plain form on macOS and Linux
- In-process projects run on Rhino's bundled `dotnet` on macOS and on the shell's .NET, under `DOTNET_ROOT`, on Linux
- In-process runs refuse output holding a copy of a Rhino assembly
- Configurations are `Interface`, `Headless`, `Debug`, `guard-malloc`, and `xcode-asan` from root targets
- `guard-malloc` and `xcode-asan` state macOS in `NxPlatforms`, and `Interface` states macOS and Windows
- Suites default to `Interface` and benchmarks to `Headless`, and `Optimize` holds for `Interface` and `Headless` alone
- Rhino on Linux opens headless documents alone, so every configuration runs it headless there and suites default to `Headless`
- Rhino on Linux runs in-process suites that reference no plug-in, licensed by `RHINO_TOKEN`, and benchmarks stay on macOS
- Suites on Linux filter out tests with trait `UnsupportedOSPlatformAttribute=Linux`, which marks what Rhino cannot run there
- Rhino on Linux has no Eto application and no main-thread dispatch, so library code reaches the main thread through `OnMainThread` alone
- Marks name what Rhino on Linux lacks: C++ SDK, `Skin`, Eto application and fonts, named state saves, `.rimage` writes, `Mesh.QuadRemesh`, `Brep.CreateVariationalPatch`
- Suites on macOS filter out tests with trait `UnsupportedOSPlatformAttribute=OSX`, which marks what the in-process host cannot run there
- No AppKit application runs in the in-process host on macOS, so a document open never completes there and `RhinoDoc.Open` waits on it
- Marks on macOS cover opening a file in a document window and reading the depth of objects a test added in the same run
- Builds on Linux keep no runtime identifier, so locks hold no Linux target
- `Interface`, `Headless`, and `guard-malloc` build workspace libraries as `Release`, and host modes share one build of each library
- `Headless` suites filter out tests with trait `RhinoMode=Interface`, and `Interface` benchmarks run `--anyCategories Interface`
- `xcode-asan` and `guard-malloc` insert their runtime libraries through `DYLD_INSERT_LIBRARIES` on macOS
- `RhinoInstallation.targets` alone resolves `RhinoApplication`: `Rhino <major>.app` in `~/Applications`, then `/Applications`, or the Windows registry
- `RhinoApplication` on Linux is a variable of environment `dotnet`: McNeel's `rhino3d` package, unpacked in the store by Forge
- Hosts require the same major as `RhinoSdkLine` and a build of its lower bound's day or later, as revisions count per platform
- Hosted projects compile against SDK packages. The in-process Rhino harness supplies direct project references to Diagnostics, RhinoCommon, Storage and Traversals. Grasshopper suites add `Grasshopper2` to select its entry point
- In-process `net10.0` builds take `System.Drawing.Common` from `RhinoMacAssemblies`, as NuGet's assembly supports Windows alone
- Before moving `HOME`, launchers on macOS pass the account’s home in `HOST_USER_HOME` and its Application Support folder in `HOST_APPLICATION_SUPPORT`
- [Rhino.Examples.Tests](../plugins/shared/rhino/skills/testing/templates/Rhino.Examples.Tests.csproj) runs the standalone skill examples directly against the SDK. It declares `TestHost` so Nx supplies the same profile and display channels as other Rhino hosts
- Each Rhino worker seeds its own profile from that folder and runs beside an open interactive Rhino
- Rhino waits up to 2 minutes for license readiness unless a debugger is attached

Other hosts and benchmarks:
- Metal suites and benchmarks set `TestHost` or `BenchHost` to `metal`
- Rhino’s interface suite exercises Eto panels and dialogs on macOS and Windows
- `MacOSHost.props` builds a macOS app on the matching SDK host. Other hosts build a library that compiles no source
- That library references its projects for build order alone, which keeps the project graph the same on every system
- Hosts other than Rhino commit the lock of the macOS app, and restores on other systems write theirs in `obj`
- `MacOSTestHost` runs xunit in-process on a worker thread while the main thread pumps the run loop, and fixtures reach AppKit through the main queue
- `MacOSHost.targets` places the test configuration beside the managed assembly inside the app bundle
- `MacOSHost.targets` drops the xUnit check for a .NET app host, as the Apple SDK supplies the bundle launcher
- Benchmarks sit at `tests/benchmarks/dotnet/<category>/<Assembly>/<Assembly>.Benchmarks.csproj`
- BenchmarkDotNet writes `<benchmark>/.bdn/<id>/gen.csproj`, which the folder props release from lock files

## [07]-[PUBLISHING]

Release projects state `Version` in their project file and are packable or publishable:
- Libraries default to packable. Embedded generators opt out. The Rhino application plug-ins are publishable
- `Taraz.CSharp` holds its code fixes inside its analyzer assembly
- Root props supply authors, license, project URL, and repository, and leave every other project unpackable and unpublishable
- `pack` writes `.artifacts/dotnet/package/<project>/<version>/`, and `Darbast` packs as an `MSBuildSdk` with `Sdk/` and `tools/`
- Rhino SDK packages pass their compile assets to consumers of a packed library, and the host supplies their assemblies
- The macOS and Windows desktop reference packs supply compile-time assemblies to the projects that declare them. Consumers using AppKit or Metal APIs need a macOS target or the corresponding reference assembly supplied by their host
- `Rasm.Metal` builds its embedded Metal library in-repo via `.config/dotnet/Metal.targets` and `.config/metal.cfg`
- Projects compiling shaders with C headers of their own need `clang++` and the patched `ClangSharpPInvokeGenerator` on `PATH`, and those binding a native library `cmake` too
- Packable projects place each `NativeLibrary` file for the running host under `runtimes/<rid>/native/` on a local pack, and stop when any file of a target runtime is missing under `-c release` (`PackAllNativeRuntimes=true`)
- A `None` or `Content` item with `Pack="true"` under `$(NativeOutputRoot)$(NativePreset)/<project>/` makes `pack` build that project with the named preset and hash its output. Declare the file even when it is absent. Put the condition for copying a file on an ordinary build on `CopyToOutputDirectory`
- `PackNativeAssets` includes `<library>.mtl4archive` beside `lib<library>.dylib` when the Metal archive is present. An assembly embedding the same CMake shaders records the archive name in its metadata
- For shaders compiled by the assembly itself, `PipelineCache` looks for `<assembly>.mtl4archive`. It reads shipped pipelines before the local cache and writes only to the cache
- `SupportedPlatforms` decides among `linux-arm64`, `linux-x64`, `osx-arm64`, `win-arm64` and `win-x64`. `NativeRuntimeIdentifiers` names fewer for every library of a package, and `RuntimeIdentifiers` for one row
- Packages that bind C headers depend on the exact release of each other one they read, as nothing compares 2 layouts of a record at run time
- The packing machine reads its own library from the preset’s folder, and the others from `.artifacts/cmake/<rid>/<C++ project>/`, where the release job puts them
- Packages holding a macOS library pack on a Mac, and those with a Linux library and no macOS one on Linux, as no release job hands these over. Any system packs the others
- `defaultPushSource` selects `nuget.org` in `NuGet.config`. NuGet reads `NUGET_API_KEY` from [Trusted Publishing](Workflows.md#021-publishers)
- Restores outside this workspace need the Forge feed beside nuget.org, as every library depends on the patched `LanguageExt.Core` it holds
- Rhino packages restore from nuget.org once McNeel publishes a build of the line `RhinoSdkLine` names, and from the Forge feed until then
- Version actions of `@rasm/nx-dotnet` write `Version` in the project file and move `AnalyzerReleases.Unshipped.md` rows under a release

Rhino plug-ins:
- Set `PlugInId` for a host entry class. Projects under `products/apps/rhino` select an isolated body by setting `PlugInDefinition` to `<ProjectName>PlugIn` in the root namespace unless the project specifies another qualified type
- Set `PlugInKind` to `Import`, `Export`, `Digitizer` or `Render` for a specialized Rhino base class. Its definition must implement the corresponding `IDefined<T>` contract
- The SDK compiles a normal library and its dependency file. A second compilation uses a separate intermediate directory for the host entry point. `PublishExtension` selects the shell extension and defaults to `.rhp`. A `.rhp` derives from Rhino’s `PlugIn` and a `.gha` from Grasshopper’s `Plugin`
- Use `GrasshopperDefinition` alone to build a standalone `.gha`, or together with `PlugInDefinition` to add Grasshopper components to a Rhino plug-in
- The shell loads the adjacent body DLL through its own `AssemblyLoadContext` and resolves dependencies from the SDK’s `.deps.json`. Only runtime delegates and host types cross that boundary
- `icons/mark.svg` becomes the plug-in icon and package icon. Each command SVG embeds once per theme as `name.svg` and `name_darkmode.svg`, the pair Rhino resolves
- `usvg`, `resvg` and `svg_to_ico` paint those SVG files
- Without a source SVG, `icons/mark.ico` and `icons/mark.png` supply the plug-in and package icons independently
- Suites load the built shell. Yak packs the SDK publish folder
- Bindings load the library beside their assembly or from `runtimes/<rid>/native/` below it, then from the component's runtime assets
- `LibraryScope="System"` leaves resolution to the runtime
- Rhino bindings use `LibraryScope="Process"` because plug-ins register classes and commands in the same host. On macOS the resolver tries the library’s install name before the adjacent file, and each binding checks its headers against the loaded image
- A managed library that registers Objective-C classes declares `<AssemblyMetadata Include="ObjectiveCClasses" Value="true" />`. Mac shells share the library and its packaged dependencies only when their module identities match. Install matching builds of plug-ins that share the library. Each shell still loads its own product body
- `Darbast` writes `manifest.yml` from the project’s assembly and package properties. It adds `PlugInNativeLibrary` and removes `PlugInExcludedPublishFile` before the SDK resolves publish conflicts. The files in `yak-files.json` must satisfy both the owner’s platform limits and the runtime of the asset
- On a local publish, `SelectPlugInLibraries` in `products/apps/rhino/Directory.Build.targets` selects native libraries and `YakPlatform` items for the running host. Under `-c release` (`PackAllNativeRuntimes=true`), it selects every target runtime's native libraries, checks their interface digests, and stops when any file is missing
- `nx pack` builds one Yak archive per key (`mac`, `win`, or `any` for a project without declared platforms) from a single publish. Each list gives sorted paths from the publish folder with `/`, including `manifest.yml` and excluding `yak-files.json`. The development loader uses the host list or the universal list
- Release packages for macOS include Metal archives from the publish list. The pack target’s `archives` option maps each native library to its pipeline archive. A freshly built archive takes precedence beside its matching dylib
- Without `yak-files.json`, the Nx plugin packs the publish folder apart from earlier archives, targeting `mac`, `win`, or `any` from the plug-in's `SupportedPlatform` items
- `nx install` takes the archive for the running system or a universal archive, replaces the entire Yak package directory and removes case-insensitive duplicates
- A release on the Mac pushes each archive through `yak push` with `YAK_TOKEN`
- For first use on macOS the installed fixture starts Rhino with `-batchmode -nosplash` in its own profile. A name in the preparation dialog means Rhino queued the file. Confirm registration from the plug-in record and command execution from the command history

Taraz.CSharp:
- `Analyzers.targets` loads source-built `Taraz.CSharp`, and `Taraz.Rhino` for `RhinoHost` or projects using RhinoCommon or Grasshopper 2
- `Taraz.Rhino` keeps its `Taraz.CSharp` package dependency during restore and sets `ReferenceOutputAssembly="false"` during the build
- Packages hold assemblies under `analyzers/dotnet/roslyn<version>/cs/` of the compiler they reference, a folder older compilers skip
- Libraries declare Taraz member roles through `<AssemblyMetadata Include="Taraz.MemberRole" Value="<id>;<role>" />`, which Taraz reads from the compilation and its referenced assemblies alongside embedded `Tables/*.txt` resources and any caller `AdditionalFiles`
- After release, reference `Taraz.CSharp` with `GlobalPackageReference`. Follow [lint plugins](LintPlugins.md)
- Condition `IsRoslynComponent` keeps the analyzer off Roslyn components, and its suite, referencing it as a library, loads no copy into its compiler
- Retain GitHub releases and tags of consumed analyzer versions, as help links resolve rule pages at each package version tag

## [08]-[CHANGES]

Each sequence leaves the tree correct. Outside CI a restore rewrites the locks of the projects it covers, a build those of what it reads. CI restores only what the committed locks hold:

Add a library:
1. Create `libs/dotnet/<category>/Rasm.<Name>/Rasm.<Name>.csproj` from the template in `[03]-[MANIFESTS]`
2. Run `dotnet sln Workspace.slnx add <path>`, then place the project in its field or host folder
3. Restore the project to write its `packages.lock.json`

Add a Rhino plug-in:
1. Create `products/apps/rhino/<Name>/<Name>.csproj` with `Version`, `Description`, and a new `PlugInId`
2. Add `icons/mark.svg` for its icons, then add the project to `Workspace.slnx` and write its lock as for a library

Add a native library:
1. Name the C library in `InterfaceLibrary`, and state `SupportedPlatforms` where it builds for fewer than every system. For a precompiled graphics library, `MetalLibrary` names its CMake target and `MetalResource` selects a resource name other than the assembly name
2. Add `BindingHeader` rows for headers ClangSharp binds, from `$(NativeSources)`, the `libs/cpp` folder of the same category
3. Give each library a binding set with its own `MethodClassName` and `LibraryPath`. Name the same set on `InterfaceHeader` when its published headers differ from its bindings. Sets sharing an interface use `ImportLibrary` when their functions belong to a library other than `InterfaceLibrary`. Use `BindingRemap` for renamed declarations
4. Add a `NativeLibrary` row for each further library. Set `NxImplicitDependency` where its C++ project has another name and `MethodClassName` when it implements the same binding set as another library
5. Give callers a record with typed units and fill the native one from it. State `Access="Public"` on a set callers hand to native code of their own or read in bulk
6. Run `nx build <project>` to compile the bindings. A project that copies the library and `nx pack <project>` both request the native build through `NxImplicitDependency`

Add a dependency:
1. Add the package to its field's `ItemGroup` in `Directory.Packages.props` at its newest release, prereleases included
2. Add a `packageSourceMapping` pattern in `NuGet.config` when the package comes from a feed other than nuget.org
3. Add `PackageReference` to the packages of each project naming its types
4. Add a `Using` row keyed on the reference to root targets `Package Usings` when projects import its namespaces
5. Restore `Workspace.slnx` after any package or project reference edit, as one project's restore skips projects referencing it

Change a setting:
1. Find its owner in `[01]-[LAYOUT]`, and widen it to the narrowest folder props reaching every project that needs it
2. Write the property alone, never a tool default or a switch with a property form
3. Restore `Workspace.slnx` when the setting changes restore or package selection

Upgrade:
1. Update the Forge input in `flake.lock` to select the .NET SDK and Rhino package feed
2. Run `nx upgrade rasm` to advance the catalog and `RhinoSdkLine` together and refresh the project locks
3. Update [Instances.cs](../plugins/shared/rhino/skills/host/scripts/Instances.cs) from nuget.org and build it to refresh its independent lock

Add a suite:
1. Create `tests/libs/dotnet/<category>/<Assembly>/<Assembly>.Tests.csproj`, or `tests/products/<path>/<Name>.Tests.csproj` for a product
2. Give it a `Description`, its subject, the packages and projects its sources name, and what `[06]-[TESTING]` lists for its host
3. Add it to `Workspace.slnx`, with `Type="Rhino Tests"` for a suite in Rhino, and write its lock as for a library
4. Write the lock of a Metal or AppKit suite on a Mac (`run-on darwin nx restore <project>`), as other systems cannot restore the macOS app

Add a benchmark suite:
1. Create `tests/benchmarks/dotnet/<category>/<Assembly>/<Assembly>.Benchmarks.csproj` with a `Description`, the measured project and what its sources name
2. For a Metal host, set `BenchHost`. Benchmarks under `rhino/` run in Rhino, and their solution entry takes `Type="Rhino Benchmarks"`
3. Add it to `Workspace.slnx`, write its lock as for a suite, and name the change turning each class red in `docs/benchmarks/csharp.md`
4. Run `nx bench <project> -c proxy` until `main` holds the project, as a comparison fails where the merge base lacks it

## [09]-[TRAPS]

Cases that cost sessions time:
- CI restore fails `NU1004` -> a catalog edit or SDK move left a consumer's lock unwritten; restore `Workspace.slnx` and commit its locks
- Editor and build disagree -> compare diagnostic ID, project, framework, and references, as builds and `dotnet format` run different Roslyn releases
- Catalog edit reruns no task -> put properties in root props, as task hashes skip `Directory.Packages.props`
- Second version of one package needed -> change the catalog row, never `VersionOverride` or `PackageVersion Update` in a project file
- `Configuration` set in a project body -> set `Optimize` and `DebugSymbols` beside it, as SDK props derived both from the earlier value
- Test packages keyed on `IsTestProject` -> key them on `IsTestApplication`, as a non-host framework lowers `IsTestProject` yet compiles tests
- `HintPath` into `Rhino <major>.app` -> compile against SDK or reference packs and bind run-time types late
- `RhinoApplication` read outside `RhinoInstallation.targets` -> read it through the harness, which alone couples a build to the installed app
- `NUGET_PACKAGES` in the shell -> activate a Forge generation without it, as it overrides `globalPackagesFolder` and splits the package folder
- Workload install fails writing into `/nix/store` -> update `flake.lock` to a Forge SDK holding a `userlocal` marker
- `NETSDK1064` for a package removed from the NuGet store -> run `nx restore <project>`, as runs skip a restore whose inputs still match
- `Unable to find fallback package folder` in the C# editor log -> run `dotnet restore Workspace.slnx`, as `obj` names a store path since removed
- `dotnet test` lists a test project under the VSTest test runner -> its assets name a deleted package folder, so run `nx restore <project>`
- `NETSDK1147` or `XCODE_27_0_PREVIEW` on a macOS app project -> run `nx restore <project>`, which installs its pinned workloads again
- Package needing assemblies of the next .NET major on `RuntimeTargetFramework` -> add a `Runtime Line` row at `DotNetRuntimeLineMinimum`
- `AnalysisLevel` `preview-all` -> keep `latest`, as the SDK holds no `all` configuration for the preview level
- `EnforceCodeStyleInBuild` set -> leave it unset, as `check` owns `IDE*` rules and a build would report them twice
- `CA` Security rule reported -> keep `AnalysisLevelSecurity` `latest-none`, as a whole-level `all` enables the rules its `none` file omits
- File-based C# app -> pin `#:package` versions, `TargetFramework`, and `LangVersion`, and turn off central packages and root targets in plugins
- `Directory.Build.props` beside a file-based app -> import its parent, as it otherwise hides root severities and leaves analyzers at their defaults
- Rhino ScriptEditor script -> name it `.csx`, as editors build a loose `.cs` file as a file-based app and reject `#r`
