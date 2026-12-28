using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using SuperLinq;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct UnitCorner(Complex Place, double Bulge = 0d) {
    public bool Sawn { get; init; }

    public static UnitCorner Of(CircularArc arc) => new(arc.Start, double.Tan(arc.Sweep / 4d));
}

public sealed record UnitOutline(Seq<UnitCorner> Corners) {
    private const double Station = 1e-9;

    private sealed record Side(Complex From, Complex To, double Bulge, bool Sawn) {
        private Complex Chord => To - From;

        public Option<CircularArc> Arc => double.Abs(Bulge) > 1e-12
            ? Some(new CircularArc((From + To) / 2d + Complex.ImaginaryOne * Chord * ((1d - Bulge * Bulge) / (4d * Bulge)), From, 4d * double.Atan(Bulge))) : None;

        public Side Reversed => new(To, From, -Bulge, Sawn);

        public UnitCorner Corner => new(From, Bulge) { Sawn = Sawn };

        public double SignedArea => (Complex.Conjugate(From) * To).Imaginary / 2d + Arc.Map(static arc => arc.SignedSegmentArea).IfNone(0d);

        public Complex At(double share) => Arc.Match(Some: arc => arc.At(share), None: () => From + Chord * share);

        public Complex Inward(double share) => Complex.ImaginaryOne * Arc.Match(Some: arc => arc.Tangent(share), None: () => Chord / Complex.Abs(Chord));

        public Side Part(double from, double to) => (from, to) is (0d, 1d) ? this : this with { From = At(from), To = At(to), Bulge = double.Tan((to - from) * double.Atan(Bulge)) };

        public bool Crosses(Complex point) {
            Complex offset = point - From;
            bool beyond = Bulge is not 0d && (Complex.Conjugate(Chord) * offset).Imaginary * Bulge < 0d && Arc.Exists(arc => Complex.Abs(point - arc.Center) < arc.Radius);
            return ((From.Imaginary > point.Imaginary) != (To.Imaginary > point.Imaginary)
                && offset.Real < offset.Imaginary * Chord.Real / Chord.Imaginary) != beyond;
        }

        public Seq<(double Here, double There)> Crossings(Side other, double tolerance) {
            (Complex chord, Complex across) = (Chord, other.Chord);
            return Arc.Match(
                Some: first => other.Arc.Match<Seq<(double Here, double There)>>(
                    Some: second => first.Crossings(second, tolerance).Map(static hit => (hit.First, hit.Second)),
                    None: () => Along(first, other.From, across).Map(static hit => (hit.Arc, hit.Line))),
                None: () => other.Arc.Match<Seq<(double Here, double There)>>(
                    Some: second => Along(second, From, chord).Map(static hit => (hit.Line, hit.Arc)),
                    None: Straight));

            Seq<(double Arc, double Line)> Along(CircularArc arc, Complex from, Complex direction) {
                double reach = Complex.Abs(direction);
                return arc.Circle.Crossings(from, direction, tolerance).Choose(at =>
                    from station in arc.Parameter(at, tolerance)
                    let along = (Complex.Conjugate(direction) * (at - from)).Real / (reach * reach)
                    where along * reach >= -tolerance && (along - 1d) * reach <= tolerance
                    select (station, double.Clamp(along, 0d, 1d)));
            }

            Seq<(double Here, double There)> Straight() {
                double turn = (Complex.Conjugate(chord) * across).Imaginary;
                (double first, double second) = (Complex.Abs(chord), Complex.Abs(across));
                Complex apart = other.From - From;
                (double at, double on) = ((Complex.Conjugate(apart) * across).Imaginary / turn, (Complex.Conjugate(apart) * chord).Imaginary / turn);
                return double.Abs(turn) > 1e-12 * first * second && at * first >= -tolerance && (at - 1d) * first <= tolerance && on * second >= -tolerance && (on - 1d) * second <= tolerance
                    ? [(double.Clamp(at, 0d, 1d), double.Clamp(on, 0d, 1d))] : [];
            }
        }
    }

    private readonly record struct Run((double Here, double There) Start, (double Here, double There) End);

    private Seq<Side> Sides => Corners.Zip(Corners.Tail.Add(Corners[0]), static (from, to) => new Side(from.Place, to.Place, from.Bulge, from.Sawn)).Strict();

