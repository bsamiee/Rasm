using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveSymmetry {
    public sealed record Reflection(Plane Mirror) : CurveSymmetry;

    public sealed record Rotation(Plane Axis, Option<double> Radius) : CurveSymmetry;

    internal rhino_curve_symmetry Lowered(double tolerance)
        => this switch {
            Reflection { Mirror: var mirror } => new() { plane = mirror, radius = RhinoMath.UnsetValue, tolerance = tolerance, rotate = false },
            Rotation { Axis: var axis, Radius: var radius } => new() { plane = axis, radius = Conversions.Unset(radius), tolerance = tolerance, rotate = true },
        };

    public static unsafe IO<Seq<Plane>> Mirrors(Tolerances tolerances, NurbsCurve curve)
        => Calls.OnGeometry([curve], IO.lift(() => Native.Rows<Plane, Plane>(curve.ObjectType, static plane => plane, planes =>
            ModelingNative.rhino_curve_symmetries_read((void*)Interop.NativeGeometryConstPointer(curve), tolerances.Absolute, tolerances.Angle, *planes), curve)));
}
