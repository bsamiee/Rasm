using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union GeometricPrimitive(Rectangle3d, Box, Sphere, Cylinder, Cone, Torus) {
    internal Fin<GeometricPrimitive> Checked
        => this switch {
            Rectangle3d { IsValid: true, X.IsSingleton: false, Y.IsSingleton: false } rectangle =>
                Fin.Succ<GeometricPrimitive>(new Rectangle3d(rectangle.Plane, Rising(rectangle.X.T0, rectangle.X.T1), Rising(rectangle.Y.T0, rectangle.Y.T1))),
            Cylinder { IsValid: true, IsFinite: true } cylinder when Rising(cylinder.Height1, cylinder.Height2) is var heights =>
                Fin.Succ<GeometricPrimitive>(cylinder with { Height1 = heights.T0, Height2 = heights.T1 }),
            Box { IsValid: true } or Sphere { IsValid: true } or Cone { IsValid: true, Radius: > 0d }
                or Torus { IsValid: true, MajorRadius: > 0d, MinorRadius: > 0d } => this,
            Rectangle3d or Box or Sphere or Cylinder or Cone or Torus or null => Fault.Of(RhinoReason.Invalid, Value),
        };

    private static Interval Rising(double first, double second) => new(double.Min(first, second), double.Max(first, second));
}

public sealed record Revolution {
    public static Revolution Whole { get; } = new();

    public double Seam { get; init; }

    [Range(0d, double.Tau, MinimumIsExclusive = true)] public double Sweep { get; init; } = double.Tau;

    [Range(0d, double.Tau, MaximumIsExclusive = true)] public double TubeSeam { get; init; }

    internal IO<RevSurface> Of(GeometricPrimitive primitive)
        => (from valid in IO.lift(Fault.Unless(RhinoMath.IsValidDouble(Seam) && Sweep is > 0d and <= double.Tau && TubeSeam is >= 0d and < double.Tau, RhinoReason.OutOfRange, this))
            from whole in Scopes.Acquired(Calls.Of(() => primitive switch {
                Sphere sphere => RevSurface.CreateFromSphere(sphere),
                Cylinder cylinder => RevSurface.CreateFromCylinder(cylinder),
                Cone cone => RevSurface.CreateFromCone(cone),
                Torus torus => RevSurface.CreateFromTorus(torus),
                Rectangle3d or Box or null => null,
            }))
            from profile in Scopes.Acquired(Calls.Of(whole.Curve.DuplicateCurve))
            from opened in when(profile.IsClosed, Calls.Accepted(() => profile.ChangeClosedCurveSeam(profile.Domain.ParameterAt(TubeSeam / double.Tau)))).As()
            from turned in Calls.Accepted(() => profile.Rotate(Seam, whole.Axis.Direction, whole.Axis.From))
            from surface in Calls.Of(() => RevSurface.Create(profile, whole.Axis, 0d, Sweep))
            select surface).Bracket();
}

public closed record FaceDivisions {
    public sealed record Counts : FaceDivisions {
        public (int X, int Y, int Z) Sides { get; init; } = (1, 1, 1);

        [Range(1, int.MaxValue)] public int Around { get; init; } = 24;

        public Option<int> Along { get; init; }
    }

    public sealed record Edges([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Longest) : FaceDivisions;

    internal Fin<(int X, int Y, int Z)> Flat(double x, double y, double z = 0d)
        => this switch {
            Counts { Sides: ( > 0, > 0, > 0) and var sides } => sides,
            Edges { Longest: > 0d and < double.PositiveInfinity and var longest } => (Spans(x, longest), Spans(y, longest), Spans(z, longest)),
            Counts or Edges => Fault.Of(RhinoReason.OutOfRange, this),
        };

    internal Fin<(int Around, int Along)> Round(GeometricPrimitive primitive, double sweep) {
        (double radius, double length, double turn) = primitive switch {
            Sphere sphere => (sphere.Radius, double.Pi * sphere.Radius, double.Pi),
            Cylinder cylinder => (cylinder.Radius, cylinder.TotalHeight, 0d),
            Cone cone => (cone.Radius, double.Hypot(cone.Radius, cone.Height), 0d),
            Torus torus => (torus.MajorRadius + torus.MinorRadius, double.Tau * torus.MinorRadius, double.Tau),
            Rectangle3d or Box or null => (0d, 0d, 0d),
        };
        (int Around, int Along) least = (1 + (int)(sweep / double.Pi), 1 + (int)(turn / double.Pi));
        Fin<(int Around, int Along)> faces = this switch {
            Counts { Around: var around, Along: var along } => (around, along.IfNone(() => int.Max(least.Along, (int)double.Round(around * turn / sweep)))),
            Edges { Longest: > 0d and < double.PositiveInfinity and var longest } =>
                (int.Max(least.Around, Spans(radius * sweep, longest)), int.Max(least.Along, Spans(length, longest))),
            Edges => Fault.Of(RhinoReason.OutOfRange, this),
        };
        return faces.Bind(held => Fault.Unless(held.Around >= least.Around && held.Along >= least.Along, RhinoReason.OutOfRange, (this, least)).Map(_ => held));
    }

    private static int Spans(double length, double longest) => int.Max(1, (int)double.Ceiling(length / longest - RhinoMath.SqrtEpsilon));
}

[SmartEnum]
public sealed partial class SphereTiling {
    public static readonly SphereTiling Quads = new(4, 8, Mesh.CreateQuadSphere, SubD.CreateQuadSphere);
    public static readonly SphereTiling Triangles = new(5, 7, Mesh.CreateIcoSphere, SubD.CreateTriSphere);

    private readonly int _around;

    internal int DeepestMesh { get; }

    internal int Subdivisions(int around) => int.Max(0, (int)double.Ceiling(double.Log2((double)around / _around)));

    [UseDelegateFromConstructor]
    internal partial Mesh? Meshed(Sphere sphere, int subdivisions);

    [UseDelegateFromConstructor]
    internal partial SubD? Smoothed(Sphere sphere, SubDComponentLocation at, uint subdivisions);
}
