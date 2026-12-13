# [DOTNET]

SDK, MSBuild, NuGet, and solution configuration of .NET projects Nx manages.

## [01]-[LAYOUT]

Files of the .NET workspace and the one change each owns:

| [INDEX] | [PATH]                                                      | [OWNS]                                                                |
| :-----: | :---------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `global.json`                                               | Test runner (`Microsoft.Testing.Platform`), never an SDK pin          |
|  [02]   | `NuGet.config`                                              | Feeds, package source mapping, package folder, push destination       |
|  [03]   | `Workspace.slnx`                                            | Solution membership, folders, per-project configuration mapping       |
|  [04]   | `Directory.Build.props`                                     | Every property projects read, `RhinoSdkLine` and `DotNetRuntimeLine`  |
|  [05]   | `Directory.Build.targets`                                   | Items and targets derived from project state, host imports            |
|  [06]   | `Directory.Packages.props`                                  | Package versions alone: `PackageVersion`, `GlobalPackageReference`    |
|  [07]   | `.config/dotnet/.globalconfig`                              | Analyzer diagnostic severities                                        |
|  [08]   | `.config/dotnet/ClangSharp.{targets,NativeLibrary.cs}`      | C header bindings generated at build, and native library loading      |
|  [09]   | `.config/patches/dotnet/ClangSharp.patch`                   | Generator patch Forge and the Windows action build ClangSharp with    |
|  [10]   | `.editorconfig` `[*.cs]` and `[*.{csproj,props,targets}]`   | C# style options, naming, path-scoped severities, `build_check.*`     |
|  [11]   | `libs/dotnet/Directory.Build.props`                         | Libraries packable, `PackageTags` from the category folder            |
|  [12]   | `libs/dotnet/rhino/Directory.Build.props`                   | `RhinoHost` for Rhino SDK libraries                                   |
|  [13]   | `products/apps/rhino/Directory.Build.{props,targets}`       | Rhino plug-ins: `.rhp`, publishable, toolbar files, Yak folder        |
|  [14]   | `products/developer/roslyn/Directory.Build.{props,targets}` | Roslyn components: `netstandard2.0`, Roslyn references                |
|  [15]   | `tests/Directory.Build.{props,targets}`                     | Test kind from project name, runner arguments, Verify, plug-in bodies |
|  [16]   | `tests/benchmarks/dotnet/Directory.Build.props`             | BenchmarkDotNet references and the generated-project guard            |
|  [17]   | `tests/support/dotnet/RhinoHost/RhinoHost.{props,targets}`  | Rhino host harness every hosted suite and benchmark opts into         |
|  [18]   | `<project>/buildTransitive/*.{props,targets}`               | MSBuild a package imports into its consumers                          |
|  [19]   | `<project>/<Name>.csproj`                                   | `Version`, `Description`, references, settings of that project        |
|  [20]   | `<project>/packages.lock.json`                              | Resolved package graph, written by restore alone                      |
|  [21]   | `products/developer/nx/dotnet/`                             | `@rasm/nx-dotnet` plugin, executors, and `MsbuildAnalyzer`            |

Placement rules:
- Properties every project reads go in root `Directory.Build.props`, and properties reading SDK results or items go in root targets
- Settings of one folder go in its `Directory.Build.props`, which imports its parent through `GetPathOfFileAbove` first
- Settings of one project go in its project file, and package versions go in `Directory.Packages.props` alone
- `Directory.Packages.props` holds no property a build reads, as Nx hashes lock files and never the catalog
- Root `Directory.Build.targets` imports `Rasm.Rhino` props and targets when `RhinoHost` is true and `Rasm.Metal` targets for `EmbedMetalLibrary`
- `ArtifactsPath` sends every output to `.artifacts/dotnet/` (`bin`, `obj`, `publish`, `package`, `test`, `logs`)
- `NuGet.config` restores packages into `.cache/nuget/packages`, and fetched files land in `.cache/dotnet/fetched/<sha256>`
- Project, category, and assembly layout follow `docs/architecture/CSharp.md`

