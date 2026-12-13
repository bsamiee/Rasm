using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [MODELS] --------------------------------------------------------------------------

public enum SurfaceContact { Transverse = 0, Tangent = 1 }

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SurfaceCrossing {
    public sealed record Crossing(SurfaceContact Contact, Curve Space, Curve OnA, Curve OnB) : SurfaceCrossing;

    public sealed record Overlap(Curve Space, Curve OnA, Curve OnB) : SurfaceCrossing;

    public sealed record Point(SurfaceContact Contact, Point3d At, Point2d OnA, Point2d OnB) : SurfaceCrossing;

    public sealed record Unknown : SurfaceCrossing;
}

public sealed record SurfaceRegion(Option<Interval> U, Option<Interval> V) {
    internal rasm_rhino_surface_limits Lowered
        => new() { u = U.IfNone(default(Interval)), v = V.IfNone(default(Interval)), restrict_u = U.IsSome, restrict_v = V.IsSome };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfaceIntersections {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<SurfaceCrossing>> Between(Tolerances tolerances, Surface a, Surface b, Option<SurfaceRegion> onA = default, Option<SurfaceRegion> onB = default,
                                                           Option<double> overlapTolerance = default, Option<double> fittingTolerance = default)
        => Native.WithGeometry([a, b], () => {
            using SimpleArrayCurvePointer curves = new();
            Fin<rasm_rhino_surface_crossing[]> reported = DocumentRows.Read<rasm_rhino_surface_crossing[]>(a.ObjectType, context => {
                rasm_rhino_surface_intersection options = new() {
                    tolerance = tolerances.Absolute,
                    overlap = overlapTolerance.IfNone(0d),
                    fitting = fittingTolerance.IfNone(0d),
                    a = onA.Map(static region => region.Lowered).IfNone(default(rasm_rhino_surface_limits)),
                    b = onB.Map(static region => region.Lowered).IfNone(default(rasm_rhino_surface_limits)),
                };
                return NativeMethods.rasm_rhino_modeling_surfaces_intersect((void*)Interop.NativeGeometryConstPointer(a), (void*)Interop.NativeGeometryConstPointer(b),
                    &options, (void*)context, &Receive, (void*)curves.NonConstPointer());
            });
            Curve[] results = curves.ToNonConstArray();
            return reported.Match(
                Succ: rows => Fin.Succ(toSeq(rows.Select(row => Raised(row, results))).Strict()),
                Fail: error => {
                    toSeq(results).Iter(static curve => curve.Dispose());
                    return error;
                });
        });

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void Receive(void* context, rasm_rhino_surface_crossing* rows, nuint count)
        => DocumentRows.Receive(context, () => new ReadOnlySpan<rasm_rhino_surface_crossing>(rows, checked((int)count)).ToArray());

    private static SurfaceCrossing Raised(rasm_rhino_surface_crossing row, Curve[] curves)
        => row.kind switch {
            rasm_rhino_surface_crossing_kind.transverse or rasm_rhino_surface_crossing_kind.tangent =>
                new SurfaceCrossing.Crossing(row.kind is rasm_rhino_surface_crossing_kind.transverse ? SurfaceContact.Transverse : SurfaceContact.Tangent,
                    curves[row.curve_index], curves[row.curve_index + 1], curves[row.curve_index + 2]),
            rasm_rhino_surface_crossing_kind.overlap =>
                new SurfaceCrossing.Overlap(curves[row.curve_index], curves[row.curve_index + 1], curves[row.curve_index + 2]),
            rasm_rhino_surface_crossing_kind.transverse_point or rasm_rhino_surface_crossing_kind.tangent_point =>
                new SurfaceCrossing.Point(row.kind is rasm_rhino_surface_crossing_kind.transverse_point ? SurfaceContact.Transverse : SurfaceContact.Tangent, row.point,
                    new Point2d(row.uv_a.X, row.uv_a.Y), new Point2d(row.uv_b.X, row.uv_b.Y)),
            rasm_rhino_surface_crossing_kind.unknown => new SurfaceCrossing.Unknown(),
        };
}
