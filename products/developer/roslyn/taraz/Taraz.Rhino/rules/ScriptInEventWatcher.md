# [TRZ2022]

Rhino refuses `RunScript` and `RunMenuScript` while it calls a `RhinoDoc.DeleteRhinoObject` handler. A dispatch that can run inline still enters the script in that handler. Queue the work on the UI thread or for the next idle turn.

## [01]-[REPORTS]

```csharp
RhinoDoc.DeleteRhinoObject += (_, _) => RhinoApp.RunScript("_Line", echo: false);
```

## [02]-[KEEPS]

```csharp
RhinoDoc.DeleteRhinoObject += (_, _) => RhinoApp.Idle += RunWhenIdle;

static void RunWhenIdle(object? sender, EventArgs args) {
    RhinoApp.Idle -= RunWhenIdle;
    _ = RhinoApp.RunScript("_Line", echo: false);
}
```