## [02]-[TOOLCHAIN]

Sources of each tool and variable:

| [INDEX] | [SOURCE]                           | [SUPPLIES]                                                                                         |
| :-----: | :--------------------------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | Forge `pkgs.local.dotnet-sdk`      | One `DOTNET_ROOT` holding the newest SDK and the SDK of the line `RepoTargetFramework` names       |
|  [02]   | Flake slice `dotnet`               | SDK, `yak`, patched ClangSharp, `resvg`, `svg_to_ico`, `DOTNET_ROOT`                               |
|  [03]   | Flake slice `dotnet-crash`         | `dotnet-dump`                                                                                      |
|  [04]   | Flake slice `dotnet-inspection`    | `dotnet-counters`, `dotnet-stack`, `dotnet-trace`, `ilspycmd`                                      |
|  [05]   | Flake slice `workspace`            | `CACHE_DIR`, `ARTIFACTS_DIR`, `DOTNET_DbgMiniDumpName`, `DOTNET_NOLOGO`, `MSBUILDDISABLENODEREUSE` |
|  [06]   | Flake slice `base` on macOS        | `Rhino <major>.app` `bin` on `PATH`, the major read from `RhinoSdkLine`                            |
|  [07]   | Forge Home Manager                 | `DOTNET_CLI_HOME`, NuGet HTTP, plugin, and scratch caches, `TESTINGPLATFORM_PIPE_DIRECTORY`        |
|  [08]   | `legacyPackages.windows-toolchain` | SDK releases the Windows action installs, derived from the same nixpkgs SDKs                       |

Nix and NuGet ownership:
- `flake.lock` pins the Forge revision, and Forge's `dotnet-sdk` row decides the SDK release, so an SDK move is a Forge lock bump
- `global.json` names no SDK, so the shell's `DOTNET_ROOT` decides and every machine builds with one SDK
- Second SDK runs `RepoTargetFramework` code on the runtime Rhino loads, as roll-forward to a newer major would test a host never seen
- Nix SDK is read-only, and Forge's `userlocal` workload marker sends `dotnet workload` installs to `DOTNET_CLI_HOME`
- NuGet owns every package, the Roslyn compiler and analyzers included, through `Directory.Packages.props` and each `packages.lock.json`
- Nix owns the SDK, workloads location, and CLIs (`yak`, ClangSharp, dump and trace tools), which no project restores
- Shells `default` and `ci-dotnet` hold the `dotnet` slices, and `ci-dotnet` adds `cpp` on macOS for native libraries .NET loads
- `flake.nix` watches `Directory.Build.props`, so `flakenv` reloads the shell after `RhinoSdkLine` moves
- Apple silicon Macs run `dotnet workload restore` once for the `macos` workload the Metal suites declare

Graph analyzer:
- `@rasm/nx-dotnet` evaluates every project in one `MsbuildAnalyzer` process, which registers the SDK the workspace resolves
- Inside the workspace the plugin builds `MsbuildAnalyzer` with incremental `dotnet build` on graph load, and a package runs its shipped DLL
- Without `dotnet` on `PATH` the graph warns and holds no .NET project, and `NX_DOTNET_REQUIRE_PROJECT_GRAPH=true` makes that an error
- `NX_DOTNET_PROJECT_GRAPH_TIMEOUT` sets the analyzer time limit in seconds

## [03]-[MANIFESTS]

Library project file:

```xml
<Project Sdk="Microsoft.NET.Sdk">
    <!-- [PROPERTIES] ──────────────────────────────────────────────────────────────── -->

    <PropertyGroup Label="Package Metadata">
        <Version>0.1.0</Version>
        <Description><what the assembly is for></Description>
    </PropertyGroup>

    <!-- [ITEMS] ───────────────────────────────────────────────────────────────────── -->

    <ItemGroup Label="<catalog label>">
        <PackageReference Include="<package>" />
    </ItemGroup>

    <ItemGroup Label="Workspace Projects">
        <ProjectReference Include="<relative path>/<Name>.csproj" />
    </ItemGroup>
</Project>
```

