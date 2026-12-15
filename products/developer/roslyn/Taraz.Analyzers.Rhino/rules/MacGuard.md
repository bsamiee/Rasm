# [TRZ2008]

macOS-breaking member outside a platform guard, guard or replace it.

## [01]-[REPORTS]

```csharp
internal static void Dock(RhinoView view) => view.Floating = false;
```

## [02]-[KEEPS]

```csharp
internal static void Dock(RhinoView view) {
    if (OperatingSystem.IsWindows()) view.Floating = false;
}
```
