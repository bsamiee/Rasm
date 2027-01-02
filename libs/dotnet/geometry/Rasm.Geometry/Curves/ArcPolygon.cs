using System.Numerics;
using MathNet.Numerics;
using NetTopologySuite.Index.Strtree;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct ArcVertex(
    Complex Position,
    double Bulge = 0d) {
    public bool IsCut { get; init; }
}

public sealed record ArcPolygon(Seq<ArcVertex> Shell, Seq<Seq<ArcVertex>> Holes = default) {
    private sealed record Side(CircularArc Arc, bool IsCut = false) {
        public ArcVertex Vertex => new(Arc.Start, Arc.Bulge) { IsCut = IsCut };

        public double Turn(Side next, double reach)
            => Euclid.Modulus(((Arc.At(1d - reach / Arc.Length) - Arc.End) / (next.Arc.At(reach / next.Arc.Length) - next.Arc.Start)).Phase, double.Tau);

        public Option<Side> Continued(Side next) {
            (Complex start, Complex end, double sweep) = (Arc.Start, next.Arc.End, Arc.Sweep + next.Arc.Sweep);
            double turn = ((end - next.Arc.Start) / (Arc.End - start) * Complex.FromPolarCoordinates(1d, -sweep / 2d)).Phase;
            return IsCut == next.IsCut && double.Abs(turn) <= Smooth && double.Abs(sweep) <= double.Pi + Smooth
                && double.Abs(Arc.Curvature - next.Arc.Curvature) * Complex.Abs(end - start) <= Smooth ? Some(new Side(CircularArc.Between(start, end, double.Tan(sweep / 4d)), IsCut)) : None;
        }

        public bool Crosses(Complex point) {
            Complex chord = Arc.End - Arc.Start;
            double left = chord.Cross(point - Arc.Start) switch {
                0d => chord.Imaginary is 0d ? chord.Real : -chord.Imaginary,
                var across => across,
            };
            bool beyond = left * Arc.Sweep < 0d && Complex.Abs(point - Arc.Center) < Arc.Radius;
            return ((Arc.Start.Imaginary > point.Imaginary) != (Arc.End.Imaginary > point.Imaginary) && left * chord.Imaginary > 0d) != beyond;
        }
    }

    private const int MaxDepth = 16;
    private const double Roundoff = 1e-9;
    private const double Smooth = 1e-7;

    private readonly Seq<(Seq<ArcVertex> Vertices, Seq<Side> Sides, double Area)> _rings = Shell.Cons(Holes).Map(static (ring, index) => {
        Seq<Side> sides = Sided(ring);
        double area = Measured(sides);
        return (index, area) is (0, < 0d) or ( > 0, > 0d) && Turned(sides) is var oriented
            ? (Vertices(oriented), oriented, -area) : (ring.Strict(), sides, area);
    }).Strict();

    public Seq<ArcVertex> Shell => _rings[0].Vertices;
    public Seq<Seq<ArcVertex>> Holes => _rings.Tail.Map(static ring => ring.Vertices).Strict();
    public Seq<Seq<CircularArc>> Rings => Edges.Map(static ring => ring.Map(static side => side.Arc).Strict()).Strict();
    public double Area => _rings.Sum(static ring => ring.Area);
    public Bounds Bounds => _rings[0].Sides.Map(static side => side.Arc.Bounds).Reduce(static (box, next) => box.Union(next));

    private Seq<Seq<Side>> Edges => _rings.Map(static ring => ring.Sides).Strict();

    private static Seq<Side> Sided(Seq<ArcVertex> ring)
        => ring.Zip(ring.Tail + ring.Take(1), static (from, to) => new Side(CircularArc.Between(from.Position, to.Position, from.Bulge), from.IsCut)).Strict();

    private static Seq<ArcVertex> Vertices(Seq<Side> ring) => ring.Map(static side => side.Vertex).Strict();
    private static Seq<Side> Turned(Seq<Side> ring) => ring.Rev().Map(static side => side with { Arc = side.Arc.Reversed() }).Strict();

    public static ArcPolygon Rectangle(double left, double bottom, double right, double top)
        => new([new(new(left, bottom)), new(new(right, bottom)), new(new(right, top)), new(new(left, top))]);

    public static Seq<ArcVertex> Traced(Func<double, Complex> curve, Seq<double> stations, double tolerance, int maxDepth = MaxDepth) {
        Seq<Side> sides = Followed(curve, stations, tolerance, maxDepth);
        return (Vertices(sides) + sides.Last.Map(static side => new ArcVertex(side.Arc.End)).ToSeq()).Strict();
    }

