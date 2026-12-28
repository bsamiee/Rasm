using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SphereSeams {
    public static readonly SphereSeams Revolved = new(static (sphere, _) => Brep.CreateFromSphere(sphere));
    public static readonly SphereSeams Quads = new(static (sphere, _) => Brep.CreateQuadSphere(sphere));
    public static readonly SphereSeams Baseball = new(static (sphere, tolerance) => Brep.CreateBaseballSphere(sphere.Center, sphere.Radius, tolerance));

    [UseDelegateFromConstructor]
    internal partial Brep? Made(Sphere sphere, double tolerance);
}

public closed record BrepForm : IOperation<Plane, Shapes<Brep>> {
    public sealed record Cuboid(Interval X, Interval Y, Interval Z) : BrepForm;

    public sealed record Spherical([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius) : BrepForm {
        public SphereSeams Seams { get; init; } = SphereSeams.Revolved;
    }

    public sealed record Cylindrical([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius, Interval Height) : BrepForm {
        public (bool Bottom, bool Top) Caps { get; init; } = (true, true);
    }

    public sealed record Conical([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius, double Height) : BrepForm {
        public bool Cap { get; init; } = true;
    }

    public sealed record Toroidal(
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Major,
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Minor) : BrepForm;

    public sealed record TrimmedPlane(Seq<Curve> Boundary) : BrepForm;

    public IO<Shapes<Brep>> Run(Conditions conditions, Plane frame)
        => Shapes<Brep>.Framed(frame, () => this switch {
            Cuboid box => Calls.Of(() => Brep.CreateFromBox(new Box(frame, box.X, box.Y, box.Z))),
            Spherical sphere => SurfaceForm.Radii(sphere.Radius)
                .Bind(_ => Calls.Of(() => sphere.Seams.Made(new Sphere(frame, sphere.Radius), conditions.Tolerances.Absolute))),
            Cylindrical cylinder => SurfaceForm.CylinderOn(frame, cylinder.Radius, cylinder.Height)
                .Bind(shape => Calls.Of(() => Brep.CreateFromCylinder(shape, cylinder.Caps.Bottom, cylinder.Caps.Top))),
            Conical cone => SurfaceForm.Radii(cone.Radius).Bind(_ => Calls.Of(() => Brep.CreateFromCone(new Cone(frame, cone.Height, cone.Radius), cone.Cap))),
            Toroidal torus => SurfaceForm.Radii(torus.Major, torus.Minor).Bind(_ => Calls.Of(() => Brep.CreateFromTorus(new Torus(frame, torus.Major, torus.Minor)))),
            TrimmedPlane { Boundary: var boundary } => Calls.OnGeometry([.. boundary], Calls.Of(() => Brep.CreateTrimmedPlane(frame, boundary))),
        });
}
