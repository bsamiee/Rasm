# [TRZ2203]

Set resolution-independent text on a font you own. Use the Grasshopper keyboard helpers when selecting the platform command modifier with the same rules.

## [01]-[REPORTS]

```csharp
Font font = SystemFonts.Label().WithResolutionIndependentText();
bool copy = keys.HasFlag(HostUtils.RunningOnOSX ? Keys.Application : Keys.Control);
```

## [02]-[KEEPS]

```csharp
using Font font = OsFonts.Label();
bool copy = keys.HasCommand();
bool physicalControl = keys.HasFlag(Keys.Control);
```
