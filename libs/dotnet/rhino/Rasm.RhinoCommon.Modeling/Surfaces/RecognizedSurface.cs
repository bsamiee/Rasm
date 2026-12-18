using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RecognizedSurface {

    // --- [CASES]

    public sealed record Planar(Plane Value) : RecognizedSurface;

    public sealed record Spherical(Sphere Value) : RecognizedSurface;

    public sealed record Cylindrical(Cylinder Value) : RecognizedSurface;

    public sealed record Conical(Cone Value) : RecognizedSurface;

    public sealed record Toroidal(Torus Value) : RecognizedSurface;

    public sealed record Extruded(Extrusion Value) : RecognizedSurface;

    // --- [RECOGNITION]

    public static IO<Option<RecognizedSurface>> Of(Tolerances tolerances, Surface surface)
        => Calls.OnGeometry([surface], IO.lift(() => surface switch {
            _ when surface.TryGetPlane(out Plane plane, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Planar(plane))),
            _ when surface.TryGetSphere(out Sphere sphere, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Spherical(sphere))),
            _ when surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Cylindrical(cylinder))),
            _ when surface.TryGetCone(out Cone cone, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Conical(cone))),
            _ when surface.TryGetTorus(out Torus torus, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Toroidal(torus))),
            _ => surface.TryGetExtrusion(out Extrusion extrusion, tolerances.Absolute)
                ? Calls.Maybe(() => extrusion).Map(static held => held.Map<RecognizedSurface>(static value => new Extruded(value)))
                : IO.pure(Optional(extrusion).Iter(static refused => refused.Dispose()).Return(Option<RecognizedSurface>.None)),
        }).Bind(static found => found));

    // --- [SURFACES]

    public Option<IO<Surface>> ToSurface(bool revolved = false)
        => this switch {
            Spherical { Value: var sphere } => Calls.Of<Surface>(() => revolved ? sphere.ToRevSurface() : sphere.ToNurbsSurface()),
            Cylindrical { Value: var cylinder } => Calls.Of<Surface>(() => revolved ? cylinder.ToRevSurface() : cylinder.ToNurbsSurface()),
            Conical { Value: var cone } => Calls.Of<Surface>(() => revolved ? cone.ToRevSurface() : cone.ToNurbsSurface()),
            Toroidal { Value: var torus } => Calls.Of<Surface>(() => revolved ? torus.ToRevSurface() : torus.ToNurbsSurface()),
            Planar or Extruded => Option<IO<Surface>>.None,
        };
}

[SmartEnum]
public sealed partial class PointFit {
    public static readonly PointFit Planar = new(static points => Plane.FitPlaneToPoints(points, out Plane plane, out double deviation) switch {
        PlaneFitResult.Success when points is [var origin, _, _, ..]
            && new Line(origin, points.MaxBy(origin.DistanceToSquared)) is { IsValid: true } axis
            && points.Exists(point => axis.DistanceTo(point, limitToFiniteSegment: false) > RhinoMath.ZeroTolerance)
            => (new RecognizedSurface.Planar(plane), deviation),
        var refused => Fault.Of(RhinoReason.Declined, (refused, points.Count)),
    });
    public static readonly PointFit Spherical = new(static points => Sphere.FitSphereToPoints(points) switch {
        { IsValid: true } sphere => (new RecognizedSurface.Spherical(sphere), points.Map(point => double.Abs(point.DistanceTo(sphere.Center) - sphere.Radius)).Max(0d)),
        _ => Fault.Of(RhinoReason.Declined, points.Count),
    });

    [UseDelegateFromConstructor]
    public partial Fin<(RecognizedSurface Shape, double Deviation)> Fitted(Seq<Point3d> points);
}
