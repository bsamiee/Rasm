# [TRZ2201]

`SystemFonts` and `Fonts` cache each font and share it with the rest of Rhino, so a style set on one changes every control that draws with it. Create an owned font (`OsFonts.Label()`) before making its text resolution independent. `StandardFonts` constructs fonts Grasshopper owns, which take the style.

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
