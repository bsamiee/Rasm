# [TRZ2024]

Call UI-only Rhino operations on the main thread. In Rhino 9, including Rhino.Inside, `RhinoApp.InvokeRequired` is false on the main thread and true on a worker. `!RhinoApp.IsOnMainThread` identifies the same worker branch.

The rule reports a direct call on that branch, including starting a view recording, opening a document window or pumping the Rhino message loop. The thread that creates a callback does not establish the thread that will run it.

## [01]-[REPORTS]

```csharp
static void Pump(RhinoCore core) {
    if (RhinoApp.InvokeRequired) core.DoEvents();
}
```

## [02]-[KEEPS]

```csharp
static void Pump(RhinoCore core) {
    Action pump = () => core.DoEvents();
    if (RhinoApp.InvokeRequired) RhinoApp.InvokeOnUiThread(pump);
    else pump();
}
```

On a worker, `InvokeOnUiThread` posts the action and returns before it runs. On the main thread it runs the action inline.
