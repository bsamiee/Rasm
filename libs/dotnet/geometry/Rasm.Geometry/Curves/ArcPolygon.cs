using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct ArcVertex(
    Complex Position,
    [property: Description("Tangent of a quarter of the turn of the side that leaves here, 0 for a straight side and positive where it turns left")] double Bulge = 0d) {
    [Description("The side that leaves here follows the polygon this one was cut by")]
    public bool IsCut { get; init; }
}

[Description("Region inside a shell and outside its holes, all of straight and circular sides. The shell runs counterclockwise and every hole clockwise, whichever way they are given")]
public sealed record ArcPolygon(Seq<ArcVertex> Shell, Seq<Seq<ArcVertex>> Holes = default) {
    private const double Roundoff = 1e-9;
    private const double Smooth = 1e-7;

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

    public Seq<ArcVertex> Shell { get; } = Wound(Shell, 1d);

    public Seq<Seq<ArcVertex>> Holes { get; } = Holes.Map(static hole => Wound(hole, -1d)).Strict();

    private Seq<Seq<Side>> Edges => Shell.Cons(Holes).Map(static ring => Sided(ring)).Strict();

    private static Seq<Side> Sided(Seq<ArcVertex> ring)
        => ring.Zip(ring.Tail + ring.Take(1), static (from, to) => new Side(CircularArc.Between(from.Position, to.Position, from.Bulge), from.IsCut)).Strict();

    private static Seq<ArcVertex> Vertices(Seq<Side> ring) => ring.Map(static side => side.Vertex).Strict();

    private static Seq<Side> Turned(Seq<Side> ring) => ring.Rev().Map(static side => side with { Arc = side.Arc.Reversed() }).Strict();

    private static Seq<ArcVertex> Wound(Seq<ArcVertex> ring, double sense) => Measured(Sided(ring)) * sense < 0d ? Vertices(Turned(Sided(ring))) : ring.Strict();

    // --- [CREATION]

    public static ArcPolygon Rectangle(double left, double bottom, double right, double top)
        => new([new(new(left, bottom)), new(new(right, bottom)), new(new(right, top)), new(new(left, top))]);

    [Description("Vertices along a curve that turns sharply at its stations alone, with sides that follow it to the tolerance and that go on as one line, or as one circle up to half a turn, where neighbors agree. The last vertex ends the curve")]
    public static Seq<ArcVertex> Traced(Func<double, Complex> curve, Seq<double> stations, double tolerance) {
        Seq<Side> sides = Smoothed(stations.Zip(stations.Tail).Bind(span => Fitted(span.First, span.Second)));
        return (sides.Map(static side => side.Vertex) + sides.Last.Map(static side => new ArcVertex(side.Arc.End)).ToSeq()).Strict();

        Seq<Side> Fitted(double from, double to) {
            double middle = (from + to) / 2d;
            (Complex start, Complex between, Complex last) = (curve(from), curve(middle), curve(to));
            CircularArc arc = CircularArc.Between(start, last, double.Tan(((last - between) / (between - start)).Phase / 2d));
            double reach = double.Max(tolerance, Roundoff * Complex.Abs(last - start));
            return Seq(from, to).Exists(end => arc.Distance(curve((end + middle) / 2d)) > reach) ? Fitted(from, middle) + Fitted(middle, to) : [new Side(arc)];
        }
    }

    // --- [MEASURES]

    [Description("Sides of the shell and then of each hole, from one vertex to the next")]
    public Seq<Seq<CircularArc>> Rings => Edges.Map(static ring => ring.Map(static side => side.Arc).Strict()).Strict();

    [Description("Length along the vertices of an open path")]
    public static double Length(Seq<ArcVertex> path) => Sided(path).Init.Sum(static side => side.Arc.Length);

    [Description("An open path as a line that leaves a circular side by no more than the tolerance")]
    public static Seq<Complex> Flattened(Seq<ArcVertex> path, double tolerance)
        => (Sided(path).Init.Bind(side => side.Arc.Steps(tolerance)) + path.Last.Map(static end => end.Position).ToSeq()).Strict();

