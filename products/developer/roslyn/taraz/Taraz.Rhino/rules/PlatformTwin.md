# [TRZ2203]

Measure the line height of Grasshopper fonts in logical pixels. Use the Grasshopper keyboard helpers when selecting the platform command modifier. Schedule viewport redraws through Grasshopper during a component solve.

## [01]-[REPORTS]

```csharp
bool copy = keys.HasFlag(HostUtils.RunningOnOSX ? Keys.Application : Keys.Control);
float lineHeight = StandardFonts.Sans(FontSize.Normal, FontStyle.None).LineHeight;
```

## [02]-[KEEPS]

```csharp
bool copy = keys.HasCommand();
bool physicalControl = keys.HasFlag(Keys.Control);
float lineHeight = StandardFonts.Sans(FontSize.Normal, FontStyle.None).ComputeLineHeight();
```
