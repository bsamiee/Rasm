# [TRZ2008]

Guard operations that can break on Rhino for Mac. Docking a floated view can destroy it, restoring a named view with a different aspect ratio can abort Rhino, and setting `RhinoView.Size` resizes nothing. Reading the floating state or size is safe.

Rhino on macOS takes the active document from its front window. Assigning `RhinoDoc.ActiveDoc` sets a target only a headless Rhino reads, so pass the document itself or assign it when `RhinoApp.IsRunningHeadless` is true. Applications that start Rhino themselves are not reported.

Document opens can return null before their window is ready. Wait for document readiness before treating an open as failed. In projects declaring a plug-in, the .NET command line holds Rhino's startup assembly alone. Read `NSProcessInfo.ProcessInfo.Arguments` where the project references the macOS SDK, and an environment variable or a plug-in setting elsewhere.

## [01]-[REPORTS]

```csharp
static void Dock(RhinoView view) => view.Floating = false;

static void Widen(RhinoView view) => view.Size = new Size(1920, 1080);

static void Activate(RhinoDoc doc) => RhinoDoc.ActiveDoc = doc;
```

## [02]-[KEEPS]

```csharp
static void Dock(RhinoView view) {
    if (OperatingSystem.IsWindowsVersionAtLeast(10)) view.Floating = false;
}

static bool Floating(RhinoView view) => view.Floating;

static void Target(RhinoDoc doc) {
    if (RhinoApp.IsRunningHeadless) RhinoDoc.ActiveDoc = doc;
}
```

`OperatingSystem.IsOSPlatform` and `IsOSPlatformVersionAtLeast` with a constant platform name, `RuntimeInformation.IsOSPlatform` with an OS platform member, and members marked `SupportedOSPlatformGuard` or `UnsupportedOSPlatformGuard` also establish the platform. A test passed beside the operation to the same call (`iff(OperatingSystem.IsWindows(), …)`) counts too. A failed test for one macOS version leaves other versions possible. The rule recognizes platform attributes that exclude macOS on the method, type or assembly.
