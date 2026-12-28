using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct ArcVertex(
    Complex Place,
    [property: Description("Tangent of a quarter of the turn of the side that leaves here, 0 for a straight side and positive where it turns left")] double Bulge = 0d) {
    [Description("The side that leaves here follows the outline the polygon was cut by")]
    public bool IsCut { get; init; }
}

[Description("Closed outline of straight and circular sides, counterclockwise round what it holds and clockwise round a hole")]
public sealed record ArcPolygon(Seq<ArcVertex> Vertices) {
    private const double Roundoff = 1e-9;
    private const double Straight = 1e-12;
    private const double Smooth = 1e-7;

    private sealed record Side(Complex From, Complex To, double Bulge, bool IsCut = false) {
        public Complex Chord => To - From;

        private double Quarter => double.Atan(Bulge);

        private double Curvature => 4d * Bulge / (Complex.Abs(Chord) * (1d + Bulge * Bulge));

        public Option<CircularArc> Arc { get; } = double.Abs(Bulge) > Straight
            ? Some(new CircularArc((From + To) / 2d + Complex.ImaginaryOne * (To - From) * ((1d - Bulge * Bulge) / (4d * Bulge)), From, 4d * double.Atan(Bulge))) : None;

        public Side Reversed => new(To, From, -Bulge, IsCut);

        public ArcVertex Vertex => new(From, Bulge) { IsCut = IsCut };

        public double SignedArea => From.Cross(To) / 2d + Arc.Map(static arc => arc.SignedSegmentArea).IfNone(0d);

        public static Side Through(Complex from, Complex middle, Complex to) => new(from, to, double.Tan(((to - middle) / (middle - from)).Phase / 2d));

        public Complex At(double share) => Arc.Match(Some: arc => arc.At(share), None: () => From + Chord * share);

        public Complex Inward(double share) => Complex.ImaginaryOne * Arc.Match(Some: arc => arc.Tangent(share), None: () => Chord / Complex.Abs(Chord));

        public Side Part(double from, double to) => (from, to) is (0d, 1d) ? this : new(At(from), At(to), double.Tan((to - from) * Quarter), IsCut);

        public Option<Side> Continued(Side next) {
            double turn = (next.Chord / Chord * Complex.FromPolarCoordinates(1d, -2d * (Quarter + next.Quarter))).Phase;
            return double.Abs(turn) <= Smooth && double.Abs(Curvature - next.Curvature) * Complex.Abs(next.To - From) <= Smooth
                ? Some(new Side(From, next.To, double.Tan(Quarter + next.Quarter), IsCut)) : None;
        }

