# [TRZ2202]

Dispatch Eto control access and Rhino UI operations to the UI thread. A callback from an event watcher configured to include headless documents can also run on a worker. Use a dispatcher for any UI access or UI document change in that callback.

## [01]-[REPORTS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => label.Text = "done");
```

## [02]-[KEEPS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => Application.Instance.Invoke(() => label.Text = "done"));
```

```csharp
internal static Task ShowIfOnUiThread(Label label) => Task.Run(() => {
    if (!RhinoApp.InvokeRequired) label.Text = "done";
});
```
