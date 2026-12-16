# [TRZ3014]

Alias declaration, use the declared name or type shape.

A local alias needs both external types in the same file. A global alias can disambiguate uses in separate files. Import declarations alone do not count as uses.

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
