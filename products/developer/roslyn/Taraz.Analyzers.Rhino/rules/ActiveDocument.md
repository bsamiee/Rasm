# [TRZ2004]

Active document used where Rhino passes one, use the passed document.

## [01]-[REPORTS]

```csharp
protected override Result RunCommand(RhinoDoc doc, RunMode mode)
    => RhinoDoc.ActiveDoc.Objects.Count == 0 ? Result.Nothing : Result.Success;

RhinoDoc.EndOpenDocument += (_, e) => RhinoEtoApp.MainWindow.Title = e.FileName;
```

## [02]-[KEEPS]

```csharp
protected override Result RunCommand(RhinoDoc doc, RunMode mode)
    => doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber ? Result.Success : Result.Nothing;

internal static int Count() => RhinoDoc.ActiveDoc?.Objects.Count ?? 0;
```
