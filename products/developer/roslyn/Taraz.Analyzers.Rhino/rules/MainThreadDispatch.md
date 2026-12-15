# [TRZ2024]

UI dispatch depends on the Rhino main frame.

## [01]-[REPORTS]

```csharp
internal static void Dispatched(Action action) {
    if (RhinoApp.InvokeRequired) RhinoApp.InvokeOnUiThread(action);
}
```

## [02]-[KEEPS]

```csharp
internal static void Dispatched(Action action) {
    if (!RhinoApp.IsOnMainThread) Application.Instance.Invoke(action);
}
```
