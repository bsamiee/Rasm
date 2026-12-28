using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Bounds {
    public Vector3D<double> Min { get; }
    public Vector3D<double> Max { get; }

    private Bounds(Vector3D<double> min, Vector3D<double> max) => (Min, Max) = (min, max);

    public Vector3D<double> Center => Min / 2d + Max / 2d;
    public Vector3D<double> HalfSize => Max / 2d - Min / 2d;
    public Vector3D<double> Size => Max - Min;

    public double SurfaceArea
        => Size is { IsFinite: true } size ? 2d * (size.X * size.Y + size.Y * size.Z + size.Z * size.X) : double.PositiveInfinity;

    public double Volume => Size is { IsFinite: true } size ? size.X * size.Y * size.Z : double.PositiveInfinity;

    public bool Contains(Vector3D<double> point)
        => point.X >= Min.X && point.X <= Max.X && point.Y >= Min.Y && point.Y <= Max.Y && point.Z >= Min.Z && point.Z <= Max.Z;

    public bool Intersects(Bounds other)
        => Min.X <= other.Max.X && Max.X >= other.Min.X && Min.Y <= other.Max.Y && Max.Y >= other.Min.Y && Min.Z <= other.Max.Z && Max.Z >= other.Min.Z;

    public Bounds Union(Bounds other) => new(Min.Lower(other.Min), Max.Upper(other.Max));
    public Option<Bounds> Intersection(Bounds other) => Validated(Min.Upper(other.Min), Max.Lower(other.Max)).ToOption();

    public Fin<Bounds> Inflated(double amount) {
        Vector3D<double> margin = new(amount, amount, amount);
        return Validated(Min - margin, Max + margin);
    }

    public Fin<Bounds> Include(Vector3D<double> point) => Validated(Min.Lower(point), Max.Upper(point));

    internal Vector3D<double> Reach(Vector3D<double> point) => (Min - point).Upper(point - Max);

    public double Distance(Vector3D<double> point) => Reach(point).Upper(default).Norm;

    public double SignedDistance(Vector3D<double> point) {
        Vector3D<double> reach = Reach(point);
        return reach.Upper(default).Norm + double.Min(double.Max(reach.X, double.Max(reach.Y, reach.Z)), 0d);
    }

    public Option<(double Enter, double Exit)> Slab(Vector3D<double> origin, Vector3D<double> direction, ParameterSpan range) {
        static (double Low, double High) Axis(double o, double d, double lo, double hi) {
            (double t0, double t1) = ((lo - o) / d, (hi - o) / d);
            return d is 0d
                ? o >= lo && o <= hi ? (double.NegativeInfinity, double.PositiveInfinity) : (double.PositiveInfinity, double.NegativeInfinity)
                : (double.Min(t0, t1), double.Max(t0, t1));
        }

        (double lx, double hx) = Axis(origin.X, direction.X, Min.X, Max.X);
        (double ly, double hy) = Axis(origin.Y, direction.Y, Min.Y, Max.Y);
        (double lz, double hz) = Axis(origin.Z, direction.Z, Min.Z, Max.Z);
        double enter = double.Max(range.Start, double.Max(lx, double.Max(ly, lz)));
        double exit = double.Min(range.End, double.Min(hx, double.Min(hy, hz)));
        return enter <= exit && double.IsFinite(enter) && double.IsFinite(exit) ? Some((enter, exit)) : None;
    }

    public Fin<Bounds> Transformed(AffineMap map) {
        (Vector3D<double> low, Vector3D<double> high) = Seq((Start: map.X * Min.X, End: map.X * Max.X), (Start: map.Y * Min.Y, End: map.Y * Max.Y), (Start: map.Z * Min.Z, End: map.Z * Max.Z))
            .Fold((Low: map.Translation, High: map.Translation), static (swept, axis) => (swept.Low + axis.Start.Lower(axis.End), swept.High + axis.Start.Upper(axis.End)));
        return Validated(low, high);
    }

    public static Fin<Bounds> Enclosing(Seq<Vector3D<double>> points)
        => (guard<Error>(!points.IsEmpty, () => new GeometryReason.Cardinality<int>(points.Count)).ToFin(),
            guard<Error>(points.ForAll(static point => point.IsFinite), () => new GeometryReason.Range<Seq<Vector3D<double>>>(points)).ToFin())
            .Apply((_, _) => FiniteExtent(points)).As();

    internal static Bounds FiniteExtent(Seq<Vector3D<double>> points)
        => points.Tail.Fold(Of(points[0], points[0]), static (box, point) => Of(box.Min.Lower(point), box.Max.Upper(point)));

    internal static Bounds Of(Vector3D<double> min, Vector3D<double> max) => new(min, max);

    [MethodShape]
    public static Fin<Bounds> Validated(Vector3D<double> min, Vector3D<double> max)
        => (guard<Error>(min.IsFinite && max.IsFinite, () => new GeometryReason.Range<(Vector3D<double>, Vector3D<double>)>((min, max))).ToFin(),
            guard<Error>(min.X <= max.X && min.Y <= max.Y && min.Z <= max.Z, () => new GeometryReason.Order<Vector3D<double>>(min, max)).ToFin())
            .Apply((_, _) => new Bounds(min, max)).As();
}
