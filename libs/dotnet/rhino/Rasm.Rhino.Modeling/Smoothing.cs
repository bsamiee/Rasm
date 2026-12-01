using System.Runtime.Versioning;
using Rasm.Rhino.Document.Units;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SmoothOptions(double Factor, bool X, bool Y, bool Z, bool FixBoundaries) {
    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    public int Iterations { get; init; } = 1;

    public Option<Seq<int>> Vertices { get; init; }

    public Step<T> Step<T>() where T : GeometryBase =>
        Steps.Derived<T>(target => (GeometryBase)target switch {
            Curve curve => Transformations.Successor<T>(Products.Of<GeometryBase>(() => curve.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))),
            Surface surface => Transformations.Successor<T>(Products.Of<GeometryBase>(() => surface.Smooth(Factor, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))),
            Mesh mesh => Vertices.Match(
                Some: vertices =>
                    from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshVertex, vertices))
                    from smoothed in Products.Accepted(() => mesh.Smooth(held, Factor, Iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane))
                    select target,
                None: () => Products.Accepted(() => mesh.Smooth(Factor, Iterations, X, Y, Z, FixBoundaries, CoordinateSystem, Plane)).Map(_ => target)),
            var other => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, other.ObjectType)),
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Smoothing {

    // --- [CONTINUITY]

    [SupportedOSPlatform("macos27.0")]
    public static unsafe Step<T> Straighten<T>(Tolerances tolerances) where T : GeometryBase =>
        Steps.Derived<T>(target => ((GeometryBase)target switch {
            Brep brep => NativeGeometry.Made<T>(brep, (source, made) => NativeMethods.rasm_rhino_modeling_brep_straighten(source, tolerances.Absolute, made)),
            Surface surface => NativeGeometry.Made<T>(surface, (source, made) => NativeMethods.rasm_rhino_modeling_surface_straighten(source, tolerances.Absolute, made)),
            var other => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, other.ObjectType)),
        }) | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Declined, _ => IO.pure(target)));

    [SupportedOSPlatform("macos27.0")]
    public static unsafe Step<NurbsSurface> Linearize(Tolerances tolerances) =>
        Steps.Derived<NurbsSurface>(surface => NativeGeometry.Made<NurbsSurface>(surface, (source, made) => NativeMethods.rasm_rhino_modeling_surface_linearize(source, tolerances.Absolute, made)));
}
