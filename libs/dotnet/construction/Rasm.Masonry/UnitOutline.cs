using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using SuperLinq;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct UnitCorner(Complex Place, double Bulge = 0d) {
    public bool Sawn { get; init; }
}

public sealed record UnitOutline(Seq<UnitCorner> Corners) {
    private const double Station = 1e-9;

    private sealed record Side(Complex From, Complex To, double Bulge, bool Sawn = false) {
        private Complex Chord => To - From;

        private double Quarter => double.Atan(Bulge);

        private double Curvature => 4d * Bulge / (Complex.Abs(Chord) * (1d + Bulge * Bulge));

        public Option<CircularArc> Arc { get; } = double.Abs(Bulge) > 1e-12
            ? Some(new CircularArc((From + To) / 2d + Complex.ImaginaryOne * (To - From) * ((1d - Bulge * Bulge) / (4d * Bulge)), From, 4d * double.Atan(Bulge))) : None;

        public Side Reversed => new(To, From, -Bulge, Sawn);

        public UnitCorner Corner => new(From, Bulge) { Sawn = Sawn };

        public double SignedArea => (Complex.Conjugate(From) * To).Imaginary / 2d + Arc.Map(static arc => arc.SignedSegmentArea).IfNone(0d);

        public static Side Through(Complex from, Complex middle, Complex to) => new(from, to, double.Tan(((to - middle) / (middle - from)).Phase / 2d));

        public Complex At(double share) => Arc.Match(Some: arc => arc.At(share), None: () => From + Chord * share);

        public Complex Inward(double share) => Complex.ImaginaryOne * Arc.Match(Some: arc => arc.Tangent(share), None: () => Chord / Complex.Abs(Chord));

        public Side Part(double from, double to) => (from, to) is (0d, 1d) ? this : new(At(from), At(to), double.Tan((to - from) * Quarter), Sawn);

        public Option<Side> Continued(Side next) {
            double turn = (next.Chord / Chord * Complex.FromPolarCoordinates(1d, -2d * (Quarter + next.Quarter))).Phase;
            return double.Abs(turn) <= 1e-7 && double.Abs(Curvature - next.Curvature) * Complex.Abs(next.To - From) <= 1e-7
                ? Some(new Side(From, next.To, double.Tan(Quarter + next.Quarter), Sawn)) : None;
        }

        public bool Crosses(Complex point) {
            Complex offset = point - From;
            bool beyond = (Complex.Conjugate(Chord) * offset).Imaginary * Bulge < 0d && Arc.Exists(arc => Complex.Abs(point - arc.Center) < arc.Radius);
            return ((From.Imaginary > point.Imaginary) != (To.Imaginary > point.Imaginary)
                && offset.Real < offset.Imaginary * Chord.Real / Chord.Imaginary) != beyond;
        }

        // --- [CROSSINGS]

        private Seq<Complex> Meets(Side other, double tolerance) {
            return Arc.Match(
                Some: arc => other.Arc.Match(Some: next => arc.Circle.Crossings(next.Circle, tolerance), None: () => arc.Circle.Crossings(other.From, other.Chord, tolerance)),
                None: () => other.Arc.Match(Some: next => next.Circle.Crossings(From, Chord, tolerance), None: Straight));

            Seq<Complex> Straight() {
                double turn = (Complex.Conjugate(Chord) * other.Chord).Imaginary;
                return double.Abs(turn) > 1e-12 * Complex.Abs(Chord) * Complex.Abs(other.Chord)
                    ? [From + Chord * ((Complex.Conjugate(other.From - From) * other.Chord).Imaginary / turn)] : [];
            }
        }

        private Option<double> Share(Complex at, double tolerance) {
            double reach = Complex.Abs(Chord);
            double along = (Complex.Conjugate(Chord) * (at - From)).Real / reach;
            return Arc.Match(Some: arc => arc.Parameter(at, tolerance),
                None: () => along >= -tolerance && along <= reach + tolerance ? Some(double.Clamp(along / reach, 0d, 1d)) : None);
        }

        public Seq<(double Here, double There)> Crossings(Side other, double tolerance)
            => Meets(other, tolerance).Choose(at =>
                from here in Share(at, tolerance)
                from there in other.Share(at, tolerance)
                select (Here: here, There: there)).Strict();

        // --- [OFFSETS]

        public Option<Side> Shifted(double distance)
            => Arc.Exists(arc => arc.Radius + double.Sign(arc.Sweep) * distance <= Station) ? None
                : Some(new Side(From - distance * Inward(0d), To - distance * Inward(1d), Bulge, Sawn));

        public Complex Meeting(Side next) {
            Complex between = (To + next.From) / 2d;
            return Complex.Abs(To - next.From) <= Station ? between
                : Meets(next, Station).Fold(Option<Complex>.None, (held, at) => held.Filter(nearest => Complex.Abs(nearest - between) <= Complex.Abs(at - between)) || Some(at)).IfNone(between);
        }

        public Side Between(Complex from, Complex to)
            => new(from, to, Arc.Map(arc => double.Tan((arc.Sweep + double.Ieee754Remainder(((to - arc.Center) / (from - arc.Center)).Phase - arc.Sweep, double.Tau)) / 4d)).IfNone(0d), Sawn);
    }

    private readonly record struct Run((double Here, double There) Start, (double Here, double There) End);

    private Seq<Side> Sides => Corners.Zip(Corners.Tail.Add(Corners[0]), static (from, to) => new Side(from.Place, to.Place, from.Bulge, from.Sawn)).Strict();

    public static UnitOutline Rectangle(double left, double foot, double right, double top) => new([new(new(left, foot)), new(new(right, foot)), new(new(right, top)), new(new(left, top))]);

