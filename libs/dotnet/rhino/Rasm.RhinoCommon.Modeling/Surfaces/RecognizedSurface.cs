using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union RecognizedSurface(Plane, Sphere, Cylinder, Cone, Torus, Extrusion) : IDisposable {
    public void Dispose() => (Value as IDisposable)?.Dispose();

    // --- [RECOGNITION]

    public static IO<Option<RecognizedSurface>> Of(Tolerances tolerances, Surface surface)
        => Calls.OnGeometry([surface], IO.lift(() => surface switch {
            _ when surface.TryGetPlane(out Plane plane, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(plane)),
            _ when surface.TryGetSphere(out Sphere sphere, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(sphere)),
            _ when surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(cylinder)),
            _ when surface.TryGetCone(out Cone cone, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(cone)),
            _ when surface.TryGetTorus(out Torus torus, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(torus)),
            _ => Calls.Maybe(() => surface.TryGetExtrusion(out Extrusion extrusion, tolerances.Absolute)
                    ? extrusion
                    : Calls.Disposed(Seq(extrusion)).Return(default(Extrusion)))
                .Map(static held => held.Map<RecognizedSurface>(static extrusion => extrusion)),
        }).Flatten());

    // --- [SURFACES]

    public Option<IO<Surface>> ToSurface(bool revolved = false)
        => this switch {
            Sphere sphere => Calls.Of<Surface>(() => revolved ? sphere.ToRevSurface() : sphere.ToNurbsSurface()),
            Cylinder cylinder => Calls.Of<Surface>(() => revolved ? cylinder.ToRevSurface() : cylinder.ToNurbsSurface()),
            Cone cone => Calls.Of<Surface>(() => revolved ? cone.ToRevSurface() : cone.ToNurbsSurface()),
            Torus torus => Calls.Of<Surface>(() => revolved ? torus.ToRevSurface() : torus.ToNurbsSurface()),
            Extrusion extrusion => Calls.Copied<Surface>(extrusion),
            Plane or null => None,
        };
}

[SmartEnum]
public sealed partial class PointFit {
    public static readonly PointFit Planar = new(static points => Plane.FitPlaneToPoints(points, out Plane plane, out double deviation) switch {
        PlaneFitResult.Success when points is [var origin, _, _, ..]
            && new Line(origin, points.MaxBy(origin.DistanceToSquared)) is { IsValid: true } axis
            && points.Exists(point => axis.DistanceTo(point, limitToFiniteSegment: false) > RhinoMath.ZeroTolerance)
            => (new RecognizedSurface(plane), deviation),
        var refused => Fault.Of(RhinoReason.Declined, (refused, points.Count)),
    });
    public static readonly PointFit Spherical = new(static points => Sphere.FitSphereToPoints(points) switch {
        { IsValid: true } sphere => (new RecognizedSurface(sphere), points.Map(point => double.Abs(point.DistanceTo(sphere.Center) - sphere.Radius)).Max(0d)),
        _ => Fault.Of(RhinoReason.Declined, points.Count),
    });

    [UseDelegateFromConstructor]
    public partial Fin<(RecognizedSurface Shape, double Deviation)> Fitted(Seq<Point3d> points);
}
