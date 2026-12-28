using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry.Bonds;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Brickwork(Bond Bond, (double Length, double Height) Brick) {
    private readonly record struct Reach(double Low, double High) {
        public static Reach Endless { get; } = new(double.NegativeInfinity, double.PositiveInfinity);

        public double Length => High - Low;

        public Reach Within(Reach other) => new(double.Max(Low, other.Low), double.Min(High, other.High));

        public bool Meets(Reach other) => Low < other.High && other.Low < High;
    }

    private readonly record struct Box(Reach Along, Reach Up, Reach Through) {
        public Reach On(CourseAxis axis) => axis switch {
            CourseAxis.Up => Up,
            CourseAxis.Along => Along,
            CourseAxis.Through => Through,
        };

        public Box With(CourseAxis axis, Reach reach) => axis switch {
            CourseAxis.Up => this with { Up = reach },
            CourseAxis.Along => this with { Along = reach },
            CourseAxis.Through => this with { Through = reach },
        };
    }

    private readonly record struct Row(DivisionUnit Unit, Reach Reach, int Place);

    public HashMap<string, JointWidth> Joints { get; init; } = Bond.Joints;

    public Complex Datum { get; init; }

    public Option<double> Left { get; init; }

    public Option<double> Right { get; init; }

    public Option<double> Foot { get; init; }

    public Option<double> Head { get; init; }

    public double Thickness { get; init; }

    public uint Work { get; init; }

    public (double Length, double Height) Pitch => (Brick.Length + Gap(CourseAxis.Along), Brick.Height + Gap(CourseAxis.Up));

    private Option<string> Joint(CourseAxis axis) => Bond.Wall.Nested.Find(division => division.Axis == axis).Bind(static division => division.Joint);

    private double Gap(Option<string> joint) => joint.Bind(Joints.Find).Map(static held => held.Width).IfNone(0d);

    private double Gap(CourseAxis axis) => Gap(Joint(axis));

    // --- [JOINTS]

    public Brickwork Fitted()
        => this with { Joints = Joints.AddOrUpdateRange(Fit(CourseAxis.Along, Brick.Length, Left, Right).ToSeq() + Fit(CourseAxis.Up, Brick.Height, Foot, Head).ToSeq()) };

    private Option<(string, JointWidth)> Fit(CourseAxis axis, double clay, Option<double> low, Option<double> high)
        => from name in Joint(axis)
           from joint in Joints.Find(name)
           from start in low
           from end in high
           let pitch = clay + joint.Width
           from step in Some(Bond.Wall.Nested.Filter(division => division.Axis == axis).Bind(static division => division.Units)
               .Map(unit => unit.Span.Over(Pitch) / pitch).Filter(static share => share > 0d).Min(double.PositiveInfinity)).Filter(double.IsFinite)
           let pitches = step * double.Round((end - start + joint.Width) / (step * pitch))
           let width = (end - start - pitches * clay) / (pitches - 1d)
           where width >= joint.Least && width <= joint.Most
           select (name, joint with { Width = width });

    // --- [LAYING]

    public Seq<MasonryUnit> Over(ArcPolygon region, double tolerance) {
        Bounds extent = region.Bounds;
        Box sought = new(new(extent.Min.X - Datum.Real, extent.Max.X - Datum.Real), new(extent.Min.Y - Datum.Imaginary, extent.Max.Y - Datum.Imaginary), new(0d, double.Max(Thickness, tolerance)));
        Box wall = new(Ends(Left, Right, Datum.Real, Gap(CourseAxis.Along) / 2d), Ends(Foot, Head, Datum.Imaginary, Gap(CourseAxis.Up) / 2d),
            Thickness > 0d ? new Reach(0d, Thickness) : Reach.Endless with { Low = 0d });
        return Laid(Bond.Wall, 0, wall, default, new(0, 0)).Bind(unit => unit.Within(region, tolerance)).Strict();

        Seq<MasonryUnit> Laid(Division division, int course, Box box, Box gaps, UnitAddress address)
            => Rows(division, course, box.On(division.Axis), sought.On(division.Axis)).Bind(row => {
                Box own = box.With(division.Axis, row.Reach);
                Box around = gaps.With(division.Axis, new(0d, Gap(division.Joint)));
                UnitAddress at = division.Axis switch {
                    CourseAxis.Up => address with { Course = row.Place },
                    CourseAxis.Along => address with { Place = row.Place },
                    CourseAxis.Through => address with { Layer = row.Place },
                };
                return row.Unit.Inside.Match(Some: inside => Laid(inside, row.Place, own, around, at), None: () => Clay(row.Unit, own, around, at).ToSeq());
            });

        Option<MasonryUnit> Clay(DivisionUnit unit, Box box, Box gaps, UnitAddress address) {
            Reach along = new(box.Along.Low + gaps.Along.High / 2d, box.Along.High - gaps.Along.High / 2d);
            Reach up = new(box.Up.Low + gaps.Up.High / 2d, box.Up.High - gaps.Up.High / 2d);
            return along.Length > tolerance && up.Length > tolerance
                ? Some(MasonryUnit.Of(unit.Kind, address, ArcPolygon.Rectangle(along.Low + Datum.Real, up.Low + Datum.Imaginary, along.High + Datum.Real, up.High + Datum.Imaginary),
                    (unit.Quarters % 4) switch { 1 => Complex.ImaginaryOne, 2 => -Complex.One, 3 => -Complex.ImaginaryOne, _ => Complex.One }) with { Work = Work })
                : None;
        }
    }

    private static Reach Ends(Option<double> low, Option<double> high, double datum, double beyond)
        => new(low.Map(at => at - datum - beyond).IfNone(double.NegativeInfinity), high.Map(at => at - datum + beyond).IfNone(double.PositiveInfinity));

    private Seq<Row> Rows(Division division, int course, Reach wall, Reach sought) {
        (double Length, double Height) pitch = Pitch;
        (Seq<(DivisionUnit Unit, Reach Reach)> first, double opening) = Set(Laying.First, double.IsFinite(wall.Low));
        (Seq<(DivisionUnit Unit, Reach Reach)> last, double closing) = Set(Laying.Last, double.IsFinite(wall.High));
        (Seq<(DivisionUnit Unit, Reach Reach)> again, double length) = Set(Laying.Repeated, held: true);
        Reach open = new(wall.Low + opening, wall.High - closing);
        Reach needed = open.Within(sought);
        double shift = division.Shift.Over(pitch) + course * division.Advance.Over(pitch);
        double from = double.IsFinite(wall.Low) ? open.Low + (first.IsEmpty ? shift : 0d) : shift;
        (int start, int end) = length > 0d && needed.Length > 0d
            ? ((int)double.Floor((needed.Low - from) / length), (int)double.Floor((needed.High - from) / length)) : (0, -1);
        return (Shifted(first, wall.Low, 0, wall)
            + toSeq(Range(start, end - start + 1)).Bind(turn => Shifted(again, from + turn * length, first.Count + turn * again.Count, open))
            + Shifted(last, open.High, -last.Count, wall)).Filter(row => row.Reach.Length > 0d && row.Reach.Meets(sought)).Strict();

        (Seq<(DivisionUnit Unit, Reach Reach)> Units, double Length) Set(Laying laid, bool held)
            => division.Units.Filter(unit => held && unit.Laid == laid).Bind(static unit => toSeq(Enumerable.Repeat(unit, unit.Count)))
                .Fold((Units: Seq<(DivisionUnit Unit, Reach Reach)>(), Length: 0d), (row, unit) => {
                    double end = row.Length + unit.Span.Over(pitch);
                    return (row.Units.Add((unit, new Reach(row.Length, end))), end);
                });

        static Seq<Row> Shifted(Seq<(DivisionUnit Unit, Reach Reach)> units, double by, int place, Reach limits)
            => units.Map((row, index) => new Row(row.Unit, new Reach(row.Reach.Low + by, row.Reach.High + by).Within(limits), place + index));
    }
}
