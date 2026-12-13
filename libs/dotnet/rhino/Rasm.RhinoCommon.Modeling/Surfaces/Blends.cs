using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record BlendCenter {
    public sealed record Automatic : BlendCenter;

    public sealed record Position(Point3d Point) : BlendCenter;

    public sealed record Oriented(Point3d Point, Vector3d Normal) : BlendCenter;
}

public enum BlendContinuity { Position = 0, Tangency = 1, Curvature = 2 }

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blends {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<NurbsSurface>> Multi(Tolerances tolerances, Seq<Curve> boundaries, int spans, BlendContinuity continuity, BlendCenter center)
        => Native.WithGeometry(boundaries.Map<GeometryBase>(static boundary => boundary), () => {
            using SimpleArrayCurvePointer profile = new(boundaries);
            using SimpleArrayGeometryPointer surfaces = new();
            rasm_rhino_multiblend options = center.Switch(
                automatic: static _ => new rasm_rhino_multiblend { kind = rasm_rhino_multiblend_center_kind.automatic },
                position: static value => new rasm_rhino_multiblend { kind = rasm_rhino_multiblend_center_kind.center, center = value.Point },
                oriented: static value => new rasm_rhino_multiblend { kind = rasm_rhino_multiblend_center_kind.center_and_normal, center = value.Point, normal = value.Normal }) with { tolerance = tolerances.Absolute, spans = spans, continuity = (int)continuity };
            rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_multi_blend_create((void*)profile.ConstPointer(), &options, (void*)surfaces.NonConstPointer());
            return status.ToFin(boundaries.Count, unit).Map(_ => toSeq(surfaces.ToNonConstArray().Cast<NurbsSurface>()).Strict());
        });
}