    private static Seq<Side> Followed(Func<double, Complex> curve, Seq<double> stations, double tolerance, int maxDepth) {
        Seq<(double At, Complex Point)> points = stations.Map(at => (at, curve(at))).Strict();
        return Smoothed(points.Zip(points.Tail).Bind(span => Fitted(span.First, span.Second, maxDepth)));

        Seq<Side> Fitted((double At, Complex Point) from, (double At, Complex Point) to, int depth) {
            double middle = double.Lerp(from.At, to.At, 0.5d);
            (Complex start, Complex between, Complex last) = (from.Point, curve(middle), to.Point);
            CircularArc arc = CircularArc.Between(start, last, double.Tan(((last - between) / (between - start)).Phase / 2d));
            double reach = double.Max(tolerance, Roundoff * Complex.Abs(last - start));
            return depth > 0 && middle != from.At && middle != to.At
                && (arc.Closest(between).Distance > reach || Seq(from.At, to.At).Exists(end => arc.Closest(curve(double.Lerp(end, middle, 0.5d))).Distance > reach))
                ? Fitted(from, (middle, between), depth - 1) + Fitted((middle, between), to, depth - 1) : [new Side(arc)];
        }
    }

    // --- [MEASURES]

    public static double Length(Seq<ArcVertex> path) => Sided(path).Init.Sum(static side => side.Arc.Length);

    public static Seq<Complex> Flattened(Seq<ArcVertex> path, double tolerance)
        => (Sided(path).Init.Bind(side => side.Arc.Flattened(tolerance, includeEnd: false)) + path.Last.Map(static end => end.Position).ToSeq()).Strict();

    public Seq<Seq<Complex>> Flattened(double tolerance)
        => Edges.Map(ring => ring.Bind(side => side.Arc.Flattened(tolerance, includeEnd: false)).Add(ring[0].Arc.Start).Strict()).Strict();

    public bool Contains(Complex point) => Held(Edges, point);

    public bool IsSimple(double tolerance) {
        Seq<Seq<Side>> rings = Edges;
        return tolerance is >= 0d and < double.PositiveInfinity && _rings.ForAll(static ring => ring.Area is not 0d && double.IsFinite(ring.Area)
            && ring.Vertices.ForAll(static vertex => double.IsFinite(vertex.Bulge))
            && ring.Sides.ForAll(static side => side.Arc.Length is > 0d and < double.PositiveInfinity))
            && Indexed(rings, tolerance, self: true).Hits.ForAll(static hit => hit.First == hit.Second)
            && rings.Tail.Index().All(hole => Held([rings[0]], hole.Item[0].Arc.Start)
                && !rings.Tail.Index().Any(other => other.Index != hole.Index && Held([other.Item], hole.Item[0].Arc.Start)));
    }

    private static double Measured(Seq<Side> ring) => ring.Sum(side => side.Arc.AreaFrom(ring[0].Arc.Start));
    private static bool Held(Seq<Seq<Side>> rings, Complex point) => rings.Fold(initialState: false, (inside, ring) => ring.Fold(inside, (held, side) => held != side.Crosses(point)));

    // --- [PLACEMENT]

    public ArcPolygon Placed(Complex origin, Complex x, Option<Complex> y = default, double tolerance = Roundoff) {
        Func<CircularArc, Seq<CircularArc>> place = Placement(origin, x, y.IfNone(Complex.ImaginaryOne * x), tolerance);
        return new(Moved(_rings[0].Sides), _rings.Tail.Map(hole => Moved(hole.Sides)));

        Seq<ArcVertex> Moved(Seq<Side> ring) => ring.Bind(side => place(side.Arc).Map(arc => new ArcVertex(arc.Start, arc.Bulge) { IsCut = side.IsCut })).Strict();
    }

    internal static Func<CircularArc, Seq<CircularArc>> Placement(Complex origin, Complex x, Complex y, double tolerance) {
        bool mirrored = x.Cross(y) < 0d;
        bool circular = Complex.Abs(y - (mirrored ? -x : x) * Complex.ImaginaryOne) <= Roundoff * Complex.Abs(x);
        return arc => circular || arc.IsLine ? Seq(arc.Placed(At, mirrored))
            : Followed(t => At(arc.At(t)), [0d, 0.5d, 1d], tolerance, MaxDepth).Map(static side => side.Arc);

        Complex At(Complex point) => origin + point.Real * x + point.Imaginary * y;
    }

