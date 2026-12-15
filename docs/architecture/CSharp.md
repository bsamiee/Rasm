# [CSHARP]

Division of C# code into categories, assemblies, namespaces, folders, and files, and the visibility each boundary draws.

Use [File organization](../FileOrganization.md) for rules every language shares, and [DotNet](../DotNet.md) for project file contents, MSBuild placement, and packing.

## [01]-[CATEGORIES]

Library paths read `libs/dotnet/<category>/<Assembly>/<Folder>/<Type>.cs`, and category folders hold assembly folders and at most one `Directory.Build.props`, setting what every assembly of the category shares (a host switch).

## [02]-[PACKAGES]

Assemblies are the packages .NET references, versions, packs, and hides behind `internal`:
- Each assembly is one SDK-style project in a folder of its name, the SDK deriving `AssemblyName`, `RootNamespace`, and `PackageId` from it
- Executables, plug-ins, build tools, and Roslyn components are products under `products/`, laid out by every rule below
- Products reference libraries and the projects of their own product
- Assemblies split where a part needs a dependency other consumers must not load (host SDK, UI toolkit, native library, exporter, target framework)
- Split parts adding a dependency reference the part every consumer loads, which keeps the concept's name
- Contracts outside packages implement split into an `.Abstractions` assembly free of implementation dependencies
- Assemblies that can fail own one reason type, and the generic error over reason types sits in the library owning its capability (diagnostics)

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                    |
| :-----: | :-------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Light part of a split named for a mechanism (`.Api`, `.Shared`) | Concept name on the light part, dependency name on the heavy |
|  [02]   | Project folder inside another project folder (`CodeFixes/`)     | Sibling folder in the category                               |

## [03]-[ENTRY_FILES]

