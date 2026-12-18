# [TRZ2201]

Disposing a cached instance invalidates the same resource for other callers. Release resources you own. When a variable can hold a shared or owned resource, separate their lifetimes.

## [01]-[REPORTS]

```csharp
using Font font = Fonts.Sans(12f);
```

```csharp
IO<Font> Acquired() => use(() => SystemFonts.Label());
```

## [02]-[KEEPS]

```csharp
using Font font = new(SystemFont.Label);
```

```csharp
using Font font = StandardFonts.Serif(FontSize.Large, FontStyle.None);
```
