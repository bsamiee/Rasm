using System.Collections.Generic;
using System.Numerics;
using MathNet.Numerics.Integration;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

file readonly record struct Edge(Complex Start, Complex End) {
    public double HeightAt(double at) => double.Lerp(Start.Imaginary, End.Imaginary, (at - Start.Real) / (End.Real - Start.Real));
}

file readonly record struct Strip((double At, double Height, double Depth) Start, (double At, double Height, double Depth) End) {
    public (double Height, double Depth) At(double position) {
        double share = (position - Start.At) / (End.At - Start.At);
        return (double.Lerp(Start.Height, End.Height, share), double.Lerp(Start.Depth, End.Depth, share));
    }
}

public sealed record Load(Complex At, Complex Force) {
    internal bool IsFinite => Complex.IsFinite(At) && Complex.IsFinite(Force);

    internal static Fin<Complex> Pull(Option<Complex> gravity)
        => Fault.Ensure(gravity.IfNone(new Complex(0d, -1d)), static pull => Complex.IsFinite(pull) && pull != Complex.Zero, GeometryReason.OutOfRange);

    internal static Complex Level(Complex pull) => Complex.ImaginaryOne * pull / Complex.Abs(pull);

    public static Fin<Load> Weight(double measure, Complex centroid, double density, Option<Complex> gravity = default)
        => from pull in Pull(gravity)
           let load = new Load(centroid, measure * density * pull)
           from valid in Fault.Unless(measure >= 0d && density >= 0d && load.IsFinite, GeometryReason.OutOfRange, (measure, centroid, density))
           select load;

    public static Fin<Load> Region(Seq<Complex> outline, double density, Option<Complex> gravity = default)
        => from shaped in (Fault.Unless(outline.Count >= 3 && (outline.Count > 3 || outline[0] != outline[^1]), GeometryReason.Count, outline.Count),
                   Fault.Unless(outline.ForAll(Complex.IsFinite), GeometryReason.OutOfRange, outline))
               .Apply(static (_, _) => unit).As()
           let origin = outline[0]
           let local = (outline[^1] == origin ? outline : outline.Add(origin)).Map(point => point - origin).Strict()
           from extent in Fault.Unless(local.ForAll(Complex.IsFinite), GeometryReason.OutOfRange, outline)
           let polygon = GeometryFactory.Default.CreatePolygon([.. local.Map(static point => new Coordinate(point.Real, point.Imaginary))])
           let area = polygon.Area
           from valid in (Fault.Unless(area is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, outline),
                   Fault.Unless(polygon.IsValid, GeometryReason.Shape, outline))
               .Apply(static (_, _) => unit).As()
           let center = Centroid.GetCentroid(polygon)
           from load in Weight(area, origin + new Complex(center.X, center.Y), density, gravity)
           select load;

