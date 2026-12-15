# [TRZ2038]

Script of a command an SDK member runs, call the member.

## [01]-[REPORTS]

```csharp
internal static bool Undone() => RhinoApp.RunScript("_Undo", echo: false);
```

## [02]-[KEEPS]

```csharp
internal static bool Undone(RhinoDoc document) => document.Undo();

internal static bool Drawn() => RhinoApp.RunScript("_Line 0,0,0 10,0,0", echo: false);
```