    internal static Seq<UnitCorner> Traced(Func<double, Complex> curve, Seq<double> stations) {
        Seq<Side> sides = stations.Zip(stations.Tail, (from, to) => Side.Through(curve(from), curve((from + to) / 2d), curve(to)))
            .Fold(Seq<Side>(), static (held, side) => held.Last.Bind(prior => prior.Continued(side)).Match(Some: longer => held.Init.Add(longer), None: () => held.Add(side)));
        return (sides.Map(static side => side.Corner) + sides.Last.Map(static side => new UnitCorner(side.To)).ToSeq()).Strict();
    }

    public double Area => Sides.Sum(static side => side.SignedArea);

    public (Complex Low, Complex High) Bounds
        => Sides.Fold((Low: Corners[0].Place, High: Corners[0].Place), static (box, side) => {
            (Complex low, Complex high) = side.Arc.Map(static arc => arc.Bounds).IfNone((side.To, side.To));
            return (new(double.Min(box.Low.Real, low.Real), double.Min(box.Low.Imaginary, low.Imaginary)),
                new(double.Max(box.High.Real, high.Real), double.Max(box.High.Imaginary, high.Imaginary)));
        });

    public bool Contains(Complex point) => Sides.Fold(false, (inside, side) => inside != side.Crosses(point));

    public UnitOutline Placed(Complex origin, Complex scaleRotation) => new(Corners.Map(corner => corner with { Place = origin + scaleRotation * corner.Place }).Strict());

    // --- [OFFSETS]

    public UnitOutline Grown(double distance) {
        Seq<Side> sides = Sides.Choose(side => side.Shifted(distance)).Strict();
        Seq<Complex> corners = (sides.Last.ToSeq() + sides.Init).Zip(sides, static (before, after) => before.Meeting(after)).Strict();
        return new(sides.Zip(corners.Zip(corners.Tail + corners.Head.ToSeq()), static (side, ends) => side.Between(ends.First, ends.Second).Corner).Strict());
    }

    // --- [CUTS]

    public Seq<UnitOutline> Less(UnitOutline opening, double tolerance) => Cut(opening, within: false, tolerance);

    public Seq<UnitOutline> Within(UnitOutline region, double tolerance) => Cut(region, within: true, tolerance);

    private Seq<UnitOutline> Cut(UnitOutline other, bool within, double tolerance) {
        (Seq<Side> own, Seq<Side> saw) = (Sides, other.Sides);
        Seq<(double Here, double There)> met = toSeq(own.Map((side, index) => saw.Map((edge, at) =>
                side.Crossings(edge, tolerance).Map(hit => (Here: Around(index + hit.Here, own.Count), There: Around(at + hit.There, saw.Count)))).Flatten()).Flatten()
            .OrderBy(static hit => hit.Here)).Fold(Seq<(double Here, double There)>(), static (held, hit) =>
                held.Last.Exists(prior => hit.Here - prior.Here <= Station) ? held : held.Add(hit));
        Seq<Run> kept = met.Zip(met.Tail + met.Head.ToSeq()).Map(static pair => new Run(pair.First, pair.Second)).Filter(run => Kept(run.Start.Here, run.End.Here)).Strict();
        Seq<Run> runs = kept.Filter(run => !kept.Exists(prior => prior.End == run.Start))
            .Map(first => new Run(first.Start, kept.Fold(first.End, (end, _) => kept.Find(next => next.Start == end).Map(static next => next.End).IfNone(end)))).Strict();
        return met.Count < 2
            ? Kept(0d, 1d) ? [this] : within && Contains(other.Corners[0].Place) ? [other] : []
            : kept.Count == met.Count ? [this] : Joined(own, saw, runs, within).Filter(piece => piece.Area > tolerance * tolerance).Strict();

        bool Kept(double from, double to) {
            double middle = (from + Euclid.Modulus(to - from, own.Count) / 2d) % own.Count;
            Side side = own[(int)middle];
            return within == other.Contains(side.At(middle % 1d) + 4d * tolerance * side.Inward(middle % 1d));
        }

        static double Around(double station, int count) => (double.Abs(station - double.Round(station)) <= Station ? double.Round(station) : station) % count;
    }

    private static Seq<UnitOutline> Joined(Seq<Side> own, Seq<Side> saw, Seq<Run> runs, bool forward) {
        Seq<int> next = runs.Map(run => toSeq(Range(0, runs.Count)).MinBy(index =>
            Euclid.Modulus((forward ? 1d : -1d) * (runs[index].Start.There - run.End.There), saw.Count))).Strict();
        return toSeq(Range(0, runs.Count))
            .Map(first => first.Cons(toSeq(SuperEnumerable.Generate(next[first], at => next[at]).TakeWhile(at => at != first).Take(runs.Count))).Strict())
            .Filter(static cycle => cycle.ForAll(at => at >= cycle[0]))
            .Map(cycle => new UnitOutline(cycle.Bind(at => Path(own, runs[at].Start.Here, runs[at].End.Here)
                + Sawn(runs[at].End.There, runs[next[at]].Start.There).Map(static side => side with { Sawn = true })).Map(static side => side.Corner).Strict()));

        Seq<Side> Sawn(double from, double to) => forward ? Path(saw, from, to) : Path(saw, to, from).Rev().Map(static side => side.Reversed).Strict();
    }

    private static Seq<Side> Path(Seq<Side> sides, double from, double to) {
        double end = from + Euclid.Modulus(to - from, sides.Count);
        return toSeq(Range((int)from, (int)double.Ceiling(end) - (int)from)).Map(index =>
                (Side: sides[index % sides.Count], From: double.Max(from, index) - index, To: double.Min(end, index + 1d) - index))
            .Filter(static part => part.To - part.From > Station).Map(static part => part.Side.Part(part.From, part.To)).Strict();
    }
}
