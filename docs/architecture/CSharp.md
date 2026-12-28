# [CSHARP]

Division of C# code into categories, assemblies, namespaces, folders, and files, and the visibility each boundary draws.

Use [API design](../API.md) for what callers need from an assembly, [File organization](../FileOrganization.md) and [Naming](../Naming.md) for rules every language shares, and [DotNet](../DotNet.md) for project files, MSBuild placement, and packing.

## [01]-[CATEGORIES]

Library paths read `libs/dotnet/<category>/<Assembly>/<Folder>/<Type>.cs`. Category folders hold assembly folders and at most one `Directory.Build.props`, setting what every assembly of the category shares (a host switch, a native library).

## [02]-[PACKAGES]

Assemblies are the packages .NET references, versions, packs, and hides behind `internal`:
- Each assembly is one SDK-style project in a folder of its name, the SDK deriving `AssemblyName`, `RootNamespace`, and `PackageId` from it
- Executables, plug-ins, and stand-alone tools are products under `products/`, and a generator one library packs is a project beside that library
- Products reference libraries and the projects of their own product
- Contracts outside packages implement split into an `.Abstractions` assembly free of implementation dependencies

Divide a concept by its callers. Write what someone installs each part to do, then list the packages and native libraries that caller loads:

| [INDEX] | [CASE]                                                            | [DIVISION]                                            |
| :-----: | :---------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Part needs a dependency its neighbors' callers never use          | Package from the first type that names the dependency |
|  [02]   | Part's callers load dependencies the part never names             | Package over the lightest part                        |
|  [03]   | Parts share a dependency, and different callers install them      | Package each                                          |
|  [04]   | Parts with the same callers call each other or share `internal`   | One package                                           |
|  [05]   | Part adds no dependency, and its readers already load the package | Folder                                                |

- Dependencies worth a package are host SDKs, UI toolkits, native libraries, storage engines, exporters, and target frameworks
- Lightest part, which every other part references, keeps the concept's name and holds at its root what they all read (errors, host calls, units)
- Types of `<Prefix>.<Concept>` need no `using` inside `<Prefix>.<Concept>.<Part>`, as C# searches enclosing namespaces
- Assemblies raise the reasons of the part they extend, and declare a reason type of their own for causes that part cannot name
- Lightest part binding a native library installs it, and every assembly binding it releases at one version, as a process loads a single copy

Parts reference lighter parts alone. Circles between parts with different callers break at the member that closes them:
- Type both read -> the lighter part
- Case of a closed type that names the heavier part -> type of the heavier part
- Behavior the heavier part supplies -> open value or function the lighter part declares and receives
- Operation of the heavier part on the lighter one's type -> extension block in the heavier part

| [INDEX] | [SMELL]                                                         | [REBUILD]                                                    |
| :-----: | :-------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Light part of a split named for a mechanism (`.Api`, `.Shared`) | Concept name on the light part, dependency name on the heavy |
|  [02]   | Project folder inside another project folder (`CodeFixes/`)     | Sibling folder in the category                               |
|  [03]   | Reference to a toolkit for value types it declares              | Package of those types, referenced by both                   |

## [03]-[ENTRY_FILES]

C# reads no source file as an assembly root: the project file declares each assembly, and the SDK compiles every `.cs` file beneath its folder:
- Project files state what departs from folder props (`Version`, `Description`, references) and list no source
- Assemblies with domain folders hold at root the project file, `Errors.cs`, and the types their folders share
- `Errors.cs` holds the assembly's reason type, and in the library owning the generic error, that error and its contract
- Executables hold `Program.cs`, one static `Program` whose expression-bodied `Main` runs one composed effect, in place of top-level statements
- Plug-ins hold one `internal` type declaring their definition, in a file of its name at root, and a generator writes the types the host discovers
- Global usings are `Using` items root targets key on a direct reference, and assembly attributes are `AssemblyAttribute` items
- `buildTransitive/<PackageId>.props` and `.targets` hold MSBuild integration a package imports into consumers, as NuGet imports that name alone
- Sources a package compiles into each consumer (a native library resolver) pack into `buildTransitive/`

| [INDEX] | [SMELL]                                                                  | [REBUILD]                                 |
| :-----: | :----------------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | `GlobalUsings.cs`, or `global using` in source                           | `Using` item keyed on the reference       |
|  [02]   | `Using` item in a project file                                           | `using` in each reading file              |
|  [03]   | `AssemblyInfo.cs`, or `[assembly:]` attributes in source                 | `AssemblyAttribute` items or SDK metadata |
|  [04]   | Project file restating an SDK default (`Compile` lists, `RootNamespace`) | Deleted                                   |
|  [05]   | Reason type outside `Errors.cs` (`Faults.cs`, `<Concept>Reason.cs`)      | Moved into `Errors.cs`                    |

