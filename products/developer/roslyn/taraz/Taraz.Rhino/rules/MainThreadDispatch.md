# [TRZ2024]

Call UI-only Rhino operations on the main thread. In Rhino 9, including Rhino.Inside, `RhinoApp.InvokeRequired` is false on the main thread and true on a worker. `!RhinoApp.IsOnMainThread` identifies the same worker branch.

Findings cover direct calls and property access on the worker branch, including starting a view recording, opening a document window, adding document objects to a clipping drawing, or pumping Rhino's message loop. Threads creating a callback do not establish which thread runs it.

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
