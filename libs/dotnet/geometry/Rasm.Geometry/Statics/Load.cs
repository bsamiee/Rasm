using System.Numerics;
using MathNet.Numerics;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;
using Rasm.Geometry.Curves;
using Rasm.Traversals;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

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

    // --- [REGIONS]

    public static Fin<Load> Region(ArcPolygon region, double density, Option<Complex> gravity = default, bool revolved = false)
        => from pull in Pull(gravity)
           from finite in Fault.Unless(!region.Shell.IsEmpty && region.Shell.ForAll(static vertex => Complex.IsFinite(vertex.Position)), GeometryReason.OutOfRange, region.Shell)
           let level = Level(pull)
           let origin = region.Shell[0].Position
           let local = region.Placed(-origin * Complex.Conjugate(level), Complex.Conjugate(level))
           let area = local.Area
           from sized in Fault.Unless(area is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, region.Shell)
           let box = local.Bounds
           let reach = level.Dot(origin)
           from shaped in (Fault.Unless(local.IsSimple(32d * Precision.DoublePrecision * Complex.Abs(box.Size.Planar)), GeometryReason.Shape, region.Shell),
                   Fault.Unless(!revolved || box.Min.X + reach >= 0d || box.Max.X + reach <= 0d, GeometryReason.OutOfRange, (box.Min.X + reach, box.Max.X + reach)))
               .Apply(static (_, _) => unit).As()
           let moments = local.Rings.Flatten().Map(side => Moments(side, revolved))
               .Fold((First: Complex.Zero, Second: Complex.Zero), static (sum, side) => (sum.First + side.First, sum.Second + side.Second))
           let measure = revolved ? reach * area + moments.First.Real : area
           let centroid = (revolved ? reach * moments.First + moments.Second : moments.First) / measure
           from load in Weight(double.Abs(measure), origin + level * centroid, density, pull)
           select load;

    private static (Complex First, Complex Second) Moments(CircularArc side, bool revolved) {
        Complex middle = (side.Start + side.End) / 2d;
        Complex half = (side.End - side.Start) / 2d;
        double triangle = middle.Cross(half);
        Complex first = middle * (2d * triangle / 3d);
        Complex second = revolved ? triangle * (middle * (middle.Real / 2d) + half * (half.Real / 6d)) : Complex.Zero;
        return side.IsLine ? (first, second) : Segment();

        (Complex First, Complex Second) Segment() {
            double area = side.SignedSegmentArea;
            double square = half.Dot(half);
            double bulge = side.Bulge;
            double offset = (1d / bulge - bulge) / 2d;
            double shift = (bulge * bulge) switch {
                < 0.001d and var b => square * b * (8d / 15d + b * (16d / 105d + b * (-8d / 315d + b * (32d / 3465d - b * 40d / 9009d)))),
                _ => double.FusedMultiplyAdd(-offset, area, 2d * square / 3d),
            };
            Complex normal = -Complex.ImaginaryOne * half * shift;
            Complex moment = middle * area + normal;
            return (first + moment, revolved ? second + middle * moment.Real + normal * side.Center.Real + square * (area - offset * shift) / 4d : second);
        }
    }

    // --- [FILL]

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
        Seq<double> stations = crest.Map(static station => station.At).Strict();
        Seq<double> stops = toSeq(floors.Bind(static floor => Seq(floor.Start.Real, floor.End.Real)).AsEnumerable().Union(stations).Order()).Strict();
        return stops.Zip(stops.Tail).Bind(slab => {
            int next = stations.AsSpan().UpperBound(slab.First);
            return next > 0 && next < crest.Count ? Between(slab.First, slab.Second, crest[next - 1], crest[next]) : [];
        }).Strict();

        Seq<(int Block, double Volume, Complex Moment)> Between(double from, double to, (double At, double Height, double Depth) first, (double At, double Height, double Depth) last) {
            (double enter, double leave) = ((from - first.At) / (last.At - first.At), (to - first.At) / (last.At - first.At));
            (double Start, double End) top = (double.Lerp(first.Height, last.Height, enter), double.Lerp(first.Height, last.Height, leave));
            (double startDepth, double endDepth) = (double.Lerp(first.Depth, last.Depth, enter), double.Lerp(first.Depth, last.Depth, leave));
            Seq<(int Block, double Start, double End)> under = toSeq(index.Query(new Envelope(from, to, 0d, 0d))).Filter(floor => floor.Start.Real <= from && floor.End.Real >= to)
                .Map(floor => (floor.Block, Height(floor, from), Height(floor, to))).Strict();
            Seq<(double Start, double End)> lines = top.Cons(under.Map(static row => (row.Start, row.End))).Strict();
            Seq<double> cuts = toSeq(lines.Bind(one => lines.Choose(other =>
                (one.Start - other.Start, one.End - other.End) is ( < 0d and var below, > 0d and var above) ? Some(below / (below - above)) : None)).Add(0d).Add(1d).Distinct().Order()).Strict();
            return cuts.Zip(cuts.Tail).Choose(part => {
                double middle = (part.First + part.Second) / 2d;
                return under.Head.Map(_ => under.MaxBy(row => double.Lerp(row.Start, row.End, middle)))
                    .Filter(row => double.Lerp(row.Start, row.End, middle) < double.Lerp(top.Start, top.End, middle))
                    .Map(row => {
                        (double height, double depth, Complex start) = Slice(part.First);
                        (double rise, double breadth, Complex end) = Slice(part.Second);
                        double share = (part.Second - part.First) * (to - from) / 12d;
                        double mixed = (height + rise) * (depth + breadth);
                        double left = share * (mixed + 2d * height * depth);
                        double right = share * (mixed + 2d * rise * breadth);
                        return (row.Block, Volume: left + right, Moment: left * start + right * end);

                        (double Height, double Depth, Complex Center) Slice(double at) {
                            (double above, double below) = (double.Lerp(top.Start, top.End, at), double.Lerp(row.Start, row.End, at));
                            return (above - below, double.Lerp(startDepth, endDepth, at), new(double.Lerp(from, to, at), (above + below) / 2d));
                        }
                    });
            });
        }

        static double Height((int Block, Complex Start, Complex End) floor, double at)
            => double.Lerp(floor.Start.Imaginary, floor.End.Imaginary, (at - floor.Start.Real) / (floor.End.Real - floor.Start.Real));
    }
}