Projects inherit `TargetFramework` and state one only where it departs from `RepoTargetFramework`:

| [INDEX] | [PROJECT]                             | [TARGET_FRAMEWORK]                                     |
| :-----: | :------------------------------------ | :----------------------------------------------------- |
|  [01]   | Library or plug-in Rhino loads        | `$(RepoTargetFramework)` from root props               |
|  [02]   | Tool running on the SDK's own runtime | `$(BundledNETCoreAppTargetFramework)`                  |
|  [03]   | Roslyn component                      | `netstandard2.0` from `products/developer/roslyn`      |
|  [04]   | Metal suite, a macOS app              | `$(RepoTargetFramework)-macos` on `osx-arm64` hosts    |
|  [05]   | In-process Rhino suite or benchmark   | `RhinoHost.props` states the plain and `-windows` pair |

Project file rules:
- `PackageReference` rows carry no `Version`, as `CentralPackageVersionOverrideEnabled` is false and `VersionOverride` fails restore
- Package rows group under the label their package holds in `Directory.Packages.props` (`Rhino SDK`, `Functional Programming`)
- `Version` in the project file marks a packable or publishable project for release, starting at `0.1.0`
- Platform limits remove and include `SupportedPlatform` items, which Nx records in `metadata.platforms`
- Build-only `ProjectReference` rows (`ReferenceOutputAssembly="false"`) to a project foreign to the host drop at build
- Root targets grant internals to `$(AssemblyName).Tests`, so project files list only further friend assemblies
- Package namespaces become global usings in root targets `Package Usings`, keyed on the reference, and project namespaces in the project

Nx and native item contracts, read by `MsbuildAnalyzer`:

| [INDEX] | [ITEM_OR_PROPERTY]                 | [EFFECT]                                                                 |
| :-----: | :--------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | `NativeLibrary` (`Member`, `Port`) | Native library loaded at run time, expanded per CMake preset, Nx edge    |
|  [02]   | `NxImplicitDependency`             | Implicit edge to a project (root targets derive it from `NativeLibrary`) |
|  [03]   | `NxRuntimeInput`                   | Command whose output joins task hashes (`clang++ -dumpversion`)          |
|  [04]   | `NxEnvironmentInput`               | Environment variable that joins task hashes                              |
|  [05]   | `NxTestPackage`                    | Project packed before `test-host` runs                                   |
|  [06]   | `NxCheckTarget`                    | MSBuild target `check` runs (`AnalyzeMetal`)                             |
|  [07]   | `TestHost`, `BenchHost` properties | Host name, turning `test` into `test-host` and tagging `bench:host`      |
|  [08]   | `NxBenchArguments`, `NxBenchSuite` | BenchmarkDotNet arguments and suite suffix of one configuration          |
|  [09]   | `FetchedResource` (`Sha256`)       | URL downloaded once into the fetched store and embedded                  |

Catalog rules (`Directory.Packages.props`):
- Rows sit under `ItemGroup` labels named by field, each with one comment stating what the package supplies
- Families released in lockstep share one multi-id row (`Include="A;B;C"`), which `nx upgrade` moves as one unit
- `GlobalPackageReference` adds the Roslyn compiler and every analyzer package to every project
- `Version="$(<Line>)"` reads a range property from root props, and `nx upgrade` rewrites that property
- `Runtime Line` rows hold `Microsoft.Extensions.*`, `System.*`, and OpenTelemetry at the .NET line Rhino loads for frameworks below the next major
- `Transitive Pinning` rows hold packages no project names, pinned as `CentralPackageTransitivePinningEnabled` reaches them
- Transitive pinning applies to every project that is not packable, and Roslyn components turn it off
- Feeds other than nuget.org need a `packageSourceMapping` pattern in `NuGet.config`, as nuget.org's `*` pattern otherwise wins

