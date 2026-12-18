# [TRZ2025]

Batch mode can have a main window with nobody to answer a modal dialog. A headless guard alone misses that case. A batch guard alone misses headless execution.

## [01]-[REPORTS]

```csharp
static void Prompt(Dialog notice) {
    if (RhinoApp.IsRunningHeadless) return;
    notice.ShowModal();
}
```

## [02]-[KEEPS]

```csharp
static void Prompt(Dialog notice) {
    if (RhinoApp.IsRunningUnattended) return;
    notice.ShowModal();
}
```

Separate guards that exclude both modes also cover the call. The fix replaces a single direct test that guards only the dialog. If the test stores a value, controls other work or appears alongside another mode test, choose the guard at the dialog site.
