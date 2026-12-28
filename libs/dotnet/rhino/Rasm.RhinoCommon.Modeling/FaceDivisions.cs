using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rhino;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record FaceDivisions {
    public sealed record Counts : FaceDivisions {
        public (int X, int Y, int Z) Sides { get; init; } = (1, 1, 1);

        [Range(1, int.MaxValue)] public int Around { get; init; } = 24;

        public Option<int> Along { get; init; }

        [Range(1, int.MaxValue)] public int Through { get; init; } = 1;
    }

    public sealed record Edges([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Longest) : FaceDivisions;

    internal Fin<(int X, int Y, int Z)> Flat(double x, double y, double z = 0d)
        => this switch {
            Counts { Sides: ( > 0, > 0, > 0) and var sides } => sides,
            Edges { Longest: > 0d and < double.PositiveInfinity and var longest } => (Spans(x, longest), Spans(y, longest), Spans(z, longest)),
            Counts or Edges => Fault.Of(RhinoReason.OutOfRange, this),
        };

    internal Fin<(int Around, int Along, int Through)> Round(RevolvedRegion region) {
        (double sweep, double turn) = (region.Angles.Length, region.Outer.Turn);
        (int Around, int Along) least = (HalfTurns(sweep) + 1, HalfTurns(turn) + 1);
        Fin<(int Around, int Along, int Through)> faces = this switch {
            Counts { Around: var around, Along: var along, Through: var through } =>
                (around, along.IfNone(() => int.Max(least.Along, (int)double.Round(around * turn / sweep, MidpointRounding.ToEven))), through),
            Edges { Longest: > 0d and < double.PositiveInfinity and var longest } => (
                int.Max(least.Around, Spans(region.Outer.Reach * sweep, longest)),
                int.Max(least.Along, Spans(region.Outer.Length, longest)),
                Spans(region.Thickness, longest)),
            Edges => Fault.Of(RhinoReason.OutOfRange, this),
        };
        return faces.Bind(held => Fault.Unless(held.Around >= least.Around && held.Along >= least.Along && held.Through > 0, RhinoReason.OutOfRange, (this, least)).Map(_ => held));
    }

    private static int HalfTurns(double angle) => (int)(angle / double.Pi + RhinoMath.SqrtEpsilon);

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
