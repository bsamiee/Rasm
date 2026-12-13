using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record CurveSymmetry {
    public sealed record Reflection(Plane Mirror) : CurveSymmetry;

    public sealed record Rotation(Plane Axis, Option<double> Radius) : CurveSymmetry;

    [SupportedOSPlatform("macos")]
    public unsafe Step<NurbsCurve> Apply(Tolerances tolerances) {
        (Plane axis, Option<double> radius, bool rotate) = Switch(
            reflection: static reflection => (reflection.Mirror, Option<double>.None, false),
            rotation: static rotation => (rotation.Axis, rotation.Radius, true));
        return Step.Derived<NurbsCurve>(curve => Native.Made<NurbsCurve>(curve, (source, made) =>
            NativeMethods.rasm_rhino_modeling_curve_symmetry_set(source, axis, Conversions.Unset(radius), tolerances.Absolute, rotate, made)));
    }

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<Plane>> Mirrors(Tolerances tolerances, NurbsCurve curve)
        => Native.WithGeometry([curve], () => {
            using SimpleArrayPlane planes = new();
            rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_curve_symmetry_read((void*)Interop.NativeGeometryConstPointer(curve),
                tolerances.Absolute, tolerances.Angle, (void*)planes.NonConstPointer());
            return status.ToFin(curve.ObjectType, unit).Map(_ => toSeq(planes.ToArray()));
        });
}