Solution (`Workspace.slnx`):
- Every project joins `Workspace.slnx`, in solution folders that repeat its path segments
- `BuildType` rows on hosted projects map solution `Debug` to `Debug` and `Release` to `Interface` (suites) or `Headless` (benchmarks)
- `Workspace.slnx` becomes Nx project `rasm`, which owns locked restore checks and `upgrade`

## [04]-[SETTINGS]

Modern settings in force, root props meaning `Directory.Build.props` and catalog `Directory.Packages.props`:

| [INDEX] | [SETTING]                                                        | [FILE]              | [ENABLES]                                  |
| :-----: | :--------------------------------------------------------------- | :------------------ | :----------------------------------------- |
|  [01]   | `LangVersion` `preview`                                          | Root props          | Every preview C# feature of the compiler   |
|  [02]   | `Microsoft.Net.Compilers.Toolset` global reference               | Catalog             | Roslyn the C# extension runs               |
|  [03]   | `dotnet-tools` feed mapping                                      | `NuGet.config`      | Roslyn and analyzer-testing prereleases    |
|  [04]   | `AnalysisLevel` `latest-all`, `WarningLevel` `9999`              | Root props          | Every CA rule and compiler warning wave    |
|  [05]   | `Features` `strict`                                              | Root props          | Compiler strict mode                       |
|  [06]   | `TreatWarningsAsErrors`, `MSBuildTreatWarningsAsErrors`          | Root props          | Compiler, analyzer, MSBuild warnings fail  |
|  [07]   | `CodeAnalysisTreatWarningsAsErrors`, `MeziantouAnalysisMode`     | Root props          | Analyzer packages report at error          |
|  [08]   | `Nullable`, `CheckForOverflowUnderflow`                          | Root props          | Nullable analysis, checked arithmetic      |
|  [09]   | `ImplicitUsings`, `Frozen` and `Immutable` over `Generic`        | Root props, targets | Immutable collections by default           |
|  [10]   | `RestorePackagesWithLockFile`, `RestoreLockedMode`               | Root props          | Every restore matches its lock             |
|  [11]   | `RestoreUseStaticGraphEvaluation`, `RestoreEnableAnalyzerAssets` | Root props          | Static-graph restore, analyzers in locks   |
|  [12]   | `DisableImplicitAssetTargetFallback`, `NuGetAudit` `false`       | Root props          | No framework fallback, no audit fetch      |
|  [13]   | `CentralPackageVersionOverrideEnabled` `false`                   | Catalog             | One version per package                    |
|  [14]   | `SuppressImplicitGitSourceLink`, `EmbedAllSources`               | Root props          | No commit stamp, sources inside each PDB   |
|  [15]   | `DebugType` `embedded`, `ContinuousIntegrationBuild`             | Root props          | PDB inside each assembly, `/_/` paths      |
|  [16]   | `DeterministicTimestamp`                                         | Root props          | Identical packages from identical input    |
|  [17]   | `Configuration` `Release` default                                | Root props          | Optimized builds unless `-c` names another |
|  [18]   | `xcode-asan` configuration                                       | Root targets        | Address Sanitizer native libraries         |
|  [19]   | `Microsoft.Testing.Platform` runner                              | `global.json`       | `dotnet test` in MTP mode                  |
|  [20]   | `-check` and `-mt` on batched builds                             | Build executor      | BuildCheck rules, multithreaded MSBuild    |

Rules the files cannot show:
- `EnforceCodeStyleInBuild` stays unset, so builds report compiler, analyzer, and BuildCheck findings and `check` alone reports `IDE*` rules
- `GenerateDocumentationFile` stays on although code carries no comments, as Roslyn parses the comments `IDE0005` reads only then
- `AnalysisLevel` stays `latest-all`, as `preview-all` drops the CA `All` mode
- `.globalconfig` keeps that exact name, which gives it global level 100 over package configs such as `Rasm.Rhino.globalconfig`
- Packages pin prereleases freely, and `NU5104` stays off for the packages that depend on them
- `MacOSDeploymentTarget` reads `MACOSX_DEPLOYMENT_TARGET` out of `.config/xcode/xcode.xcconfig`, and `.config/metal.cfg` sets Metal flags
- Debug and Release .NET load one optimized native library with its dSYM, and `xcode-asan` is the only other native preset

