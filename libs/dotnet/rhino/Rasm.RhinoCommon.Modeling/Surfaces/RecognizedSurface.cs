using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PointFit {
    public static readonly PointFit Planar = new(static points => Plane.FitPlaneToPoints(points, out Plane plane, out double deviation) switch {
        PlaneFitResult.Success => ((RecognizedSurface)new RecognizedSurface.Planar(plane), deviation),
        var refused => Fault.Of(RhinoReason.Declined, (refused, points.Count)),
    });
    public static readonly PointFit Spherical = new(static points => Sphere.FitSphereToPoints(points) switch {
        { IsValid: true } sphere => ((RecognizedSurface)new RecognizedSurface.Spherical(sphere), points.Map(point => point.DistanceTo(sphere.ClosestPoint(point))).Max(0d)),
        _ => Fault.Of(RhinoReason.Declined, points.Count),
    });

    [UseDelegateFromConstructor]
    public partial Fin<(RecognizedSurface Shape, double Deviation)> Fitted(Seq<Point3d> points);
}

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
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
        => IO.lift(Option<RecognizedSurface> () =>
                surface.TryGetPlane(out Plane plane, tolerances.Absolute) ? new Planar(plane)
                : surface.TryGetSphere(out Sphere sphere, tolerances.Absolute) ? new Spherical(sphere)
                : surface.TryGetFiniteCylinder(out Cylinder cylinder, tolerances.Absolute) ? new Cylindrical(cylinder)
                : surface.TryGetCone(out Cone cone, tolerances.Absolute) ? new Conical(cone)
                : surface.TryGetTorus(out Torus torus, tolerances.Absolute) ? new Toroidal(torus)
                : None)
            .Bind(analytic => analytic.Match(
                Some: static found => IO.pure(Some(found)),
                None: () => IO.lift(() => (Found: surface.TryGetExtrusion(out Extrusion extrusion, tolerances.Absolute), Held: extrusion))
                    .Bind(static attempt => attempt.Found
                        ? Products.Maybe(() => attempt.Held).Map(static held => held.Map<RecognizedSurface>(static extrusion => new Extruded(extrusion)))
                        : IO.lift(() => Optional(attempt.Held).Iter(static refused => refused.Dispose()).Return(Option<RecognizedSurface>.None)))));

    // --- [SURFACES]

    public Option<IO<Surface>> ToSurface(bool revolved)
        => this switch {
            Spherical { Value: var sphere } => Products.Of<Surface>(() => revolved ? sphere.ToRevSurface() : sphere.ToNurbsSurface()),
            Cylindrical { Value: var cylinder } => Products.Of<Surface>(() => revolved ? cylinder.ToRevSurface() : cylinder.ToNurbsSurface()),
            Conical { Value: var cone } => Products.Of<Surface>(() => revolved ? cone.ToRevSurface() : cone.ToNurbsSurface()),
            Toroidal { Value: var torus } => Products.Of<Surface>(() => revolved ? torus.ToRevSurface() : torus.ToNurbsSurface()),
            Planar or Extruded => Option<IO<Surface>>.None,
        };
}