    [Description("Shell and then each hole as a closed line that leaves a circular side by no more than the tolerance")]
    public Seq<Seq<Complex>> Flattened(double tolerance)
        => Edges.Map(ring => ring.Bind(side => side.Arc.Steps(tolerance)).Add(ring[0].Arc.Start).Strict()).Strict();

    public double Area => Edges.Sum(static ring => Measured(ring));

    [Description("Box in the plane z = 0")]
    public Bounds Bounds => Sided(Shell).Map(static side => side.Arc.Bounds).Reduce(static (box, next) => box.Union(next));

    public bool Contains(Complex point) => Held(Edges, point);

    private static double Measured(Seq<Side> ring) => ring.Sum(static side => side.Arc.AreaFromOrigin);

    private static bool Held(Seq<Seq<Side>> rings, Complex point) => rings.Fold(initialState: false, (inside, ring) => ring.Fold(inside, (held, side) => held != side.Crosses(point)));

    // --- [PLACEMENT]

    public ArcPolygon Placed(Complex origin, Complex scaleRotation) {
        return new(Moved(Shell), Holes.Map(Moved));

        Seq<ArcVertex> Moved(Seq<ArcVertex> ring) => ring.Map(vertex => vertex with { Position = origin + scaleRotation * vertex.Position }).Strict();
    }