## [04]-[NAMESPACES]

Folders are namespaces consumers import, one segment per folder, and each folder is a public API decision as much as a layout:
- Root namespace is the assembly name, and each file declares one file-scoped namespace matching its folder
- Namespaces gather types consumers use in one scenario under their field's term for that domain (`Display`, `Document`, `Render`)
- Types sit in the folder of the narrowest domain containing their concept whatever folders read them, and readers import it by `using`
- Extension blocks sit in the namespace consumers import for their scenario, as a `using` of that namespace brings extension members into scope
- Platform implementations sit beside their seam as types named for their platform technology (`AppKit<Concept>`, `Wpf<Concept>`), one file each
- Generated code takes the namespace of the folder whose concept it serves

| [INDEX] | [SMELL]                                                      | [REBUILD]                                               |
| :-----: | :----------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Platform folder of one implementation (`UI/Mac/Platform.cs`) | `<Technology><Concept>.cs` beside the seam              |
|  [02]   | Nested `public static class` grouping members as a namespace | Domain folder, or members on their owner type           |
|  [03]   | Generated namespace with no folder (`<Assembly>.Interop`)    | Namespace of the folder whose concept it serves         |
|  [04]   | One subject in 2 folders (`Effects/Warping`, `Warping`)      | Subject's own folder, `Effects` holding its model alone |

## [05]-[FILES]

Files hold one concept whole:
- Files take their primary type's name (`<Type>.cs`) and hold its cases, the static class of its operations, and every type serving it alone
- Files of related types with no primary one take the term those types share, in plural for kinds of one concept (`Gamuts.cs`)
- Closed hierarchies list every case in their one file, and long work of one case sits in a type named for what it computes, in a file of its own
- Extension blocks one concept reads sit in that concept's file, and blocks 2 or more concepts read take a file per receiver
- Extension blocks forming public API on a foreign receiver sit in one static class per receiver, `<Receiver><Concept>`, in a file of its name
- `partial` marks a declaration a source generator completes (Thinktecture, Mapperly, `[LibraryImport]`, `[GeneratedRegex]`, `[LoggerMessage]`)
- Hand-written parts of a `partial` type sit in one file, and generated parts stay untracked build output

| [INDEX] | [SMELL]                                                                      | [REBUILD]                                    |
| :-----: | :--------------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `partial` parts of one type across files (`<Type>.<Facet>.cs`, spread cases) | One file per type, sub-concepts as own types |

## [06]-[VISIBILITY]

Access modifiers follow who the contract serves, and implementation details take the narrowest scope reaching their readers:

| [INDEX] | [READERS]                    | [MECHANISM]                           |
| :-----: | :--------------------------- | :------------------------------------ |
|  [01]   | One type                     | `private` member or nested type       |
|  [02]   | One file                     | `file` type                           |
|  [03]   | One assembly                 | `internal`, the default               |
|  [04]   | Assembly's own suites        | `internal` under a root targets grant |
|  [05]   | Clients outside the assembly | `public` on a `sealed` type or union  |
|  [06]   | Clients supplying subclasses | `public` abstract base                |

Public API is what a project outside the repository constructs, matches, receives, and calls:
- `public` marks owner types, their cases, results, options, the reason type, and operations, whether or not an assembly here calls them
- Public types nest in another type as cases of its closed record or union alone
- Repeated tuples become a named type once they are one value with operations of its own
- Tuple elements a host reads by name to bind an override keep the host's spelling
- Flags enums name their zero `None`
- Interfaces stand for contracts hosts or clients implement, and a lone internal implementation is a concrete type
- Products make public the types their host constructs by reflection (a Rhino panel), and nothing else
- Root targets grant `InternalsVisibleTo` to `<Assembly>.Tests`, `<Assembly>.Pure.Tests`, and `<Assembly>.Benchmarks` alone
- `TNET0102` folds an `internal` member with one reader into it as `TNET0101` folds a `private` one, and a member a granted assembly reaches stays

| [INDEX] | [SMELL]                                                                   | [REBUILD]                                                   |
| :-----: | :------------------------------------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | Library granting another library or a product `InternalsVisibleTo`        | One assembly, or shared member made public in the lower one |
|  [02]   | Grant rows in project files, or `[assembly: InternalsVisibleTo]`          | One derived row per kind in root targets                    |
|  [03]   | `internal` case, option, or result of a `public` operation                | `public`, constructor `internal` under a factory            |
|  [04]   | `[EditorBrowsable(Never)]`, `Internal`, or `Impl` names on public members | `internal`                                                  |
|  [05]   | Interface one type implements, open to no host or client                  | Concrete type                                               |
|  [06]   | Unsealed public class stating no contract for subclasses                  | `sealed`                                                    |
|  [07]   | `[TypeForwardedTo]`, or a type kept at an old namespace                   | Consumers reference the declaring assembly and namespace    |
|  [08]   | `public` cache, registry, parse step, or generated entry                  | `internal`                                                  |
|  [09]   | Public nested type that is no case (`<Type>.Options`)                     | Type of its folder's namespace, or `private`                |

