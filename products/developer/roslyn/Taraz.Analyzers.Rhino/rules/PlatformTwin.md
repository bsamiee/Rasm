# [TRZ2203]

Set resolution-independent text on a font you own and measure line height in logical pixels. Use the Grasshopper keyboard helpers when selecting the platform command modifier. Schedule viewport redraws through Grasshopper during a component solve.

## [01]-[REPORTS]

```csharp
Font font = SystemFonts.Label().WithResolutionIndependentText();
bool copy = keys.HasFlag(HostUtils.RunningOnOSX ? Keys.Application : Keys.Control);
float lineHeight = StandardFonts.Sans(FontSize.Normal, FontStyle.None).LineHeight;
```

## [02]-[KEEPS]

```csharp
using Font font = OsFonts.Label();
bool copy = keys.HasCommand();
bool physicalControl = keys.HasFlag(Keys.Control);
float lineHeight = StandardFonts.Sans(FontSize.Normal, FontStyle.None).ComputeLineHeight();
```
