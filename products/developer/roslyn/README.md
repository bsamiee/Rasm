# [TARAZ_ANALYZERS]

Taraz analyzers report C# rule violations as errors, and both packages run in one compilation:

| [INDEX] | [PACKAGE]               | [COVERAGE]                                                                                                     |
| :-----: | :---------------------- | :------------------------------------------------------------------------------------------------------------- |
|  [01]   | `Taraz.Analyzers`       | C# expressions, declarations, state, resource ownership, LanguageExt, Thinktecture, Mapperly, and banned APIs |
|  [02]   | `Taraz.Analyzers.Rhino` | RhinoCommon document and geometry lifetimes, Grasshopper 2, and Eto UI dispatch                               |

## [01]-[USE]

Add a `PackageReference` with `PrivateAssets="all"` and its version in the reference or the central package file. Each package includes its code fixes, and the Rhino package leaves the host SDK choice to the project.

`dotnet build` reports diagnostics. Compilers and editors must support the Roslyn version the analyzers build against, and `CS9057` means the SDK `dotnet --version` prints in the project folder or the editor's compiler is older.

## [02]-[FINDINGS]

Each diagnostic's help link opens its rule page or source template. Rules with a safe rewrite offer an editor quick fix, and `dotnet format analyzers --diagnostics <id>` applies one rule's fixes across a project. When both packages report in one file, run the command once per package's IDs.