## [05]-[TARGETS]

`@rasm/nx-dotnet` infers projects from `**/*.{csproj,fsproj,vbproj,slnx,sln}` through one MSBuild evaluation:

| [INDEX] | [TARGET]             | [PROJECTS]                                         | [RUNS]                                                     |
| :-----: | :------------------- | :------------------------------------------------- | :--------------------------------------------------------- |
|  [01]   | `build`              | Every project                                      | Batched `dotnet build`, or `dotnet publish` if publishable |
|  [02]   | `check`              | Every project                                      | `dotnet format style --verify-no-changes`, `NxCheckTarget` |
|  [03]   | `fix`                | Every project                                      | `dotnet format style` and `dotnet format analyzers`        |
|  [04]   | `test`               | `IsTestProject` without `TestHost`                 | `dotnet test`, cached                                      |
|  [05]   | `test-host`          | `IsTestProject` with `TestHost` (`rhino`, `metal`) | `dotnet test`, uncached and serial                         |
|  [06]   | `bench`              | Exe referencing BenchmarkDotNet                    | BenchmarkDotNet through the `@rasm/nx` benchmark gate      |
|  [07]   | `pack`               | Packable, or publishable `.rhp` and `.gha`         | `dotnet pack` to a `.nupkg`, or a Yak archive              |
|  [08]   | `install`            | Publishable `.rhp` and `.gha`                      | `yak install` into Rhino                                   |
|  [09]   | `nx-release-publish` | Release projects                                   | `dotnet nuget push` or `yak push`                          |
|  [10]   | `check`, `upgrade`   | `rasm` from `Workspace.slnx`                       | Locked restore of the solution, catalog upgrade and relock |

Inference rules:
- Project names are the `PackageId` of packable projects and the project file name of others
- Configurations come from each project's `Configurations` property, lowercased (`-c debug`, `-c interface`, `-c xcode-asan`)
- Task hashes hold `dotnet --version`, lock files and NuGet nodes, and each ancestor's `*.props`, `*.targets`, `global.json`, `NuGet.config`
- `bench` keeps each configuration whose `Optimize` is true, with configurations `update`, `smoke`, `proxy`, `analysis`, and `simd`
- Rhino benchmarks refuse the `analysis` and `simd` profiles, which run on unhosted benchmarks alone
- Projects foreign to this OS keep `build` and lose `test` and `bench`

Commands:
- `nx build <project>` / `nx build <project> -c xcode-asan` -> builds, the second with Address Sanitizer native libraries
- `nx test <project>` / `nx test-host <project> -c headless` -> runs a suite, the second in windowless Rhino
- `nx check <project>` / `nx fix <project>` -> reports or applies IDE and analyzer fixes
- `nx bench <project>` / `nx bench <project> -c update` -> runs gated benchmarks, or records a baseline
- `nx check rasm` -> verifies every lock file restores unchanged
- `nx upgrade rasm` -> moves catalog versions forward and rewrites every lock file
- `nx pack <project>` / `nx install <plug-in>` -> writes a `.nupkg` or `.yak`, or installs a plug-in into Rhino

## [06]-[TESTING]

Project kinds under `tests/` derive from names in `tests/Directory.Build.props`:
- `*.Tests` projects are test applications (`Exe`, `IsTestProject`), `*.Benchmarks` projects are `Exe`, and other projects are libraries
- Test applications reference `xunit.v3.mtp-v2` and the crash dump, hang dump, and TRX extensions from `tests/Directory.Build.targets`
- `EnableMSTestRunner` selects MSTest in place of xunit, and only the Metal suite sets it
- Suites run with `--fail-skips on --fail-warns on`, and every configuration but `Debug` adds TRX, hang dumps, and crash dumps
- `tests/support/dotnet/Rasm.Testing` holds suite fixtures, and `Rasm.Benchmarking` the benchmark harness
- `ResolvePlugInBody="true"` on a `ProjectReference` to a plug-in references the plug-in's body assembly in place of its `.rhp`

