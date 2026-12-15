# [TRZ2202]

Eto control touched off the UI thread, dispatch that access.

## [01]-[REPORTS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => label.Text = "done");
```

## [02]-[KEEPS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => Application.Instance.Invoke(() => label.Text = "done"));
```