## [07]-[ROSLYN_COMPONENTS]

Analyzers, suppressors, code fixes, and source generators load into the compiler and editor, and take their structure from those hosts:
- Stand-alone Roslyn components pack one package each under `analyzers/dotnet/roslyn<version>/cs/`
- Generators reading properties a library's build files set pack inside that library under `analyzers/dotnet/cs/`
- Analyzers, suppressors, and code fixes form one assembly, as compilers instantiate only types marked `[DiagnosticAnalyzer]`, suppressors included
- Libraries a component reads pack beside it in its folder, as hosts resolve no package dependencies
- Types implementing an analyzer, generator, or fix are `internal` or `public`, as hosts refuse to load `file` types
- Generators emit attributes consumers write as post-initialization output marked `[Embedded]` after `AddEmbeddedAttributeDefinition`
- Use [Lint plugins](../LintPlugins.md) for folders, rules, and fixes of analyzers, and `dotnet:coding` for their registration and binding

| [INDEX] | [SMELL]                                                      | [REBUILD]                                    |
| :-----: | :----------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `<Assembly>.CodeFixes` project beside its analyzer           | Code fixes inside the analyzer assembly      |
|  [02]   | Workspaces type reached from an analyzer type                | Code reading it inside a `CodeFixProvider`   |
|  [03]   | Analyzer discovery by reflection over the assembly's types   | `[DiagnosticAnalyzer]` on each analyzer type |
|  [04]   | Generator attributes in their own assembly or a content file | Embedded post-initialization output          |

## [08]-[NAMES]

Names take these forms beside the casing in [Naming](../Naming.md):
- `I` opens an interface and `T` a type parameter (`IRenderer`, `TValue`)
- Acronyms of 2 letters stay capitals and longer ones take word casing (`IOStream`, `HtmlNode`)
- ClangSharp bindings and `LibraryImport` declarations keep the native name, enum members losing the enum's prefix (`rhino_status.done`)
- Category words enter an assembly name where they state its concept to an outside reader (`<Prefix>.<Host>.<Concept>`)
- Split parts binding their parent to a dependency take its name (`<Prefix>.<Concept>.<Toolkit>`), and parts adding a concept take its term
- Folders and namespace segments take a domain term of the assembly's field that no enclosing segment states
- Segments naming a set of kinds take the plural (`Commands` holding `Command`), and segments naming a discipline take its noun (`Persistence`)
- Reason types take `<Concept>Reason`, the concept their assembly names, never a mechanism (`<Concept>Rule`, `<Concept>Faults`)

## [09]-[ENFORCEMENT]

| [INDEX] | [CHECK]      | [REFUSES]                                                 | [SOURCE]                                               |
| :-----: | :----------- | :-------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | `IDE0130`    | Namespace departing from its folder                       | `.config/dotnet/.globalconfig` severity                |
|  [02]   | `IDE0161`    | Block-scoped namespaces                                   | `.editorconfig` `csharp_style_namespace_declarations`  |
|  [03]   | `CA1050`     | Types outside a namespace                                 | `.config/dotnet/.globalconfig` severity                |
|  [04]   | `CA1034`     | Public nested types other than union cases                | `.config/dotnet/.globalconfig`, suppressor `TNETS0004` |
|  [05]   | `MA0053`     | Unsealed classes, public ones included                    | `.config/dotnet/.globalconfig` options                 |
|  [06]   | `TNET0101`   | Private members with one reader                           | `products/developer/roslyn/`                           |
|  [07]   | `TNET0102`   | Ungranted internal members with one reader                | `products/developer/roslyn/`                           |
|  [08]   | `TNET0107`   | Aliases, except between clashing types of 2 assemblies    | `products/developer/roslyn/`                           |
|  [09]   | `RS1022`     | Workspaces types reached from analyzer types              | `.config/dotnet/.globalconfig` relaxed validation      |
|  [10]   | `RS1041`     | Compiler extensions targeting other than `netstandard2.0` | `Microsoft.CodeAnalysis.Analyzers`                     |
|  [11]   | `RS1043`     | `file` types implementing analyzers, generators, or fixes | `Microsoft.CodeAnalysis.Analyzers`                     |
|  [12]   | `boundaries` | Libraries referencing products, project cycles            | `.config/nx.json` `conformance.rules`                  |