Rhino host harness:
- Hosted project folders hold a `Directory.Build.props` importing its parent, then `tests/support/dotnet/RhinoHost/RhinoHost.props`
- Harness reads its kind from `IsTestApplication`: in-process suite, in-process benchmark, or installed-app driver (`RhinoInProcess` false)
- In-process projects target `$(RepoTargetFramework)` and its `-windows` form, and Rhino.Inside boots the form matching this OS
- Configurations are `Interface`, `Headless`, `Debug`, `guard-malloc` on macOS, and `xcode-asan` from root targets
- Suites default to `Interface` and benchmarks to `Headless`, and `Optimize` holds for `Interface` and `Headless` alone
- Host configurations build workspace libraries as `Release`, so every host mode shares one build of each library
- Harness alone resolves `RhinoApplication`: `~/Applications`, then `/Applications`, `Rhino <major>.app`, or the Windows registry
- Projects compile against Rhino SDK packages, and the installed app joins only at run time through Rhino.Inside

Other hosts and benchmarks:
- Metal suite sets `TestHost` `metal`, builds a self-contained macOS app on `osx-arm64` SDK hosts, and a library elsewhere
- `MetalValidation` sets the Metal API and shader validation variables for a test application
- Benchmarks sit at `tests/benchmarks/dotnet/<Name>/<Name>.Benchmarks.csproj`, and the folder props add BenchmarkDotNet and `Rasm.Benchmarking`
- BenchmarkDotNet writes `<benchmark>/.bdn/<id>/gen.csproj`, which the folder props detect and release from lock files and documentation
- Rhino benchmarks sit under `tests/benchmarks/dotnet/rhino/`, and `Interface` runs carry `--anyCategories Interface` from the harness

## [07]-[PUBLISHING]

Release projects state `Version` in their project file and are packable or publishable:
- `libs/dotnet/` makes every library packable, `Rasm.Analyzers` packs itself, and `products/apps/rhino/` makes plug-ins publishable
- Root props supply authors, license, project URL, and repository, and leave every other project unpackable and unpublishable
- `pack` writes `.artifacts/dotnet/package/<project>/<version>/`, and `build/` and `buildTransitive/` folders pack at their own paths
- `NuGet.config` `defaultPushSource` is the push destination, and `NUGET_API_KEY` authenticates it
- Plug-ins publish into a clean folder, `Rasm.Rhino.targets` writes the Yak manifest from project properties, and `YAK_TOKEN` pushes it
- Version actions of `@rasm/nx-dotnet` write `Version` in the project file

Rasm.Analyzers:
- Workspace projects consume `Rasm.Analyzers` from nuget.org as a `GlobalPackageReference` at its released version
- `products/developer/roslyn/Directory.Build.targets` removes the package from the projects building it, and its suite removes the global row
- Rule changes reach other projects after a release and a catalog move, and the GitHub release and tag of the pinned version stay

## [08]-[CHANGES]

Each sequence leaves the tree correct:

Add a library:
1. Create `libs/dotnet/<category>/Rasm.<Name>/Rasm.<Name>.csproj` from the template in `[03]-[MANIFESTS]`
2. Run `dotnet sln Workspace.slnx add <path>`, which places the project in folders matching its path
3. Run `dotnet restore <path> --force-evaluate -p:RestoreLockedMode=false` and commit the project, solution, and `packages.lock.json`

Add a test suite:
1. Create `tests/<source path>/<Name>.Tests.csproj` referencing its subject and `Rasm.Testing`
2. For a Rhino-hosted suite, add the folder `Directory.Build.props` importing parent and harness, and `BuildType` rows in `Workspace.slnx`
3. Add it to `Workspace.slnx` and write its lock as for a library

