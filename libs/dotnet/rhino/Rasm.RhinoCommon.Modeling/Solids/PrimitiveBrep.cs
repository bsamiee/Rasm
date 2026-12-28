using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SphereSeams {
    public static readonly SphereSeams Quads = new(static (sphere, _) => Brep.CreateQuadSphere(sphere));
    public static readonly SphereSeams Baseball = new(static (sphere, tolerance) => Brep.CreateBaseballSphere(Point3d.Origin, sphere.Radius, tolerance) is { } ball
        && ball.Transform(Transform.PlaneToPlane(Plane.WorldXY, sphere.EquatorialPlane)) ? ball : null);

    [UseDelegateFromConstructor]
    internal partial Brep? Made(Sphere sphere, double tolerance);
}

public sealed record PrimitiveBrep : ISingleOperation<GeometricPrimitive, Brep> {
    public Revolution Revolution { get; init; } = Revolution.Whole;

    public Option<SphereSeams> SphereSeams { get; init; }

    public (bool Bottom, bool Top) Caps { get; init; } = (true, true);

    public IO<Brep> Run(Conditions conditions, GeometricPrimitive primitive)
        => IO.lift(primitive.Checked).Bind(held => (held, SphereSeams.ToSeq()) switch {
            (Rectangle3d rectangle, _) => Scopes.Acquired(Calls.Of(() => new PlaneSurface(rectangle.Plane, rectangle.X, rectangle.Y)))
                .Bind(static face => Calls.Of(face.ToBrep)).Bracket(),
            (Box box, _) => Calls.Of(() => Brep.CreateFromBox(box)),
            (Sphere, [_, ..]) when Revolution != Revolution.Whole => IO.fail<Brep>(Fault.Of(RhinoReason.Unsupported, (nameof(SphereSeams), Revolution))),
            (Sphere sphere, [var seams, ..]) => Calls.Of(() => seams.Made(sphere, conditions.Tolerances.Absolute)),
            (Sphere or Torus, _) => Revolved(held, bottom: false, top: false),
            (Cylinder, _) => Revolved(held, Caps.Bottom, Caps.Top),
            (Cone, _) => Revolved(held, Caps.Bottom, Caps.Bottom),
            (null, _) => IO.fail<Brep>(Fault.Of(RhinoReason.Missing, nameof(GeometricPrimitive))),
        });

    private IO<Brep> Revolved(GeometricPrimitive primitive, bool bottom, bool top)
        => Scopes.Acquired(Revolution.Of(primitive)).Bind(surface => Calls.Of(() => Brep.CreateFromRevSurface(surface, bottom, top))).Bracket();
}
