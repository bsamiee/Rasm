# [TRZ2025]

Modal dialog guarded by one unattended mode, test `IsRunningUnattended`.

## [01]-[REPORTS]

```csharp
internal static void Prompted(Dialog notice) {
    if (RhinoApp.IsRunningHeadless) return;
    notice.ShowModal();
}
```

## [02]-[KEEPS]

```csharp
internal static void Prompted(Dialog notice) {
    if (RhinoApp.IsRunningUnattended) return;
    notice.ShowModal();
}
```