Add a benchmark suite:
1. Create `tests/benchmarks/dotnet/<Name>/<Name>.Benchmarks.csproj`, or under `rhino/` for a Rhino-hosted one
2. Add it to `Workspace.slnx`, write its lock, and run `nx bench <project> -c update` to record its baseline

Add a dependency:
1. Add the package to its field's `ItemGroup` in `Directory.Packages.props` at its newest release, prereleases included
2. Add a `packageSourceMapping` pattern in `NuGet.config` when the package comes from a feed other than nuget.org
3. Add `PackageReference` to each project under the same label, and global usings of its namespaces in root targets `Package Usings`
4. Write each consuming project's lock with the forced restore, or the lock of every project with `Workspace.slnx`

Change a setting:
1. Find its owner in `[01]-[LAYOUT]`, and widen it to the narrowest folder props reaching every project that needs it
2. Write the property alone, never a tool default or a switch with a property form
3. Run the forced restore of `Workspace.slnx` when the setting changes restore or package selection

Upgrade:
1. Run `nx upgrade rasm`, which moves every catalog version and range property, then rewrites every lock file
2. Move the SDK through the Forge lock bump, then run the forced restore of `Workspace.slnx` for SDK-implicit packages
3. Move `RhinoSdkLine` past its upper bound by hand when a new Rhino line ships both SDKs, then run `nx upgrade rasm`

`nx upgrade rasm` candidate rules:
- Prereleases count when published no earlier than the current pin, and labels holding a commit hash never count
- Each version must hold a dependency group for every framework consuming it, and dependency ranges must hold across pins
- Range pins move their lower bound inside the range, and Roslyn components stay at or below the Roslyn the SDK compiler ships

## [09]-[TRAPS]

Cases that cost sessions time:
- Locked restore fails `NU1004` after an SDK move or catalog edit -> run the forced restore of the project and commit its lock
- Editor and build disagree on errors -> the compiler toolset trails the C# extension, so run `nx upgrade rasm`
- SDK pinned in `global.json` -> a second SDK source drifts from Forge, so the SDK comes from `flake.lock` alone
- Switches in `Directory.Build.rsp`, `Directory.Solution.props`, or another root file -> refused, so each goes in a property or executor argv
- Property added to `Directory.Packages.props` -> its edits rerun no task, so it goes in root `Directory.Build.props`
- Folder props without the parent import -> the folder loses every root setting, so the import opens the file
- `RhinoHost.props` imported in a project body -> SDK `Release` defaults already ran, so the folder props import it
- `HintPath` into `Rhino <major>.app` -> builds differ by machine, so compile against SDK or reference packs and bind run-time types late
- `RhinoApplication` read outside the harness -> couples the SDK to the app, so only `RhinoHost.props` resolves it
- `Rasm.Analyzers` reached as package and project at once -> restore fails with a cycle, so the roslyn folder removes the package
- Transitive pinning in a Roslyn component -> pins exceed the assemblies Roslyn hosts load, so it stays off there
- `NUGET_PACKAGES` in the shell -> overrides `globalPackagesFolder` and splits the package folder, so start a fresh login shell
- Native library lacks its file -> `nx build <native project>` writes it, which Nx runs first through `NxImplicitDependency`
- Debug native preset -> it dropped OIDN libraries from Debug builds, so Debug .NET loads the optimized native library
- `NETSDK1147` on the Metal projects -> run `dotnet workload restore`
- Package needing assemblies of the next .NET major on `RepoTargetFramework` -> add a `Runtime Line` row with a range below that major
- `EnforceCodeStyleInBuild` re-added -> build and `check` report IDE rules twice, so `check` stays their one owner
- File-based C# app inside the tree -> inherits root props, so it sets `ManagePackageVersionsCentrally` and `ImportDirectoryBuildTargets` false
- Graph holds no .NET project and no error -> `dotnet` is off `PATH`, so set `NX_DOTNET_REQUIRE_PROJECT_GRAPH=true` to fail fast