        public bool Crosses(Complex point) {
            Complex offset = point - From;
            bool beyond = Chord.Cross(offset) * Bulge < 0d && Arc.Exists(arc => Complex.Abs(point - arc.Center) < arc.Radius);
            return ((From.Imaginary > point.Imaginary) != (To.Imaginary > point.Imaginary)
                && offset.Real < offset.Imaginary * Chord.Real / Chord.Imaginary) != beyond;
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

    private readonly record struct Run((double Here, double There) Start, (double Here, double There) End);

    private Seq<Side> Edges => Vertices.Zip(Vertices.Tail.Add(Vertices[0]), static (from, to) => new Side(from.Place, to.Place, from.Bulge, from.IsCut)).Strict();

    // --- [CREATION]

    public static ArcPolygon Rectangle(double left, double foot, double right, double top) => new([new(new(left, foot)), new(new(right, foot)), new(new(right, top)), new(new(left, top))]);

    [Description("Vertices along a curve, one side between two stations through the middle of the curve between them, with sides joined that go on as one line or circle to a ten-millionth of their length. The last vertex ends the curve")]
    public static Seq<ArcVertex> Traced(Func<double, Complex> curve, Seq<double> stations) {
        Seq<Side> sides = stations.Zip(stations.Tail, (from, to) => Side.Through(curve(from), curve((from + to) / 2d), curve(to)))
            .Fold(Seq<Side>(), static (held, side) => held.Last.Bind(prior => prior.Continued(side)).Match(Some: longer => held.Init.Add(longer), None: () => held.Add(side)));
        return (sides.Map(static side => side.Vertex) + sides.Last.Map(static side => new ArcVertex(side.To)).ToSeq()).Strict();
    }

    // --- [MEASURES]

    [Description("Each side from its vertex to the next, with its arc where it is circular")]
    public Seq<(Complex From, Complex To, Option<CircularArc> Arc)> Sides => Edges.Map(static side => (side.From, side.To, side.Arc)).Strict();

    [Description("Negative for a hole")]
    public double Area => Edges.Sum(static side => side.SignedArea);

    public (Complex Low, Complex High) Bounds
        => Edges.Fold((Low: Vertices[0].Place, High: Vertices[0].Place), static (box, side) => {
            (Complex low, Complex high) = side.Arc.Map(static arc => arc.Bounds).IfNone((side.To, side.To));
            return (new(double.Min(box.Low.Real, low.Real), double.Min(box.Low.Imaginary, low.Imaginary)),
                new(double.Max(box.High.Real, high.Real), double.Max(box.High.Imaginary, high.Imaginary)));
        });

    public bool Contains(Complex point) => Edges.Fold(false, (inside, side) => inside != side.Crosses(point));

    // --- [PLACEMENT]

    public ArcPolygon Placed(Complex origin, Complex scaleRotation) => new(Vertices.Map(vertex => vertex with { Place = origin + scaleRotation * vertex.Place }).Strict());

    public ArcPolygon Reversed() => new(Edges.Rev().Map(static side => side.Reversed.Vertex).Strict());

    [Description("Sides moved outward by the distance, inward where it is negative, and extended until neighbors meet. It crosses itself where sides that face one another pass")]
    public ArcPolygon Grown(double distance) {
        Seq<Side> sides = Edges.Choose(side => side.Shifted(distance)).Strict();
        Seq<Complex> corners = (sides.Last.ToSeq() + sides.Init).Zip(sides, static (before, after) => before.Meeting(after)).Strict();
        return new(sides.Zip(corners.Zip(corners.Tail + corners.Head.ToSeq()), static (side, ends) => side.Between(ends.First, ends.Second).Vertex).Strict());
    }

    // --- [CUTS]

    [Description("What the other polygon leaves of this one, followed by the hole where it lies wholly inside")]
    public Seq<ArcPolygon> Less(ArcPolygon other, double tolerance) => Cut(other, within: false, tolerance);

    [Description("What both polygons hold")]
    public Seq<ArcPolygon> Within(ArcPolygon other, double tolerance) => Cut(other, within: true, tolerance);

    private Seq<ArcPolygon> Cut(ArcPolygon other, bool within, double tolerance) {
        (Seq<Side> own, Seq<Side> cutting) = (Edges, other.Edges);
        Seq<(double Here, double There)> met = toSeq(own.Map((side, index) => cutting.Map((edge, at) =>
                side.Crossings(edge, tolerance).Map(hit => (Here: Around(index + hit.Here, own.Count), There: Around(at + hit.There, cutting.Count)))).Flatten()).Flatten()
            .OrderBy(static hit => hit.Here)).Fold(Seq<(double Here, double There)>(), static (held, hit) =>
                held.Last.Exists(prior => hit.Here - prior.Here <= Roundoff) ? held : held.Add(hit));
        Seq<Run> kept = met.Count < 2 ? [] : met.Zip(met.Tail + met.Head.ToSeq()).Map(static pair => new Run(pair.First, pair.Second))
            .Filter(run => Kept(run.Start.Here, run.Start.Here + Euclid.Modulus(run.End.Here - run.Start.Here, own.Count))).Strict();
        Seq<Run> runs = kept.Filter(run => !kept.Exists(prior => prior.End == run.Start))
            .Map(first => new Run(first.Start, kept.Fold(first.End, (end, _) => kept.Find(next => next.Start == end).Map(static next => next.End).IfNone(end)))).Strict();
        return (met.Count < 2 ? Kept(0d, 1d) : kept.Count == met.Count, within) switch {
            (true, true) => [this],
            (true, false) => Encloses() ? [this, other.Reversed()] : [this],
            _ when !kept.IsEmpty => Joined(own, cutting, runs, within).Filter(piece => piece.Area > tolerance * tolerance).Strict(),
            (false, true) => Encloses() ? [other] : [],
            (false, false) => [],
        };

        bool Kept(double from, double to) => within == other.Contains(Beside(own, (from + to) / 2d));

        bool Encloses() => Contains(Beside(cutting, 0.5d));

        Complex Beside(Seq<Side> sides, double station) {
            double at = station % sides.Count;
            Side side = sides[(int)at];
            return side.At(at % 1d) + 4d * tolerance * side.Inward(at % 1d);
        }

        static double Around(double station, int count) => (double.Abs(station - double.Round(station)) <= Roundoff ? double.Round(station) : station) % count;
    }

    private static Seq<ArcPolygon> Joined(Seq<Side> own, Seq<Side> cutting, Seq<Run> runs, bool forward) {
        Seq<int> next = runs.Map(run => toSeq(Range(0, runs.Count)).MinBy(index =>
            Euclid.Modulus((forward ? 1d : -1d) * (runs[index].Start.There - run.End.There), cutting.Count))).Strict();
        return toSeq(Range(0, runs.Count))
            .Map(first => first.Cons(toSeq(LanguageExt.List.unfold(next[first], at => at == first ? None : Some((at, next[at]))).Take(runs.Count))).Strict())
            .Filter(static cycle => cycle.ForAll(at => at >= cycle[0]))
            .Map(cycle => new ArcPolygon(cycle.Bind(at => Path(own, runs[at].Start.Here, runs[at].End.Here)
                + Followed(runs[at].End.There, runs[next[at]].Start.There).Map(static side => side with { IsCut = true })).Map(static side => side.Vertex).Strict()));

        Seq<Side> Followed(double from, double to) => forward ? Path(cutting, from, to) : Path(cutting, to, from).Rev().Map(static side => side.Reversed).Strict();
    }

    private static Seq<Side> Path(Seq<Side> sides, double from, double to) {
        double end = from + Euclid.Modulus(to - from, sides.Count);
        return toSeq(Range((int)from, (int)double.Ceiling(end) - (int)from)).Map(index =>
                (Side: sides[index % sides.Count], From: double.Max(from, index) - index, To: double.Min(end, index + 1d) - index))
            .Filter(static part => part.To - part.From > Roundoff).Map(static part => part.Side.Part(part.From, part.To)).Strict();
    }
}
