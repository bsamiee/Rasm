# [TRZ2004]

Use the document already in scope. Rhino for Mac can change the active document during a command, and a headless document is never the active one in a window. The analyzer needs one unambiguous document, obtained from a parameter, an accessible property of a parameter, or a local holding a document created headlessly. Reads reached only after a null test or a failed type test of that document fall back to the active one, as the document is absent there.

Some geometry members read tolerances from the active document. Sweeps must set both tolerances on every path that reaches them. `Brep.CreateContourCurves` and the interval overload of `Curve.DivideAsContour` take no tolerance, and `Intersection.BrepPlane` and `Intersection.CurvePlane` do. Lofts other than `LoftType.Straight` are reported beside a headless document.

`RhinoObject.CreateSections` simplifies its curves with the angle tolerance of the active document, and on macOS it crashes Rhino when there is none. The rule reports it on an object of a headless document unless the code first compares that document with the active one or sets it as the target of a headless run.

## [01]-[REPORTS]

```csharp
protected override Result RunCommand(RhinoDoc doc, RunMode mode)
    => RhinoDoc.ActiveDoc.Objects.Count == 0 ? Result.Nothing : Result.Success;

RhinoDoc.EndOpenDocument += (_, e) => RhinoEtoApp.MainWindow.Title = e.FileName;

static Brep[] Swept(RhinoDoc doc, Curve rail, Curve shape) => new SweepOneRail().PerformSweep(rail, shape);

static Curve[] Section(RhinoDoc doc, Brep brep, Plane plane) => Brep.CreateContourCurves(brep, plane);

static GeometryBase[] Section(string path, Guid id, Plane plane) {
    using RhinoDoc doc = RhinoDoc.OpenHeadless(path);
    return doc.Objects.FindId(id).CreateSections(plane, "Section", doc.ModelAbsoluteTolerance, out _);
}
```

## [02]-[KEEPS]

```csharp
protected override Result RunCommand(RhinoDoc doc, RunMode mode)
    => doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber ? Result.Success : Result.Nothing;

internal static int Count() => RhinoDoc.ActiveDoc?.Objects.Count ?? 0;

internal static int Count(RhinoDoc? doc) => (doc ?? RhinoDoc.ActiveDoc)?.Objects.Count ?? 0;

internal static int Count(RhinoDoc? doc) => doc is RhinoDoc held ? held.Objects.Count : RhinoDoc.ActiveDoc?.Objects.Count ?? 0;

static Brep[] Swept(RhinoDoc doc, Curve rail, Curve shape)
    => new SweepOneRail { SweepTolerance = doc.ModelAbsoluteTolerance, AngleToleranceRadians = doc.ModelAngleToleranceRadians }.PerformSweep(rail, shape);

static bool Section(RhinoDoc doc, Brep brep, Plane plane, out Curve[] curves)
    => Intersection.BrepPlane(brep, plane, doc.ModelAbsoluteTolerance, out curves, out _);
```
