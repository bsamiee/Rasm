# [RASM_ANALYZERS]

Roslyn analyzers, code fixes, and a source generator that keep C# functional over LanguageExt, Thinktecture, Microsoft.Extensions.Logging, RhinoCommon, and Eto. Every rule reports as an error, and each diagnostic's help link opens its descriptor at the release that reported it.

## [01]-[INSTALL]

`Directory.Packages.props` applies the package to every project under it, as a development dependency no consumer inherits:

```xml
<ItemGroup>
    <GlobalPackageReference Include="Rasm.Analyzers" Version="<version>" />
</ItemGroup>
```

## [02]-[CONFIGURATION]

Global analyzer configuration files set each option, as the rules read global options alone:

| [INDEX] | [KEY]                | [VALUE]                                                                                       |
| :-----: | :------------------- | :-------------------------------------------------------------------------------------------- |
|  [01]   | `RASM3102.sentinels` | `<assembly>:<prefix>` rows joined by `\|`, naming static members an assembly reads as absence |
|  [02]   | `RASM3110.types`     | Documentation IDs joined by `\|`, naming types whose throwing members take a `Try` sibling    |

MSBuild property `PlugInBody` names the assembly path a Rhino plug-in shell loads, and the generator writes a shell for each `PlugInEntry` class once it is set.