C# reads no source file as an assembly root: the project file declares each assembly, and the SDK compiles every `.cs` file beneath its folder:
- Project files state what departs from folder props (`Version`, `Description`, references) and list no source
- Assemblies with domain folders hold at root the project file, `Errors.cs`, and the root concept type where one type names the assembly's concept
- `Errors.cs` holds the assembly's reason type, and in the library owning the generic error, that error and its contract
- Executables hold `Program.cs`: one static `Program` with an expression-bodied `Main` running one composed effect, in place of top-level statements
- Plug-ins hold one entry type their host discovers, in a file of its name at project root, composing library workflows
- Global usings are `Using` items root targets key on a direct reference, and assembly attributes are `AssemblyAttribute` items
- `buildTransitive/<PackageId>.props` and `.targets` hold MSBuild integration a package imports into consumers, as NuGet imports that name alone
- Sources a package compiles into each consumer (a host entry type the plug-in's own assembly must hold) sit in `buildTransitive/`

| [INDEX] | [SMELL]                                                                  | [REBUILD]                                    |
| :-----: | :----------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `GlobalUsings.cs`, or `global using` in source                           | `Using` item keyed on the reference          |
|  [02]   | `AssemblyInfo.cs`, or `[assembly:]` attributes in source                 | `AssemblyAttribute` items or SDK metadata    |
|  [03]   | Project file restating an SDK default (`Compile` lists, `RootNamespace`) | Deleted                                      |
|  [04]   | Error types outside `Errors.cs` (`Faults.cs`, `Failures.cs`)             | Moved into `Errors.cs`, one reason type each |

## [04]-[NAMESPACES]

Folders are namespaces consumers import, one segment per folder, and each folder is a public API decision as much as a layout:
- Root namespace is the assembly name, and each file declares one file-scoped namespace matching its folder
- Namespaces gather types consumers use in one scenario under their field's term for that domain (`Display`, `Document`, `Render`)
- Types sit in the folder of the narrowest domain containing their concept whatever folders read them, and readers import it by `using`
- Extension blocks sit in the namespace consumers import for their scenario, as a `using` of that namespace brings extension members into scope
- Platform implementations sit beside their seam as types named for their platform technology (`AppKit<Concept>`, `Wpf<Concept>`), one file each
- Generated code takes the namespace of the folder whose concept it serves

| [INDEX] | [SMELL]                                                      | [REBUILD]                                       |
| :-----: | :----------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Platform folder of one implementation (`UI/Mac/Platform.cs`) | `<Technology><Concept>.cs` beside the seam      |
|  [02]   | Nested `public static class` grouping members as a namespace | Domain folder, or members on their owner type   |
|  [03]   | Generated namespace with no folder (`<Assembly>.Interop`)    | Namespace of the folder whose concept it serves |
|  [04]   | Project `Using` item importing the assembly's own namespace  | `using` in each reading file                    |

## [05]-[FILES]

Files hold one concept whole, named for their primary type:
- Files take their primary type's name (`<Type>.cs`) and hold its cases, the static class of its operations, and every type serving it alone
- Closed hierarchies list every case in their one file
- Sibling types a host forces apart, one per host base class, share one file named for their shared concept in plural
- Extension blocks one concept reads sit in that concept's file, and blocks 2 or more concepts read take a file per receiver
- Extension blocks forming public API on a foreign receiver sit in one static class per receiver, `<Receiver><Concept>`, in a file of its name
- `partial` marks a declaration a source generator completes (Thinktecture, Mapperly, `[LibraryImport]`, `[GeneratedRegex]`, `[LoggerMessage]`)
- Hand-written parts of a `partial` type sit in one file, and generated parts stay untracked build output

| [INDEX] | [SMELL]                                                                      | [REBUILD]                                    |
| :-----: | :--------------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `partial` parts of one type across files (`<Type>.<Facet>.cs`, spread cases) | One file per type, sub-concepts as own types |

## [06]-[VISIBILITY]

Access modifiers draw each surface once, at the narrowest scope reaching its readers:

| [INDEX] | [READERS]                    | [MECHANISM]                           |
| :-----: | :--------------------------- | :------------------------------------ |
|  [01]   | One type                     | `private` member or nested type       |
|  [02]   | One file                     | `file` type                           |
|  [03]   | One assembly                 | `internal`, the default               |
|  [04]   | Assembly's own suites        | `internal` under a root targets grant |
|  [05]   | Other assemblies             | `public` on a `sealed` type or union  |
|  [06]   | Other assemblies subclassing | `public` abstract base                |

Public surface is the SDK an outside project reads:
- `public` marks what consumers name: owner types, their cases, the reason type, and entry operations
- Interfaces stand for a seam each platform or host implements in full, and a lone implementation is a concrete type
- Root targets grant `InternalsVisibleTo` to `<Assembly>.Tests` and `<Assembly>.Benchmarks` alone, each row conditioned on its suite existing
- Assemblies granting no suite keep `internal` closed, so `TRZ3015` folds an internal member with one reader into it as `TRZ3001` folds a private one
- Field prefixes (`_camelCase`, `s_camelCase`) are naming, and privacy comes from the modifier

| [INDEX] | [SMELL]                                                                   | [REBUILD]                                                   |
| :-----: | :------------------------------------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | Library granting another library or a product `InternalsVisibleTo`        | One assembly, or shared member made public in the lower one |
|  [02]   | Grant rows in project files, or `[assembly: InternalsVisibleTo]`          | One derived row per kind in root targets                    |
|  [03]   | `public` type no other assembly names                                     | `internal`                                                  |
|  [04]   | `[EditorBrowsable(Never)]`, `Internal`, or `Impl` names on public members | `internal`                                                  |
|  [05]   | Interface with one implementation                                         | Concrete type                                               |
|  [06]   | Unsealed public class no outside assembly subclasses                      | `sealed`                                                    |
|  [07]   | `[TypeForwardedTo]`, or a type kept at an old namespace                   | Consumers reference the declaring assembly and namespace    |

## [07]-[ROSLYN_COMPONENTS]

Analyzers, suppressors, code fixes, and source generators load into the compiler and editor, and take their structure from those hosts:
- Stand-alone Roslyn components are products under `products/developer/roslyn/`, one package carrying every assembly under `analyzers/dotnet/cs/`
- Generators reading properties a library's build files set pack inside that library under `analyzers/dotnet/cs/` (`Rasm.RhinoCommon.Shells`)
- Analyzers, suppressors, and generators form one assembly free of Workspaces references, as every compilation loads it
- Libraries a component reads pack beside it under `analyzers/dotnet/cs/`, as hosts resolve no package dependencies
- Code fixes form a sibling `<Assembly>.CodeFixes` project, as fixes need Workspaces assemblies the editor alone loads
- Fix projects compile their analyzer's `Descriptors.cs` beside `RulePages.cs`, `RuleCodeFix.cs`, and `Analysis/Changes.cs`, and hold no rule logic
- Assembly references from a fix project back to its analyzer would cycle through the analyzer's build-only fix reference
- Types implementing an analyzer, generator, or fix are `internal` or `public`, as hosts refuse to load `file` types
- Generators emit attributes consumers write as post-initialization output marked `[Embedded]` after `AddEmbeddedAttributeDefinition`
- Use `dotnet:coding` for analyzer registration, binding, and fixes

| [INDEX] | [SMELL]                                                                  | [REBUILD]                                        |
| :-----: | :----------------------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | Fix sources pulled from the analyzer folder by glob (`../**/*.Fixes.cs`) | Sibling project folder compiling its own sources |
|  [02]   | Rule logic or a further analyzer source compiled into a fix project      | Fact stored in the diagnostic its fix reads      |
|  [03]   | Workspaces reference in the analyzer assembly                            | Fix project holding the code reading it          |
|  [04]   | Generator attributes in their own assembly or a content file             | Embedded post-initialization output              |
|  [05]   | Stand-alone Roslyn component under `libs/`                               | `products/developer/roslyn/`                     |

## [08]-[NAMES]

Names take these forms, with identifier casing from `docs/Naming.md` and test project suffixes from `docs/DotNet.md`:
- Library NuGet packages take `<Prefix>.<Concept>`, the owner's reserved ID prefix being the one repository word
- Apps, plug-ins, and packed products take their product name, a product family joining its concept (`Taraz.Analyzers`)
- Category words enter an assembly name where they state its concept to an outside reader (`<Prefix>.<Host>.<Concept>`)
- Split parts binding their parent to a dependency take its name (`<Prefix>.<Concept>.<Toolkit>`), and parts adding a concept take its term
- Folders and namespace segments take a domain term of the assembly's field that no enclosing segment states
- Segments naming a set of kinds take the plural (`Commands` holding `Command`), as a type sharing its namespace's name forces qualification
- Segments naming a discipline take its noun (`Display`, `Persistence`)
- Assembly reason types take `<Concept>Reason`, the concept its assembly names

| [INDEX] | [SMELL]                                                                | [REBUILD]                                      |
| :-----: | :--------------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | Repository word past the prefix (`<Prefix>Document`)                   | Concept word alone                             |
|  [02]   | Namespace and type of one name (`Render.Render`)                       | Folder takes the domain term, type its concept |
|  [03]   | Reason type named for a mechanism (`<Concept>Rule`, `<Concept>Faults`) | `<Concept>Reason`                              |

## [09]-[ENFORCEMENT]

| [INDEX] | [CHECK]            | [REFUSES]                                                 | [SOURCE]                                              |
| :-----: | :----------------- | :-------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | `IDE0130`          | Namespace departing from its folder                       | `.config/dotnet/.globalconfig` severity               |
|  [02]   | `IDE0161`          | Block-scoped namespaces                                   | `.editorconfig` `csharp_style_namespace_declarations` |
|  [03]   | `CA1050`           | Types outside a namespace                                 | `.config/dotnet/.globalconfig` severity               |
|  [04]   | `CA1034`           | Public nested types other than union cases                | `.config/dotnet/.globalconfig`, suppressor `TRZS1034` |
|  [05]   | `MA0053`           | Unsealed classes, public ones included                    | `.config/dotnet/.globalconfig` options                |
|  [06]   | `TRZ3001`          | Private members with one reader                           | `products/developer/roslyn/`                          |
|  [07]   | `TRZ3015`          | Ungranted internal members with one reader                | `products/developer/roslyn/`                          |
|  [08]   | `TRZ3014`          | Aliases, except between clashing types of 2 assemblies    | `products/developer/roslyn/`                          |
|  [09]   | `RS1022`, `RS1038` | Workspaces types or references in analyzer assemblies     | `Microsoft.CodeAnalysis.Analyzers`                    |
|  [10]   | `RS1041`           | Compiler extensions targeting other than `netstandard2.0` | `Microsoft.CodeAnalysis.Analyzers`                    |
|  [11]   | `RS1043`           | `file` types implementing analyzers, generators, or fixes | `Microsoft.CodeAnalysis.Analyzers`                    |
|  [12]   | `file-names`       | `.cs` files named after their folder                      | `.config/hk.pkl`                                      |
|  [13]   | `boundaries`       | Libraries referencing products, project cycles            | `nx.json` `conformance.rules`                         |
|  [14]   | `tests-layout`     | BenchmarkDotNet outside benchmark and support roots       | `nx.json` `conformance.rules`                         |
