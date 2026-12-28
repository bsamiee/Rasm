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
    private const double Straight = 1e-12;
    private const double Smooth = 1e-7;

    private sealed record Side(Complex From, Complex To, double Bulge, bool IsCut = false) {
        public Complex Chord => To - From;

        private double Quarter => double.Atan(Bulge);

        private double Curvature => 4d * Bulge / (Complex.Abs(Chord) * (1d + Bulge * Bulge));

        public Option<CircularArc> Arc { get; } = double.Abs(Bulge) > Straight
            ? Some(new CircularArc((From + To) / 2d + Complex.ImaginaryOne * (To - From) * ((1d - Bulge * Bulge) / (4d * Bulge)), From, 4d * double.Atan(Bulge))) : None;

        public Side Reversed() => new(To, From, -Bulge, IsCut);

        public double Length => Arc.Match(Some: static arc => arc.Length, None: () => Complex.Abs(Chord));

        public ArcVertex Vertex => new(From, Bulge) { IsCut = IsCut };

        public double SignedArea => From.Cross(To) / 2d + Arc.Map(static arc => arc.SignedSegmentArea).IfNone(0d);

        public static Side Through(Complex from, Complex middle, Complex to) => new(from, to, double.Tan(((to - middle) / (middle - from)).Phase / 2d));

        public Complex At(double share) => Arc.Match(Some: arc => arc.At(share), None: () => From + Chord * share);

        public double Off(Complex at) => double.Abs(Arc.Match(Some: arc => arc.Circle.Distance(at), None: () => Chord.Cross(at - From) / Complex.Abs(Chord)));

        public Seq<Complex> Steps(double tolerance) {
            int count = Arc.Map(arc => int.Max(1, (int)double.Ceiling(double.Abs(arc.Sweep) / (2d * double.Acos(double.Max(0d, 1d - tolerance / arc.Radius)))))).IfNone(1);
            return toSeq(Range(0, count)).Map(step => At((double)step / count));
        }

        public Complex Inward(double share) => Complex.ImaginaryOne * Arc.Match(Some: arc => arc.Tangent(share), None: () => Chord / Complex.Abs(Chord));

        public double Turn(Side next, double reach)
            => Euclid.Modulus(((At(1d - reach / Length) - To) / (next.At(reach / next.Length) - next.From)).Phase, double.Tau);

        public Side Part(double from, double to) => (from, to) is (0d, 1d) ? this : new(At(from), At(to), double.Tan((to - from) * Quarter), IsCut);

        public Option<Side> Continued(Side next) {
            double turn = (next.Chord / Chord * Complex.FromPolarCoordinates(1d, -2d * (Quarter + next.Quarter))).Phase;
            return IsCut == next.IsCut && double.Abs(turn) <= Smooth && double.Abs(Quarter + next.Quarter) <= double.Pi / 4d + Smooth
                && double.Abs(Curvature - next.Curvature) * Complex.Abs(next.To - From) <= Smooth ? Some(new Side(From, next.To, double.Tan(Quarter + next.Quarter), IsCut)) : None;
        }

        public bool Crosses(Complex point) {
            double left = Chord.Cross(point - From) switch {
                0d => Chord.Imaginary is 0d ? Chord.Real : -Chord.Imaginary,
                var across => across,
            };
            bool beyond = left * Bulge < 0d && Arc.Exists(arc => Complex.Abs(point - arc.Center) < arc.Radius);
            return ((From.Imaginary > point.Imaginary) != (To.Imaginary > point.Imaginary) && left * Chord.Imaginary > 0d) != beyond;
        }

        // --- [CROSSINGS]

        private Seq<Complex> Meets(Side other, double tolerance) {
            return Arc.Match(
                Some: arc => other.Arc.Match(Some: next => arc.Circle.Crossings(next.Circle, tolerance), None: () => arc.Circle.Crossings(other.From, other.Chord, tolerance)),
                None: () => other.Arc.Match(Some: next => next.Circle.Crossings(From, Chord, tolerance), None: Lines));

            Seq<Complex> Lines() {
                double turn = Chord.Cross(other.Chord);
                return double.Abs(turn) > Straight * Complex.Abs(Chord) * Complex.Abs(other.Chord) ? [From + Chord * ((other.From - From).Cross(other.Chord) / turn)] : [];
            }
        }

        private Option<double> Share(Complex at, double tolerance) {
            double reach = Complex.Abs(Chord);
            double along = Chord.Dot(at - From) / reach;
            return Arc.Match(Some: arc => arc.Parameter(at, tolerance), None: () => along switch {
                _ when along < -tolerance || along > reach + tolerance => None,
                _ when along <= tolerance => 0d,
                _ when along >= reach - tolerance => 1d,
                _ => Some(along / reach),
            });
        }

        public Seq<(double Here, double There)> Crossings(Side other, double tolerance)
            => Meets(other, tolerance).Choose(at =>
                from here in Share(at, tolerance)
                from there in other.Share(at, tolerance)
                select (Here: here, There: there)).Strict();

        // --- [OFFSETS]

        public Option<Side> Shifted(double distance)
            => Arc.Exists(arc => arc.Radius + double.Sign(arc.Sweep) * distance <= Roundoff * arc.Radius) ? None
                : Some(new Side(From - distance * Inward(0d), To - distance * Inward(1d), Bulge, IsCut));

        public Complex Meeting(Side next) {
            Complex between = (To + next.From) / 2d;
            double reach = Roundoff * (Complex.Abs(Chord) + Complex.Abs(next.Chord));
            return Complex.Abs(To - next.From) <= reach ? between
                : Meets(next, reach).Fold(Option<Complex>.None, (held, at) => held.Filter(nearest => Complex.Abs(nearest - between) <= Complex.Abs(at - between)) || Some(at)).IfNone(between);
        }

        public Side Between(Complex from, Complex to)
            => new(from, to, Arc.Map(arc => double.Tan((arc.Sweep + double.Ieee754Remainder(((to - arc.Center) / (from - arc.Center)).Phase - arc.Sweep, double.Tau)) / 4d)).IfNone(0d), IsCut);
    }

    public Seq<ArcVertex> Shell { get; } = Wound(Shell, 1d);

    public Seq<Seq<ArcVertex>> Holes { get; } = Holes.Map(static hole => Wound(hole, -1d)).Strict();

    private Seq<Seq<Side>> Edges => Shell.Cons(Holes).Map(static ring => Sided(ring)).Strict();

    private static Seq<Side> Sided(Seq<ArcVertex> ring)
        => ring.Zip(ring.Tail + ring.Take(1), static (from, to) => new Side(from.Position, to.Position, from.Bulge, from.IsCut)).Strict();

    private static Seq<ArcVertex> Vertices(Seq<Side> ring) => ring.Map(static side => side.Vertex).Strict();

    private static Seq<Side> Turned(Seq<Side> ring) => ring.Rev().Map(static side => side.Reversed()).Strict();

    private static Seq<ArcVertex> Wound(Seq<ArcVertex> ring, double sense) => Measured(Sided(ring)) * sense < 0d ? Vertices(Turned(Sided(ring))) : ring.Strict();

    // --- [CREATION]

    public static ArcPolygon Rectangle(double left, double bottom, double right, double top)
        => new([new(new(left, bottom)), new(new(right, bottom)), new(new(right, top)), new(new(left, top))]);

    [Description("Vertices along a curve that turns sharply at its stations alone, with sides that follow it to the tolerance and that go on as one line, or as one circle up to half a turn, where neighbors agree. The last vertex ends the curve")]
    public static Seq<ArcVertex> Traced(Func<double, Complex> curve, Seq<double> stations, double tolerance) {
        Seq<Side> sides = Smoothed(stations.Zip(stations.Tail).Bind(span => Fitted(span.First, span.Second)));
        return (sides.Map(static side => side.Vertex) + sides.Last.Map(static side => new ArcVertex(side.To)).ToSeq()).Strict();

        Seq<Side> Fitted(double from, double to) {
            double middle = (from + to) / 2d;
            Side side = Side.Through(curve(from), curve(middle), curve(to));
            double reach = double.Max(tolerance, Roundoff * Complex.Abs(side.Chord));
            return Seq(from, to).Exists(end => side.Off(curve((end + middle) / 2d)) > reach) ? Fitted(from, middle) + Fitted(middle, to) : [side];
        }
    }

    // --- [MEASURES]

    [Description("Shell and then each hole, as sides from one vertex to the next with an arc where they are circular")]
    public Seq<Seq<(Complex From, Complex To, Option<CircularArc> Arc)>> Rings
        => Edges.Map(static ring => ring.Map(static side => (side.From, side.To, side.Arc)).Strict()).Strict();

    [Description("Length along the vertices of an open path")]
    public static double Length(Seq<ArcVertex> path) => Sided(path).Init.Sum(static side => side.Length);

    [Description("An open path as a line that leaves a circular side by no more than the tolerance")]
    public static Seq<Complex> Flattened(Seq<ArcVertex> path, double tolerance)
        => (Sided(path).Init.Bind(side => side.Steps(tolerance)) + path.Last.Map(static end => end.Position).ToSeq()).Strict();

    [Description("Shell and then each hole as a closed line that leaves a circular side by no more than the tolerance")]
    public Seq<Seq<Complex>> Flattened(double tolerance)
        => Edges.Map(ring => ring.Bind(side => side.Steps(tolerance)).Add(ring[0].From).Strict()).Strict();

    public double Area => Edges.Sum(static ring => Measured(ring));

    [Description("Box in the plane z = 0")]
    public Bounds Bounds
        => Sided(Shell).Map(static side => side.Arc.Map(static arc => arc.Bounds).IfNone(() => Bounds.FiniteExtent([side.From.Raised, side.To.Raised])))
            .Reduce(static (box, next) => box.Union(next));

    public bool Contains(Complex point) => Held(Edges, point);

    private static double Measured(Seq<Side> ring) => ring.Sum(static side => side.SignedArea);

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
            Seq<Side> sides = ring.Choose(side => side.Shifted(distance)).Strict();
            Seq<Complex> corners = (sides.Last.ToSeq() + sides.Init).Zip(sides, static (before, after) => before.Meeting(after)).Strict();
            return sides.Zip(corners.Zip(corners.Tail + corners.Head.ToSeq()), static (side, ends) => side.Between(ends.First, ends.Second)).Strict();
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
            Side side = ring[(int)station % ring.Count];
            return side.At(station % 1d) + 4d * tolerance * inward * side.Inward(station % 1d);
        }

        Seq<Seq<Side>> Stretches(Seq<Side> ring, int index, Func<double, bool> keeps) {
            Seq<double> stops = toSeq(met.Filter(hit => hit.Ring == index).Map(hit => hit.At % ring.Count).Order())
                .Fold(Seq<double>(), (held, at) => held.Last.Exists(prior => Complex.Abs(Reached(prior) - Reached(at)) <= tolerance) ? held : held.Add(at));
            Seq<(double From, double To)> spans = stops.Zip(stops.Tail + stops.Take(1).Map(at => at + ring.Count)).Strict();
            return spans.IsEmpty ? keeps(0.5d) ? [ring] : []
                : spans.Filter(span => keeps((span.From + span.To) / 2d)).Map(span => Path(ring, span.From, span.To)).Strict();

            Complex Reached(double station) => ring[(int)station].At(station % 1d);
        }
    }

    private static Seq<(double Here, double There)> Met(Seq<Side> ring, Seq<Side> other, double tolerance)
        => ring.Map((side, here) => other.Map((edge, there) => side.Crossings(edge, tolerance)
            .Map(hit => (Here: here + hit.Here, There: there + hit.There))).Flatten()).Flatten().Strict();

    private static Seq<Seq<Side>> Linked(Seq<Seq<Side>> stretches, double tolerance) {
        return stretches.IsEmpty ? [] : Followed(stretches[0], stretches.Tail.Strict());

        Seq<Seq<Side>> Followed(Seq<Side> open, Seq<Seq<Side>> rest) {
            Seq<(Seq<Side> Next, int Place, double Gap)> nexts = open.Cons(rest).Map((next, place) => (next, place, Complex.Abs(next[0].From - open[^1].To))).Strict();
            double least = nexts.Min(static row => row.Gap);
            Seq<(Seq<Side> Next, int Place, double Gap)> near = nexts.Filter(row => row.Gap <= least + tolerance).Strict();
            double reach = near.Min(row => double.Min(row.Next[0].Length, open[^1].Length)) / 64d;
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
            return toSeq(Range(0, walked.Count)).Find(at => Complex.Abs(walked[at].From - side.To) <= tolerance)
                .Match(Some: at => (walked.Take(at).Strict(), held.Loops.Add(walked.Skip(at).Strict())), None: () => (walked, held.Loops));
        });
        return open.IsEmpty ? loops : loops.Add(open);
    }

    private static Seq<Side> Path(Seq<Side> ring, double from, double to)
        => toSeq(Range((int)from, (int)double.Ceiling(to) - (int)from)).Map(index =>
                (Side: ring[index % ring.Count], From: double.Max(from, index) - index, To: double.Min(to, index + 1d) - index))
            .Filter(static part => part.To - part.From > Roundoff).Map(static part => part.Side.Part(part.From, part.To)).Strict();
}