    public static Fin<Seq<Seq<Load>>> Fill(Seq<Seq<Complex>> surfaces, Seq<(double At, double Height, double Depth)> crest, double density, Option<Complex> gravity = default)
        => (Pull(gravity),
            Fault.Unless(density is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, density),
            Fault.Unless(surfaces.ForAll(static surface => surface.ForAll(Complex.IsFinite)), GeometryReason.OutOfRange, surfaces),
            Fault.Unless(!crest.IsEmpty, GeometryReason.Count, crest.Count),
            Fault.Unless(crest.ForAll(static station => double.IsFinite(station.At) && double.IsFinite(station.Height) && station.Depth is >= 0d and < double.PositiveInfinity)
                && crest.Zip(crest.Tail).ForAll(static pair => pair.First.At < pair.Second.At), GeometryReason.Order, crest))
            .Apply((pull, _, _, _, _) => {
                Complex level = Level(pull);
                Seq<Seq<Complex>> upright = surfaces.Map(surface => surface.Map(at => at * Complex.Conjugate(level)).Strict()).Strict();
                Seq<double> along = upright.Flatten().Map(static at => at.Real).Strict();
                HashMap<int, (double Volume, Complex Moment)> carried = Overburden.Above(upright, crest is [var even]
                    ? Seq(along.Min(double.PositiveInfinity), along.Max(double.NegativeInfinity)).Map(at => (At: at, even.Height, even.Depth)).Strict()
                    : crest);
                return surfaces.Map((_, block) => carried.Find(block).Filter(static mass => mass.Volume > 0d)
                    .Map(mass => new Load(level * mass.Moment / mass.Volume, mass.Volume * density * pull)).ToSeq()).Strict();
            }).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Overburden {
    private static readonly GaussLegendreRule s_quadrature = new(0d, 1d, 2);

    public static HashMap<int, (double Volume, Complex Moment)> Above(Seq<Seq<Complex>> surfaces, Seq<(double At, double Height, double Depth)> crest) {
        Seq<Strip> strips = crest.Zip(crest.Tail, static (start, end) => new Strip(start, end)).Strict();
        return toHashMap(Exposed(surfaces).Bind(row => toSeq(strips.SkipWhile(strip => strip.End.At <= row.Edge.Start.Real)
                .TakeWhile(strip => strip.Start.At < row.Edge.End.Real)).Choose(strip => Between(row.Edge, strip)).Map(mass => (row.Block, mass.Volume, mass.Moment)))
            .AggregateBy(static row => row.Block, (Volume: 0d, Moment: Complex.Zero), static (total, row) => (total.Volume + row.Volume, total.Moment + row.Moment))
            .Select(static row => (row.Key, row.Value)));
    }

    private static Seq<(int Block, Edge Edge)> Exposed(Seq<Seq<Complex>> surfaces) {
        IOrderedEnumerable<IGrouping<double, (double At, int Index, int Block, Edge Edge, bool Entering)>> events = surfaces
            .Map(static (surface, block) => surface.Zip(surface.Tail)
                .Map(pair => (Block: block, Edge: pair.First.Real <= pair.Second.Real ? new Edge(pair.First, pair.Second) : new Edge(pair.Second, pair.First)))).Flatten()
            .Filter(static row => row.Edge.Start.Real < row.Edge.End.Real)
            .SelectMany(static (row, index) => Seq(
                (At: row.Edge.Start.Real, Index: index, row.Block, row.Edge, Entering: true),
                (At: row.Edge.End.Real, Index: index, row.Block, row.Edge, Entering: false)))
            .GroupBy(static change => change.At).OrderBy(static group => group.Key);
        Seq<(double At, Map<int, (int Block, Edge Edge)> Active)> sweep = toSeq(events)
            .Scan((At: 0d, Active: Map<int, (int Block, Edge Edge)>()), static (prior, station) => (station.Key, toSeq(station).Fold(prior.Active,
                static (active, change) => change.Entering ? active.Add(change.Index, (change.Block, change.Edge)) : active.Remove(change.Index)))).Tail.Strict();
        return sweep.Zip(sweep.Tail).Bind(static slab => Highest(slab.First.Active.Values, slab.First.At, slab.Second.At)).Strict();
    }

    private static Seq<(int Block, Edge Edge)> Highest(IEnumerable<(int Block, Edge Edge)> active, double start, double end) {
        Seq<(int Block, Edge Edge)> edges = toSeq(active).Strict();
        return edges switch {
            [] => [],
            [var only] => [Clipped(only, start, end)],
            _ => Cut(),
        };

        Seq<(int Block, Edge Edge)> Cut() {
            Seq<double> breaks = toSeq(edges.SelectMany((first, index) => edges.Skip(index + 1).Choose(second => {
                double low = first.Edge.HeightAt(start) - second.Edge.HeightAt(start);
                double high = first.Edge.HeightAt(end) - second.Edge.HeightAt(end);
                return (low, high) is ( < 0d, > 0d) or ( > 0d, < 0d) ? Some(double.Lerp(start, end, low / (low - high))) : None;
            })).Append(start).Append(end).Distinct().Order()).Strict();
            return breaks.Zip(breaks.Tail, (from, to) => Clipped(edges.MaxBy(row => row.Edge.HeightAt(double.Lerp(from, to, 0.5d))), from, to)).Strict();
        }

        static (int Block, Edge Edge) Clipped((int Block, Edge Edge) row, double from, double to)
            => (row.Block, new Edge(new(from, row.Edge.HeightAt(from)), new(to, row.Edge.HeightAt(to))));
    }

    private static Option<(double Volume, Complex Moment)> Between(Edge floor, Strip strip) {
        double from = double.Max(floor.Start.Real, strip.Start.At);
        double to = double.Min(floor.End.Real, strip.End.At);
        double first = Gap(from);
        double last = Gap(to);
        return (first, last) switch {
            ( <= 0d, <= 0d) => None,
            ( < 0d, > 0d) => Integrated(double.Lerp(from, to, first / (first - last)), to),
            ( > 0d, < 0d) => Integrated(from, double.Lerp(from, to, first / (first - last))),
            _ => Integrated(from, to),
        };

        double Gap(double at) => strip.At(at).Height - floor.HeightAt(at);

        Option<(double Volume, Complex Moment)> Integrated(double start, double end) {
            (double amount, Complex moment) = Sample(0);
            (double additional, Complex other) = Sample(1);
            return amount + additional is > 0d and < double.PositiveInfinity and var volume ? Some((volume, moment + other)) : None;

            (double Volume, Complex Moment) Sample(int index) {
                double at = double.Lerp(start, end, s_quadrature.GetAbscissa(index));
                (double top, double depth) = strip.At(at);
                double bottom = floor.HeightAt(at);
                double weight = (end - start) * (top - bottom) * depth * s_quadrature.GetWeight(index);
                return (weight, weight * new Complex(at, double.Lerp(bottom, top, 0.5d)));
            }
        }
    }
}
