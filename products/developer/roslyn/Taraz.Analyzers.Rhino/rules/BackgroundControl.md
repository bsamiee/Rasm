# [TRZ2202]

UI-thread member reached off the UI thread, dispatch that access.

## [01]-[REPORTS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => label.Text = "done");
```

## [02]-[KEEPS]

```csharp
internal static Task Shown(Label label) => Task.Run(() => Application.Instance.Invoke(() => label.Text = "done"));
```
