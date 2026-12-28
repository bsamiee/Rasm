using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Hatches {
    public static IO<Hatch> Create(Rhino.Geometry.Plane plane, Curve outerLoop, Seq<Curve> innerLoops, int patternIndex, double rotationRadians, double scale)
        => IO.lift(() => Fault.Unless(plane.IsValid && scale is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, (plane, scale)))
            .Bind(_ => Scopes.Acquired(Calls.Of(() => Hatch.Create(plane, outerLoop, innerLoops, patternIndex, rotationRadians, scale))))
            .OnMainThread;

    public static IO<Seq<Hatch>> Create(Seq<Curve> curves, int patternIndex, double rotationRadians, double scale, double tolerance)
        => IO.lift(() => Fault.Unless(!curves.IsEmpty && scale is > 0d and < double.PositiveInfinity && tolerance is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (scale, tolerance)))
            .Bind(_ => Scopes.Acquired(Calls.Many(() => Hatch.Create(curves, patternIndex, rotationRadians, scale, tolerance))))
            .OnMainThread;

    public static IO<Hatch> CreateFromBrep(Brep brep, int faceIndex, int patternIndex, double rotationRadians, double scale, Point3d basePoint)
        => IO.lift(() => Fault.Unless(faceIndex >= 0 && faceIndex < brep.Faces.Count && scale is > 0d and < double.PositiveInfinity && basePoint.IsValid,
                RhinoReason.OutOfRange, (faceIndex, scale, basePoint)))
            .Bind(_ => Scopes.Acquired(Calls.Of(() => Hatch.CreateFromBrep(brep, faceIndex, patternIndex, rotationRadians, scale, basePoint))))
            .OnMainThread;

    public static IO<Seq<Curve>> Curves2d(Hatch hatch, bool outer = true)
        => Scopes.Acquired(Calls.Many(() => hatch.Get2dCurves(outer), minimum: 0)).OnMainThread;

    public static IO<Seq<Curve>> Curves3d(Hatch hatch, bool outer = true)
        => Scopes.Acquired(Calls.Many(() => hatch.Get3dCurves(outer), minimum: 0)).OnMainThread;

    public static IO<Option<ColorGradient>> GradientFill(Hatch hatch)
        => IO.lift(() => Optional(hatch.GetGradientFill())).OnMainThread;

    public static IO<Unit> SetGradientFill(Hatch hatch, ColorGradient fill)
        => IO.lift(() => hatch.SetGradientFill(fill)).OnMainThread;

    public static IO<Brep> ToBrep(Hatch hatch)
        => Scopes.Acquired(Calls.Of(hatch.ToBrep)).OnMainThread;
}
