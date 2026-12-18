# [TRZ2024]

Call UI-only Rhino operations on the main thread. Use `RhinoApp.IsOnMainThread` for a thread identity check. `RhinoApp.InvokeRequired` reports whether the UI requires dispatch.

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
    if (RhinoApp.IsOnMainThread) pump();
    else RhinoApp.InvokeOnUiThread(pump);
}
```
