# [TRZ2022]

Rhino script runs inside an event watcher, queue it for `Idle`.

## [01]-[REPORTS]

```csharp
RhinoDoc.DeleteRhinoObject += (_, _) => RhinoApp.RunScript("_Line", echo: false);
```

## [02]-[KEEPS]

```csharp
RhinoDoc.DeleteRhinoObject += (_, _) => RhinoApp.Idle += (_, _) => RhinoApp.RunScript("_Line", echo: false);
```
