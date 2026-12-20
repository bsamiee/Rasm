# [TRZ2201]

Eto caches fonts from `SystemFonts` and `Fonts`. Grasshopper also shares the standard `Sans` and `Mono` fonts returned by `StandardFonts`. Changing the style of a shared font changes every control that uses it. Create an owned font with `OsFonts.Label()` or `new Font(SystemFont.Label)` before changing its style.

## [01]-[REPORTS]

```csharp
SystemFonts.Label().Style = TextRendering.ResolutionIndependentStyle;
```

```csharp
Font font = Fonts.Sans(12f).WithResolutionIndependentText();
```

## [02]-[KEEPS]

```csharp
using Font font = OsFonts.Label().WithResolutionIndependentText();
```

```csharp
using Font font = new(SystemFont.Label);
font.Style = TextRendering.ResolutionIndependentStyle;
```
