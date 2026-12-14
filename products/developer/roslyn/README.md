# Taraz analyzers for C#

Choose the package that covers the APIs your project uses. Both can run in the same compilation.

| Package | Coverage |
| --- | --- |
| `Taraz.Analyzers` | C# expressions, declarations, state, resource ownership, LanguageExt, Thinktecture, Mapperly, and banned APIs |
| `Taraz.Analyzers.Rhino` | RhinoCommon document and geometry lifetimes, Grasshopper 2, and Eto UI dispatch |

## Use in a project

Add a `PackageReference` to the consuming project with `PrivateAssets="all"`. Set the version in the reference or in your central package file. Each package includes its own code fixes. The Rhino package works independently and leaves the choice of host SDK to the project.

Run `dotnet build` to report diagnostics. The compiler and editor must support the version of Roslyn used to build the analyzer. If the compiler reports `CS9057`, check the SDK selected by `dotnet --version` in the project directory and the compiler used by your editor.

## Review a finding

Follow the diagnostic’s help link to its rule page or the matching source template. Taraz reports rule violations as errors by default. Rules that can safely rewrite the expression offer a quick fix in the editor. To apply one rule’s fixes across a project, pass its ID to `dotnet format analyzers --diagnostics` and review the diff. When both packages report issues in one file, run the command separately for each package’s IDs.