    [Description("Sides moved out of the region by the distance, into it where it is negative, and extended until neighbors meet. It crosses itself where sides that face one another pass")]
    public ArcPolygon Inflated(double distance) {
        return new(Vertices(Moved(Sided(Shell))), Holes.Map(hole => Moved(Sided(hole))).Filter(static ring => Measured(ring) < 0d).Map(static ring => Vertices(ring)));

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

    [Description("Regions either polygon holds")]
    public Seq<ArcPolygon> Union(ArcPolygon other, double tolerance) => Combined(other, within: false, enclosed: false, tolerance);

    [Description("Regions both polygons hold")]
    public Seq<ArcPolygon> Intersection(ArcPolygon other, double tolerance) => Combined(other, within: true, enclosed: true, tolerance);

    [Description("Regions of this polygon the other leaves")]
    public Seq<ArcPolygon> Difference(ArcPolygon other, double tolerance) => Combined(other, within: false, enclosed: true, tolerance);

    private Seq<ArcPolygon> Combined(ArcPolygon other, bool within, bool enclosed, double tolerance) {
        Seq<Seq<Side>> own = Edges;
        Seq<Seq<Side>> others = other.Edges.Map(ring => ring.Map(side => side with { IsCut = side.IsCut || enclosed }).Strict()).Strict();
        Seq<Seq<Side>> all = (own + others).Strict();
        Seq<(int Ring, double At)> met = toSeq(from first in Enumerable.Range(0, all.Count)
                                               from second in Enumerable.Range(first + 1, all.Count - first - 1)
                                               from hit in Met(all[first], all[second], tolerance)
                                               from station in Seq((first, hit.Here), (second, hit.There))
                                               select station).Strict();
        Seq<Seq<Side>> kept = own.Map((ring, index) => Stretches(ring, index,
            station => Held(others, Beside(ring, station, enclosed ? 1d : -1d)) == within)).Flatten().Strict();
        Seq<Seq<Side>> added = others.Map((ring, index) => Stretches(ring, own.Count + index,
            station => Seq(1d, -1d).ForAll(side => Held(own, Beside(ring, station, side)) == enclosed))).Flatten().Strict();
        Seq<Seq<Side>> rings = Linked((kept + (within == enclosed ? added : added.Map(Turned))).Strict(), tolerance)
            .Bind(ring => Parted(ring, 4d * tolerance)).Map(Simplified).Strict();
        Seq<Seq<Side>> shells = rings.Filter(ring => Measured(ring) > tolerance * tolerance).Strict();
        ILookup<int, Seq<Side>> holes = rings.Filter(ring => Measured(ring) < -tolerance * tolerance).ToLookup(hole =>
            toSeq(Range(0, shells.Count)).Filter(at => Held([shells[at]], Beside(hole, 0.5d, 1d))).OrderBy(at => Measured(shells[at])).FirstOrDefault(-1));
        return shells.Map((shell, index) => new ArcPolygon(Vertices(shell), toSeq(holes[index]).Map(static hole => Vertices(hole)))).Strict();

        Complex Beside(Seq<Side> ring, double station, double inward) {
            CircularArc arc = ring[(int)station % ring.Count].Arc;
            return arc.At(station % 1d) + 4d * tolerance * inward * arc.Normal(station % 1d);
        }

        Seq<Seq<Side>> Stretches(Seq<Side> ring, int index, Func<double, bool> keeps) {
            Seq<double> stops = toSeq(met.Filter(hit => hit.Ring == index).Map(hit => hit.At % ring.Count).Order())
                .Fold(Seq<double>(), (held, at) => held.Last.Exists(prior => Complex.Abs(Reached(prior) - Reached(at)) <= tolerance) ? held : held.Add(at));
            Seq<(double From, double To)> spans = stops.Zip(stops.Tail + stops.Take(1).Map(at => at + ring.Count)).Strict();
            return spans.IsEmpty ? keeps(0.5d) ? [ring] : []
                : spans.Filter(span => keeps((span.From + span.To) / 2d)).Map(span => Path(ring, span.From, span.To)).Strict();

            Complex Reached(double station) => ring[(int)station].Arc.At(station % 1d);
        }
    }

    private static Seq<(double Here, double There)> Met(Seq<Side> ring, Seq<Side> other, double tolerance)
        => ring.Map((side, here) => other.Map((edge, there) => side.Arc.Crossings(edge.Arc, tolerance)
            .Map(hit => (Here: here + hit.First, There: there + hit.Second))).Flatten()).Flatten().Strict();

    private static Seq<Seq<Side>> Linked(Seq<Seq<Side>> stretches, double tolerance) {
        return stretches.IsEmpty ? [] : Followed(stretches[0], stretches.Tail.Strict());

        Seq<Seq<Side>> Followed(Seq<Side> open, Seq<Seq<Side>> rest) {
            Seq<(Seq<Side> Next, int Place, double Gap)> nexts = open.Cons(rest).Map((next, place) => (next, place, Complex.Abs(next[0].Arc.Start - open[^1].Arc.End))).Strict();
            double least = nexts.Min(static row => row.Gap);
            Seq<(Seq<Side> Next, int Place, double Gap)> near = nexts.Filter(row => row.Gap <= least + tolerance).Strict();
            double reach = near.Min(row => double.Min(row.Next[0].Arc.Length, open[^1].Arc.Length)) / 64d;
            (Seq<Side> next, int place, _) = near.MinBy(row => open[^1].Turn(row.Next[0], reach));
            return place is 0 ? open.Cons(Linked(rest, tolerance)) : Followed((open + next).Strict(), (rest.Take(place - 1) + rest.Skip(place)).Strict());
        }
    }

    private static Seq<Side> Smoothed(Seq<Side> sides)
        => sides.Fold(Seq<Side>(), static (held, side) => held.Last.Bind(prior => prior.Continued(side))
            .Match(Some: longer => held.Init.Add(longer), None: () => held.Add(side))).Strict();

    private static Seq<Side> Simplified(Seq<Side> ring) {
        Seq<Side> sides = Smoothed(ring);
        return sides.Last.Filter(_ => sides.Count > 2).Bind(last => last.Continued(sides[0]))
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
            .Filter(static part => part.To - part.From > Roundoff).Map(static part => part.Side with { Arc = part.Side.Arc.Part(part.From, part.To) }).Strict();
}
