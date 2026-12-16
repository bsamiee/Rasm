# [TRZ2004]

Use the document already in scope. Rhino for Mac can change the active document during a command. The analyzer needs one unambiguous document, obtained from a parameter or an accessible property of a parameter. A sweep must set both tolerances on every path that reaches it.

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
