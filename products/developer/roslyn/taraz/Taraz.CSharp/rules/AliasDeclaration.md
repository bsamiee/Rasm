# [TRZ3014]

Alias declaration, use the declared name or type shape.

Local aliases need both external types in one file. Global aliases can disambiguate uses across separate files. Import declarations alone do not count as uses.

Types from different namespaces that share a name can each take an alias, and those aliases stay.

## [01]-[REPORTS]

```csharp
using Stamp = System.DateTime;

internal static class Clock {
    internal static Stamp Made => default;
}
```

## [02]-[KEEPS]

```csharp
using Eto.Drawing;
using DrawingColor = System.Drawing.Color;

internal static class Palette {
    internal static Color Shown => Colors.Blue;
    internal static DrawingColor Printed => DrawingColor.Red;
}
```

```csharp
using EtoColor = Eto.Drawing.Color;
using DrawingColor = System.Drawing.Color;

internal static class Palette {
    internal static EtoColor Shown => default;
    internal static DrawingColor Printed => DrawingColor.Red;
}
```