    public ArcPolygon Inflated(double distance) {
        return new(Vertices(Moved(_rings[0].Sides)), _rings.Tail.Map(hole => Moved(hole.Sides)).Filter(static ring => Measured(ring) < 0d).Map(Vertices));

        Seq<Side> Moved(Seq<Side> ring) {
            Seq<Side> sides = ring.Choose(side => side.Arc.Offset(-distance).Map(arc => side with { Arc = arc })).Strict();
            Seq<Complex> corners = (sides.Last.ToSeq() + sides.Init).Zip(sides, static (before, after) => Corner(before.Arc, after.Arc)).Strict();
            return sides.Zip(corners.Zip(corners.Tail + corners.Head.ToSeq()), static (side, ends) => side with { Arc = side.Arc.Spanning(ends.First, ends.Second) }).Strict();
        }

        static Complex Corner(CircularArc before, CircularArc after) {
            Complex between = (before.End + after.Start) / 2d;
            double reach = Roundoff * (Complex.Abs(before.End - before.Start) + Complex.Abs(after.End - after.Start));
            return Complex.Abs(before.End - after.Start) <= reach ? between
                : toSeq(before.Meets(after, reach).OrderBy(at => Complex.Abs(at - between))).Head.IfNone(between);
        }
    }

    // --- [COMBINATIONS]

    public Seq<ArcPolygon> Union(ArcPolygon other, double tolerance) => Combined(other, within: false, enclosed: false, tolerance);
    public Seq<ArcPolygon> Intersection(ArcPolygon other, double tolerance) => Combined(other, within: true, enclosed: true, tolerance);
    public Seq<ArcPolygon> Difference(ArcPolygon other, double tolerance) => Combined(other, within: false, enclosed: true, tolerance);

    private static (STRtree<(CircularArc Arc, int Ring, int Edge)> Tree, Seq<((int Ring, double At) First, (int Ring, double At) Second)> Hits)
        Indexed(Seq<Seq<Side>> rings, double tolerance, bool self) {
        Seq<(CircularArc Arc, int Ring, int Edge)> edges = rings.Map(static (ring, index) => ring.Map((side, edge) => (side.Arc, index, edge))).Flatten().Strict();
        STRtree<(CircularArc Arc, int Ring, int Edge)> tree = new();
        edges.Iter(edge => tree.Insert(edge.Arc.Envelope(), edge));
        tree.Build();
        return (tree, from first in edges
                      from second in toSeq(tree.Query(first.Arc.Envelope(tolerance)))
                      where second.Ring > first.Ring || (self && second.Ring == first.Ring && second.Edge > first.Edge)
                      from hit in first.Arc.Crossings(second.Arc, tolerance)
                      select ((first.Ring, (first.Edge + hit.First) % rings[first.Ring].Count), (second.Ring, (second.Edge + hit.Second) % rings[second.Ring].Count)));
    }

    private Seq<ArcPolygon> Combined(ArcPolygon other, bool within, bool enclosed, double tolerance) {
        Seq<Seq<Side>> own = Edges;
        Seq<Seq<Side>> others = other.Edges.Map(ring => ring.Map(side => side with { IsCut = side.IsCut || enclosed }).Strict()).Strict();
        Seq<Seq<Side>> all = (own + others).Strict();
        (STRtree<(CircularArc Arc, int Ring, int Edge)> tree, Seq<((int Ring, double At) First, (int Ring, double At) Second)> hits) = Indexed(all, tolerance, self: false);
        ILookup<int, double> met = hits.Bind(static hit => Seq(hit.First, hit.Second)).ToLookup(static station => station.Ring, static station => station.At);
        Seq<(Seq<Side> Ring, double Area)> rings = Linked(all.Map(Stretches).Flatten().Strict(), tolerance)
            .Bind(ring => Parted(ring, tolerance)).Map(static ring => Smoothed(ring, closed: true)).Map(static ring => (Ring: ring, Area: Measured(ring)))
            .Filter(row => double.Abs(row.Area) > tolerance * tolerance).Strict();
        Seq<(Seq<Side> Ring, double Area)> shells = rings.Filter(static row => row.Area > 0d).Strict();
        ILookup<int, Seq<ArcVertex>> holes = rings.Filter(static row => row.Area < 0d).ToLookup(hole => {
            Complex point = hole.Ring[0].Arc.At(0.5d);
            return shells.Index().Where(shell => Held([shell.Item.Ring], point)).OrderBy(static shell => shell.Item.Area)
                .Select(static shell => shell.Index).FirstOrDefault(-1);
        }, static hole => Vertices(hole.Ring));
        return shells.Map((shell, index) => new ArcPolygon(Vertices(shell.Ring), toSeq(holes[index]))).Strict();

        Seq<Seq<Side>> Stretches(Seq<Side> ring, int index) {
            bool primary = index < own.Count;
            Seq<double> stops = toSeq(met[index].Order())
                .Fold(Seq<double>(), (held, at) => held.Last.Exists(prior => Complex.Abs(Reached(prior) - Reached(at)) <= tolerance) ? held : held.Add(at));
            Seq<(double From, double To)> spans = stops.Zip(stops.Tail + stops.Take(1).Map(at => at + ring.Count)).Strict();
            Seq<Seq<Side>> kept = spans.IsEmpty ? Keeps(0.5d) ? [ring] : []
                : spans.Filter(span => Keeps((span.From + span.To) / 2d)).Map(span => Path(ring, span.From, span.To));
            return primary || within == enclosed ? kept : kept.Map(Turned);

            Complex Reached(double station) => ring[(int)station].Arc.At(station % 1d);

            bool Keeps(double station) {
                CircularArc arc = ring[(int)station % ring.Count].Arc;
                double local = station % 1d;
                Complex point = arc.At(local);
                return toSeq(tree.Query(new(point.Real - tolerance, point.Real + tolerance, point.Imaginary - tolerance, point.Imaginary + tolerance)))
                    .Filter(edge => (edge.Ring < own.Count) != primary && arc.Coincident(edge.Arc, tolerance))
                    .Choose(edge => edge.Arc.Parameter(point, tolerance).Map(at => arc.Tangent(local).Dot(edge.Arc.Tangent(at)) > 0d)).Head
                    .Match(Some: aligned => primary && aligned == (within == enclosed), None: () => primary ? Held(others, point) == within : Held(own, point) == enclosed);
            }
        }
    }

