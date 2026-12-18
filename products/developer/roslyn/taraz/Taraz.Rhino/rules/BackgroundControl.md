# [TRZ2202]

Dispatch Eto control access, Rhino UI operations, and `RhinoDoc.RuntimeData` access to the UI thread. Pool callbacks, timers, and parallel loops run on workers, and code after `ConfigureAwait(false)` can resume on one. Plain awaits resume on the thread that started them. Callbacks of an event watcher including headless documents can also run on a worker, where object edits need a dispatcher too.

Main-thread guards hold until the next `ConfigureAwait(false)`. Custom awaiters resume where their author decides, so code after one goes unreported. `UiDispatch` rows in `MemberRoles` files list dispatching effect properties, as in `TRZ2301`.

## [01]-[REPORTS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => label.Text = "done");
```

```csharp
internal static async Task Loaded(Label label, Task<string> text) {
    string loaded = await text.ConfigureAwait(false);
    label.Text = loaded;
}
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

```csharp
internal static async Task Loaded(Label label, Task<string> text) => label.Text = await text;
```
