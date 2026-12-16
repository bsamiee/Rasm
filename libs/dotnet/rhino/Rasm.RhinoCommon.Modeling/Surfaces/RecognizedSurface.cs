using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceRepresentation { Nurbs, Revolved }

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
        => Products.OnGeometry([surface], IO.lift(() => surface switch {
            _ when surface.TryGetPlane(out Plane plane, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Planar(plane))),
            _ when surface.TryGetSphere(out Sphere sphere, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Spherical(sphere))),
            _ when surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Cylindrical(cylinder))),
            _ when surface.TryGetCone(out Cone cone, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Conical(cone))),
            _ when surface.TryGetTorus(out Torus torus, tolerances.Absolute) => IO.pure(Some<RecognizedSurface>(new Toroidal(torus))),
            _ => surface.TryGetExtrusion(out Extrusion extrusion, tolerances.Absolute)
                ? Products.Maybe(() => extrusion).Map(static held => held.Map<RecognizedSurface>(static value => new Extruded(value)))
                : IO.lift(() => Optional(extrusion).Iter(static refused => refused.Dispose()).Return(Option<RecognizedSurface>.None)),
        }).Bind(static found => found));

    // --- [SURFACES]

    public Option<IO<Surface>> ToSurface(SurfaceRepresentation representation)
        => this switch {
            Spherical { Value: var sphere } => Products.Of<Surface>(() => representation is SurfaceRepresentation.Revolved ? sphere.ToRevSurface() : sphere.ToNurbsSurface()),
            Cylindrical { Value: var cylinder } => Products.Of<Surface>(() => representation is SurfaceRepresentation.Revolved ? cylinder.ToRevSurface() : cylinder.ToNurbsSurface()),
            Conical { Value: var cone } => Products.Of<Surface>(() => representation is SurfaceRepresentation.Revolved ? cone.ToRevSurface() : cone.ToNurbsSurface()),
            Toroidal { Value: var torus } => Products.Of<Surface>(() => representation is SurfaceRepresentation.Revolved ? torus.ToRevSurface() : torus.ToNurbsSurface()),
            Planar or Extruded => Option<IO<Surface>>.None,
        };
}

[SmartEnum]
public sealed partial class PointFit {
    public static readonly PointFit Planar = new(static points => Plane.FitPlaneToPoints(points, out Plane plane, out double deviation) switch {
        PlaneFitResult.Success => ((RecognizedSurface)new RecognizedSurface.Planar(plane), deviation),
        var refused => Fault.Of(RhinoReason.Declined, (refused, points.Count)),
    });
    public static readonly PointFit Spherical = new(static points => Sphere.FitSphereToPoints(points) switch {
        { IsValid: true } sphere => ((RecognizedSurface)new RecognizedSurface.Spherical(sphere), points.Map(point => double.Abs(point.DistanceTo(sphere.Center) - sphere.Radius)).Max(0d)),
        _ => Fault.Of(RhinoReason.Declined, points.Count),
    });

    [UseDelegateFromConstructor]
    public partial Fin<(RecognizedSurface Shape, double Deviation)> Fitted(Seq<Point3d> points);
}
