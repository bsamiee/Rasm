# [TRZ3009]

Project declaration hides a package name, rename the declaration.

Roslyn resolves the qualifier and the hiding symbol where the name occurs. An unrelated namespace or static import in another file cannot establish a collision.

Members and parameters keep names their external base or interface declares, as a rename there breaks the override or its callers by name.

## [01]-[REPORTS]

```csharp
using LanguageExt;
using static LanguageExt.Prelude;

internal static class Painter {
    internal static Unit Painted(int unit) => Prelude.unit;
}
```

## [02]-[KEEPS]

```csharp
using System.Drawing;
using Eto.Drawing;

internal static class Palette {
    internal static System.Drawing.Color Red => System.Drawing.Color.Red;
}
```