    private static Seq<Seq<Side>> Linked(Seq<Seq<Side>> stretches, double tolerance)
        => toSeq(LanguageExt.List.unfold(stretches, remaining => remaining.Head.Map(open => {
            Seq<(Seq<Side> Next, int Place, double Gap)> candidates = remaining.Map((next, place) => (next, place, Complex.Abs(next[0].Arc.Start - open[^1].Arc.End))).Strict();
            double limit = candidates.Min(static row => row.Gap) + tolerance;
            Seq<(Seq<Side> Next, int Place, double Gap)> near = candidates.Filter(row => row.Gap <= limit).Strict();
            double reach = near.Min(row => double.Min(row.Next[0].Arc.Length, open[^1].Arc.Length)) / 64d;
            (Seq<Side> next, int place, _) = near.MinBy(row => open[^1].Turn(row.Next[0], reach));
            return place is 0 ? (Some(open), remaining.Tail) : (Option<Seq<Side>>.None, (open + next).Strict().Cons((remaining.Tail.Take(place - 1) + remaining.Skip(place + 1)).Strict()));
        }))).Somes().Strict();

    private static Seq<Side> Smoothed(Seq<Side> ring, bool closed = false) {
        Seq<Side> sides = ring.Fold(Seq<Side>(), static (held, side) => held.Last.Bind(prior => prior.Continued(side))
            .Match(Some: longer => held.Init.Add(longer), None: () => held.Add(side))).Strict();
        return sides.Last.Filter(_ => closed && sides.Count > 2).Bind(last => last.Continued(sides[0]))
            .Match(Some: longer => sides.Tail.Init.Add(longer).Strict(), None: () => sides);
    }

    private static Seq<Seq<Side>> Parted(Seq<Side> ring, double tolerance) {
        (Seq<Side> open, Seq<Seq<Side>> loops) = ring.Fold((Open: Seq<Side>(), Loops: Seq<Seq<Side>>()), (held, side) => {
            Seq<Side> walked = held.Open.Add(side);
            return toSeq(Range(0, walked.Count)).Find(at => Complex.Abs(walked[at].Arc.Start - side.Arc.End) <= tolerance)
                .Match(Some: at => (walked.Take(at).Strict(), held.Loops.Add(walked.Skip(at).Strict())), None: () => (walked, held.Loops));
        });
        return open.IsEmpty ? loops : loops.Add(open);
    }

    private static Seq<Side> Path(Seq<Side> ring, double from, double to)
        => toSeq(Range((int)from, (int)double.Ceiling(to) - (int)from)).Map(index =>
                (Side: ring[index % ring.Count], From: double.Max(from, index) - index, To: double.Min(to, index + 1d) - index))
            .Filter(static part => part.From < part.To).Map(static part => part.Side with { Arc = part.Side.Arc.Part(part.From, part.To) }).Strict();
}
