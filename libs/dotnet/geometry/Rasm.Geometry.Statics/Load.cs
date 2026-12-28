using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics.Integration;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Load(Complex At, Complex Force) {
    private static readonly GaussLegendreRule s_sides = new(0d, 1d, 16);
    private static readonly GaussLegendreRule s_columns = new(0d, 1d, 2);

    internal bool IsFinite => Complex.IsFinite(At) && Complex.IsFinite(Force);

    internal static Fin<Complex> Pull(Option<Complex> gravity)
        => Fault.Ensure(gravity.IfNone(new Complex(0d, -1d)), static pull => Complex.IsFinite(pull) && pull != Complex.Zero, GeometryReason.OutOfRange);

    internal static Complex Level(Complex pull) => Complex.ImaginaryOne * pull / Complex.Abs(pull);

    public static Fin<Load> Weight(double measure, Complex centroid, double density, Option<Complex> gravity = default)
        => from pull in Pull(gravity)
           let load = new Load(centroid, measure * density * pull)
           from valid in Fault.Unless(measure >= 0d && density >= 0d && load.IsFinite, GeometryReason.OutOfRange, (measure, centroid, density))
           select load;

    // --- [REGIONS]

    [Description("Weight of a region one unit thick. A revolved one is a slice of a dome that turns one radian about the line through the origin along gravity, so it is as thick as it lies far from that line")]
    public static Fin<Load> Region(ArcPolygon region, double density, Option<Complex> gravity = default, bool revolved = false)
        => from pull in Pull(gravity)
           from finite in Fault.Unless(!region.Shell.IsEmpty && region.Shell.ForAll(static vertex => Complex.IsFinite(vertex.Position)), GeometryReason.OutOfRange, region.Shell)
           let level = Level(pull)
           let origin = region.Shell[0].Position
           let local = region.Placed(-origin * Complex.Conjugate(level), Complex.Conjugate(level))
           from sized in Fault.Unless(local.Area is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, region.Shell)
           let box = local.Bounds
           let reach = level.Dot(origin)
           from shaped in (Fault.Unless(IsSimple(local, 1e-4d * Complex.Abs(box.Size.Planar)), GeometryReason.Shape, region.Shell),
                   Fault.Unless(!revolved || box.Min.X + reach >= 0d || box.Max.X + reach <= 0d, GeometryReason.OutOfRange, (box.Min.X + reach, box.Max.X + reach)))
               .Apply(static (_, _) => unit).As()
           let mass = Massed(local, revolved ? (double.Abs(reach), double.Sign(box.Center.X + reach)) : (1d, 0))
           from load in Weight(revolved ? mass.Volume : local.Area, origin + level * mass.Centroid, density, pull)
           select load;

    private static bool IsSimple(ArcPolygon region, double tolerance) {
        Seq<LinearRing> rings = region.Flattened(tolerance)
            .Map(static line => GeometryFactory.Default.CreateLinearRing([.. line.Map(static at => new Coordinate(at.Real, at.Imaginary))])).Strict();
        return GeometryFactory.Default.CreatePolygon(rings[0], [.. rings.Tail]).IsValid;
    }

    private static (double Volume, Complex Centroid) Massed(ArcPolygon region, (double AtOrigin, int Widening) thickness) {
        (double volume, Complex moment) = region.Rings.Flatten()
            .Bind(static side => toSeq(Range(0, s_sides.Order)).Map(node => (At: side.At(s_sides.GetAbscissa(node)), Rise: s_sides.GetWeight(node) * side.Velocity(s_sides.GetAbscissa(node)).Imaginary)))
            .Fold((Volume: 0d, Moment: Complex.Zero), (sum, node) => {
                (double x, double y) = (node.At.Real, node.At.Imaginary);
                double across = x * (thickness.AtOrigin + thickness.Widening * x / 2d);
                return (sum.Volume + across * node.Rise, sum.Moment + node.Rise * new Complex(x * x * (thickness.AtOrigin / 2d + thickness.Widening * x / 3d), across * y));
            });
        return (volume, moment / volume);
    }

    // --- [FILL]

    [Description("Weight of what fills the space above each surface up to a crest, a load for each surface that carries any. The higher of two surfaces carries what lies above both")]
    public static Fin<Seq<Seq<Load>>> Fill(Seq<Seq<Complex>> surfaces, Seq<(double At, double Height, double Depth)> crest, double density, Option<Complex> gravity = default)
        => (Pull(gravity),
            Fault.Unless(density is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, density),
            Fault.Unless(surfaces.ForAll(static surface => surface.ForAll(Complex.IsFinite)), GeometryReason.OutOfRange, surfaces),
            Fault.Unless(!crest.IsEmpty, GeometryReason.Count, crest.Count),
            Fault.Unless(crest.ForAll(static station => double.IsFinite(station.At) && double.IsFinite(station.Height) && station.Depth is >= 0d and < double.PositiveInfinity)
                && crest.Zip(crest.Tail).ForAll(static pair => pair.First.At < pair.Second.At), GeometryReason.Order, crest))
            .Apply((pull, _, _, _, _) => {
                Complex level = Level(pull);
                Seq<(int Block, Complex Start, Complex End)> floors = surfaces.Map(surface => surface.Map(at => at * Complex.Conjugate(level)).Strict())
                    .Map(static (surface, block) => surface.Zip(surface.Tail).Map(pair => pair.First.Real <= pair.Second.Real
                        ? (Block: block, Start: pair.First, End: pair.Second)
                        : (Block: block, Start: pair.Second, End: pair.First)))
                    .Flatten().Filter(static floor => floor.Start.Real < floor.End.Real).Strict();
                ILookup<int, (int Block, double Volume, Complex Moment)> columns = Columns(floors, crest is [var even]
                    ? Seq(floors.Map(static floor => floor.Start.Real).Min(double.PositiveInfinity), floors.Map(static floor => floor.End.Real).Max(double.NegativeInfinity)).Map(at => (At: at, even.Height, even.Depth)).Strict()
                    : crest).ToLookup(static column => column.Block);
                return surfaces.Map((_, block) => {
                    (double volume, Complex moment) = columns[block].Aggregate((Volume: 0d, Moment: Complex.Zero), static (sum, column) => (sum.Volume + column.Volume, sum.Moment + column.Moment));
                    return volume > 0d ? Seq(new Load(level * moment / volume, volume * density * pull)) : [];
                }).Strict();
            }).As();

    private static Seq<(int Block, double Volume, Complex Moment)> Columns(Seq<(int Block, Complex Start, Complex End)> floors, Seq<(double At, double Height, double Depth)> crest) {
        STRtree<(int Block, Complex Start, Complex End)> index = new();
        floors.Iter(floor => index.Insert(new Envelope(floor.Start.Real, floor.End.Real, 0d, 0d), floor));
        Seq<double> stops = toSeq((floors.Bind(static floor => Seq(floor.Start.Real, floor.End.Real)) + crest.Map(static station => station.At)).Distinct().Order()).Strict();
        return stops.Zip(stops.Tail).Bind(slab => crest.Zip(crest.Tail).Find(strip => strip.First.At <= slab.First && strip.Second.At >= slab.Second).ToSeq()
            .Bind(strip => Between(slab.First, slab.Second, strip.First, strip.Second))).Strict();

        Seq<(int Block, double Volume, Complex Moment)> Between(double from, double to, (double At, double Height, double Depth) first, (double At, double Height, double Depth) last) {
            (double enter, double leave) = ((from - first.At) / (last.At - first.At), (to - first.At) / (last.At - first.At));
            (double Start, double End) top = (double.Lerp(first.Height, last.Height, enter), double.Lerp(first.Height, last.Height, leave));
            (double Start, double End) depth = (double.Lerp(first.Depth, last.Depth, enter), double.Lerp(first.Depth, last.Depth, leave));
            Seq<(int Block, double Start, double End)> under = toSeq(index.Query(new Envelope(from, to, 0d, 0d))).Filter(floor => floor.Start.Real <= from && floor.End.Real >= to)
                .Map(floor => (floor.Block, Height(floor, from), Height(floor, to))).Strict();
            Seq<(double Start, double End)> lines = top.Cons(under.Map(static row => (row.Start, row.End))).Strict();
            Seq<double> cuts = toSeq(lines.Bind(one => lines.Choose(other =>
                (one.Start - other.Start, one.End - other.End) is ( < 0d and var below, > 0d and var above) ? Some(below / (below - above)) : None)).Add(0d).Add(1d).Distinct().Order()).Strict();
            return cuts.Zip(cuts.Tail).Choose(part => {
                double middle = (part.First + part.Second) / 2d;
                return toSeq(under.OrderByDescending(row => double.Lerp(row.Start, row.End, middle))).Head
                    .Filter(row => double.Lerp(row.Start, row.End, middle) < double.Lerp(top.Start, top.End, middle))
                    .Map(row => Seq(0, 1).Fold((row.Block, Volume: 0d, Moment: Complex.Zero), (sum, node) => {
                        double at = double.Lerp(part.First, part.Second, s_columns.GetAbscissa(node));
                        (double above, double below) = (double.Lerp(top.Start, top.End, at), double.Lerp(row.Start, row.End, at));
                        double volume = s_columns.GetWeight(node) * (part.Second - part.First) * (to - from) * (above - below) * double.Lerp(depth.Start, depth.End, at);
                        return (sum.Block, sum.Volume + volume, sum.Moment + volume * new Complex(double.Lerp(from, to, at), (above + below) / 2d));
                    }));
            });
        }

        static double Height((int Block, Complex Start, Complex End) floor, double at)
            => double.Lerp(floor.Start.Imaginary, floor.End.Imaginary, (at - floor.Start.Real) / (floor.End.Real - floor.Start.Real));
    }
}
