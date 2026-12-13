using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SmoothOptions(double Factor, bool X, bool Y, bool Z, bool FixBoundaries) {
    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    public int Iterations { get; init; } = 1;

    public Option<Seq<int>> Vertices { get; init; }

    public Step<T> Step<T>() where T : GeometryBase
        => RhinoCommon.Step.Derived<T>(target => Edits.Retained(target, target switch {
            Curve curve => Products.Of<GeometryBase>(() => curve.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane)),
            Surface surface => Products.Of<GeometryBase>(() => surface.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane)),
            Mesh mesh => Vertices.Match(
                Some: vertices =>
                    from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshVertex, vertices))
                    from smoothed in Products.Accepted(() => mesh.Smooth(held, Factor, Iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))
                    select (GeometryBase)mesh,
                None: () => Products.Accepted(() => mesh.Smooth(Factor, Iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane)).Map(GeometryBase (_) => mesh)),
            var other => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, other.ObjectType)),
        }).Bind(static smoothed => IO.lift(Conversions.Cast<T>(smoothed))).BracketFail());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Smoothing {

    [SupportedOSPlatform("macos")]
    public static Step<T> Straighten<T>(Tolerances tolerances) where T : GeometryBase
        => Step.Derived<T>(target => (target is Brep or Surface
            ? Fitted(target, rasm_rhino_fit_kind.straighten, tolerances)
            : IO.fail<T>(Fault.Of(RhinoReason.Unsupported, target.ObjectType)))
            | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Declined, _ => IO.pure(target)));

    [SupportedOSPlatform("macos")]
    public static Step<NurbsSurface> Linearize(Tolerances tolerances)
        => Step.Derived<NurbsSurface>(surface => Fitted(surface, rasm_rhino_fit_kind.linearize, tolerances));

    [SupportedOSPlatform("macos")]
    public static Step<NurbsCurve> PiecewiseLinear(Tolerances tolerances)
        => Step.Derived<NurbsCurve>(curve => Fitted(curve, rasm_rhino_fit_kind.polyline, tolerances));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<T> Fitted<T>(T geometry, rasm_rhino_fit_kind kind, Tolerances tolerances) where T : GeometryBase
        => Native.Made<T>(geometry, (source, made) => NativeMethods.rasm_rhino_modeling_geometry_fit(source, kind, tolerances.Absolute, made));
}