    public static UnitOutline Rectangle(double left, double foot, double right, double top) => new([new(new(left, foot)), new(new(right, foot)), new(new(right, top)), new(new(left, top))]);

    public double Area => Sides.Sum(static side => side.SignedArea);

    public (Complex Low, Complex High) Bounds
        => Sides.Fold((Low: Corners[0].Place, High: Corners[0].Place), static (box, side) => {
            (Complex low, Complex high) = side.Arc.Map(static arc => arc.Bounds).IfNone((side.To, side.To));
            return (new(double.Min(box.Low.Real, low.Real), double.Min(box.Low.Imaginary, low.Imaginary)),
                new(double.Max(box.High.Real, high.Real), double.Max(box.High.Imaginary, high.Imaginary)));
        });

    public bool Contains(Complex point) => Sides.Fold(false, (inside, side) => inside != side.Crosses(point));

    public UnitOutline Placed(Complex origin, Complex scaleRotation) => new(Corners.Map(corner => corner with { Place = origin + scaleRotation * corner.Place }).Strict());

    // --- [CUTS]

    public Seq<UnitOutline> Less(UnitOutline opening, double tolerance) {
        (Seq<Side> own, Seq<Side> saw) = (Sides, opening.Sides);
        Seq<(double Here, double There)> met = toSeq(own.Map((side, index) => saw.Map((other, at) =>
                side.Crossings(other, tolerance).Map(hit => (Here: Around(index + hit.Here, own.Count), There: Around(at + hit.There, saw.Count)))).Flatten()).Flatten()
            .OrderBy(static hit => hit.Here)).Fold(Seq<(double Here, double There)>(), static (held, hit) =>
                held.Last.Exists(prior => hit.Here - prior.Here <= Station) ? held : held.Add(hit));
        Seq<Run> kept = met.Zip(met.Tail + met.Head.ToSeq()).Map(static pair => new Run(pair.First, pair.Second)).Filter(run => Outside(run.Start.Here, run.End.Here)).Strict();
        Seq<Run> runs = kept.Filter(run => !kept.Exists(prior => prior.End == run.Start))
            .Map(first => new Run(first.Start, kept.Fold(first.End, (end, _) => kept.Find(next => next.Start == end).Map(static next => next.End).IfNone(end)))).Strict();
        return met.Count < 2
            ? Outside(0d, 1d) ? [this] : []
            : kept.Count == met.Count ? [this] : Joined(own, saw, runs).Filter(piece => piece.Area > tolerance * tolerance).Strict();

        bool Outside(double from, double to) {
            double middle = (from + Euclid.Modulus(to - from, own.Count) / 2d) % own.Count;
            Side side = own[(int)middle];
            return !opening.Contains(side.At(middle % 1d) + 4d * tolerance * side.Inward(middle % 1d));
        }

        static double Around(double station, int count) => (double.Abs(station - double.Round(station)) <= Station ? double.Round(station) : station) % count;
    }

    private static Seq<UnitOutline> Joined(Seq<Side> own, Seq<Side> saw, Seq<Run> runs) {
        Seq<int> next = runs.Map(run => toSeq(Range(0, runs.Count)).MinBy(index => Euclid.Modulus(run.End.There - runs[index].Start.There, saw.Count))).Strict();
        return toSeq(Range(0, runs.Count))
            .Map(first => first.Cons(toSeq(SuperEnumerable.Generate(next[first], at => next[at]).TakeWhile(at => at != first).Take(runs.Count))).Strict())
            .Filter(static cycle => cycle.ForAll(at => at >= cycle[0]))
            .Map(cycle => new UnitOutline(cycle.Bind(at => Path(own, runs[at].Start.Here, runs[at].End.Here)
                + Path(saw, runs[next[at]].Start.There, runs[at].End.There).Rev().Map(static side => side.Reversed with { Sawn = true }))
                .Map(static side => side.Corner).Strict()));
    }

    private static Seq<Side> Path(Seq<Side> sides, double from, double to) {
        double end = from + Euclid.Modulus(to - from, sides.Count);
        return toSeq(Range((int)from, (int)double.Ceiling(end) - (int)from)).Map(index =>
                (Side: sides[index % sides.Count], From: double.Max(from, index) - index, To: double.Min(end, index + 1d) - index))
            .Filter(static part => part.To - part.From > Station).Map(static part => part.Side.Part(part.From, part.To)).Strict();
    }
}
