# [TRZ2201]

Disposing a cached instance invalidates the same resource for other callers, and a style set on a cached font changes every control that draws with it. Release and restyle resources you own. When a variable can hold a shared or owned resource, separate their lifetimes.

`SystemFonts` and `Fonts` return cached fonts. Create an owned font (`OsFonts.Label()`) before making its text resolution independent.

## [01]-[REPORTS]

```csharp
using Font font = Fonts.Sans(12f);
```

```csharp
IO<Font> Acquired() => use(() => SystemFonts.Label());
```

```csharp
SystemFonts.Label().Style = TextRendering.ResolutionIndependentStyle;
```

## [02]-[KEEPS]

```csharp
using Font font = new(SystemFont.Label);
```

```csharp
using Font font = StandardFonts.Serif(FontSize.Large, FontStyle.None);
```

```csharp
using Font font = OsFonts.Label().WithResolutionIndependentText();
```
