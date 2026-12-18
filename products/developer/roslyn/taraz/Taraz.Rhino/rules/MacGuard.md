# [TRZ2008]

Guard operations that can break on Rhino for Mac. Docking a floated view can destroy it, and restoring a named view with a different aspect ratio can abort Rhino. Reading the floating state is safe.

Document opens can return null before their window is ready. Wait for document readiness before treating an open as failed. In plug-ins, the .NET command line can hold only Rhino's startup assembly. Read `NSProcessInfo.ProcessInfo.Arguments` for macOS process arguments.

## [01]-[REPORTS]

```csharp
static void Dock(RhinoView view) => view.Floating = false;
```

## [02]-[KEEPS]

```csharp
static void Dock(RhinoView view) {
    if (OperatingSystem.IsWindows()) view.Floating = false;
}

static bool Floating(RhinoView view) => view.Floating;
```

`OperatingSystem.IsOSPlatform` with a constant platform name and `RuntimeInformation.IsOSPlatform` with an OS platform member also establish the platform. The rule recognizes platform attributes that exclude macOS on the method, type or assembly.
