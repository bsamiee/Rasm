using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SmoothOptions(double Factor, bool X, bool Y, bool Z, bool FixBoundaries) {
    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    public Step<Curve> Curves => Step.Derived<Curve>(curve => Edits.Retained(curve, Products.Of(() => curve.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))).BracketFail());

    public Step<Surface> Surfaces => Step.Derived<Surface>(surface => Edits.Retained(surface, Products.Of(() => surface.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))).BracketFail());

    public Step<Mesh> Meshes(int iterations, Option<Seq<int>> vertices)
        => Step.Derived<Mesh>(mesh => vertices.Match(
            Some: chosen =>
                from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshVertex, chosen))
                from smoothed in Products.Accepted(() => mesh.Smooth(held, Factor, iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))
                select mesh,
            None: () => Products.Accepted(() => mesh.Smooth(Factor, iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane)).Map(_ => mesh)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Smoothing {

    [SupportedOSPlatform("macos")]
    public static Step<Brep> StraightenBrep(Tolerances tolerances) => Straighten<Brep>(tolerances);

    [SupportedOSPlatform("macos")]
    public static Step<Surface> StraightenSurface(Tolerances tolerances) => Straighten<Surface>(tolerances);

    [SupportedOSPlatform("macos")]
    public static Step<NurbsSurface> Linearize(Tolerances tolerances)
        => Step.Derived<NurbsSurface>(surface => Fitted(surface, rasm_rhino_fit_kind.linearize, tolerances));

    [SupportedOSPlatform("macos")]
    public static Step<NurbsCurve> PiecewiseLinear(Tolerances tolerances)
        => Step.Derived<NurbsCurve>(curve => Fitted(curve, rasm_rhino_fit_kind.polyline, tolerances));

    [SupportedOSPlatform("macos")]
    private static Step<T> Straighten<T>(Tolerances tolerances) where T : GeometryBase
        => Step.Derived<T>(target => Fitted(target, rasm_rhino_fit_kind.straighten, tolerances)
            | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Declined, _ => IO.pure(target)));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<T> Fitted<T>(T geometry, rasm_rhino_fit_kind kind, Tolerances tolerances) where T : GeometryBase
        => Native.Made<T>(geometry, (source, made) => NativeMethods.rasm_rhino_modeling_geometry_fit(source, kind, tolerances.Absolute, made));
}
