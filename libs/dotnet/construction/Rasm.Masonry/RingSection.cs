using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A ring of stones on an arch, its lengths as shares of the clear span. Stations run along the soffit, 0 at the left foot, 1 at the crown and 2 at the right foot")]
public sealed class RingSection {
    [Description("An order in its place: its layer through the wall, the headers of its layer laid before it, the thickness its lengths are counted in, and how far each of its own headers runs from the soffit")]
    private sealed record Course(ArchOrder Order, int Layer, int Before, double Module, Seq<(RingDistance Low, RingDistance High)> Headers);

    internal const double Drawn = 1e-5;
    private const double Sliver = 0.02;

    private readonly RingLines _lines;
    private readonly Seq<Course> _courses;
    private readonly int _first;
    private readonly int _steps;
    private readonly int _outer;
    private readonly bool _stepped;
    private readonly double _floor;
    private readonly RingDistance _back;
    private readonly (RingDistance Low, RingDistance High) _bearing;
    private readonly Lazy<Seq<(double At, Joint Joint)>> _sections;
    private readonly Lazy<Seq<MasonryUnit>> _stones;
    private readonly Lazy<Seq<(double Share, double Station)>> _levels;
    private readonly Lazy<Seq<Complex>> _roof;
    private readonly ICache<double, Seq<MasonryUnit>> _laid = new ConcurrentLruBuilder<double, Seq<MasonryUnit>>().WithCapacity(3).WithAtomicGetOrAdd().Build();

    public ArchShape Shape { get; }

    public ArchRing Ring { get; }

    [Description("Where neighbors end the ring over a pier")]
    public RingEnds Ends { get; }

    private ArchProfile Profile { get; }

    [Description("The point every joint of a flat arch runs to")]
    public Option<Complex> Aim { get; }

    [Description("The stone over the middle of the span, where the count is odd")]
    public Option<int> Middle { get; }

    public double KeystoneLimit { get; }

    public Seq<double> Beds { get; }

    [Description("Where each stone begins and ends, a joint apart")]
    public Seq<(double From, double To)> Spans { get; }

    private RingSection(ArchShape shape, ArchRing ring, RingEnds ends, double floor) {
        (Shape, Profile, Aim, Ends, _floor) = (shape, shape.Profile, shape.Type.Aim(ring.Slope), ends, shape.Profile.Line.Floor(floor));
        _lines = new(shape, ring);
        int count = ring.Count;
        double gap = ring.Joint / 2d;
        Seq<double> passed = toSeq(Range(0, count + 1)).Map(bed => Station(bed <= count / 2, 2d * int.Min(bed, count - bed) / ring.Widths)).Strict();
        Beds = passed.Map(_lines.Reached).Strict();
        Spans = passed.Zip(passed.Tail).Map((pair, stone) => (From: _lines.Joint(pair.First, stone is 0 ? 0d : gap),
            To: _lines.Joint(pair.Second, stone == count - 1 ? 0d : -gap))).Strict();
        Middle = int.IsOddInteger(count) ? Some(count / 2) : None;
        _steps = ring.Keystone ? int.Min(ring.KeySteps, count / 2 - 1) : 0;
        KeystoneLimit = Middle.Map(stone => toSeq(Range(0, _steps + 1)).Map(away =>
            ring.Crown + (Profile.ThickestBetween(Spans[stone - away].From, Spans[stone + away].To) - ring.Crown) / (1d - away / (_steps + 1d))).Min(double.PositiveInfinity)).IfNone(double.PositiveInfinity);
        Ring = ring.Keystone && ring.Crown + ring.KeyProjection > KeystoneLimit
            ? ring with { Projection = double.Max(0d, KeystoneLimit / ring.Crown - 1d) }
            : ring;
        _courses = Stacked(ring);
        _back = new(ring.Crown, ring.Foot);
        Seq<(Course Course, int Index)> bearing = _courses.Map(static (course, index) => (Course: course, Index: index)).Filter(static row => row.Course.Order.Bears).Strict();
        _first = bearing[0].Index;
        _outer = toSeq(Range(0, _courses.Count)).Filter(index => _courses[index].Layer == _courses[_first].Layer).Last.IfNone(_first);
        _stepped = ring.CourseHeight > 0d && _courses[_outer].Order is { Strip: false, Open: false, Rough: false };
        _bearing = (bearing[0].Course.Headers[0].Low, bearing.Map(static row => row.Course.Headers[^1].High).Reduce(static (high, next) => next.Crown > high.Crown ? next : high));

        _sections = new(() => toSeq((ProfileLine.Sampling(0d, 2d, Profile.Bedding) + Beds).Distinct().Order()).Map(at => (At: at, Joint: Across(at))).Strict());
        _stones = new(() => Spans.Map((_, stone) => Stone(stone)).Strict());
        _levels = new(() => _lines.Levels(Ring.Widths));
        _roof = new(() => _stepped ? ArcPolygon.Flattened(Rim(Drawn), Drawn).Rev().Strict() : RoofParts.Bind(part => Extrados(part.From, part.To, part.Raised)).Strict());
    }

    private static Seq<Course> Stacked(ArchRing ring) {
        Seq<(ArchOrder Order, int Layer)> rows = ring.Orders.Tail.Fold(Seq((Order: ring.Orders[0], Layer: 0)), static (held, order)
            => held.Add((order, held[^1].Layer + (held[^1].Order.Depth.Exists(depth => -order.Kind.Projection >= depth) ? 1 : 0)))).Strict();
        (int Headers, double Share)[] layers = [.. rows.GroupBy(static row => row.Layer).Select(Summed)];
        (double crown, double foot) = (Header(ring.Crown), Header(ring.Foot));
        return rows.Map((row, index) => {
            Seq<ArchOrder> before = rows.Take(index).Filter(other => other.Layer == row.Layer).Map(static other => other.Order).Strict();
            (int joints, double thick) = (before.Sum(static order => order.Headers), before.Sum(static order => order.Headers * order.Thickness));
            return new Course(row.Order, row.Layer, joints, crown, toSeq(Range(0, row.Order.Headers)).Map(header => (
                Low: Reaching(thick + header * row.Order.Thickness, joints + header),
                High: Reaching(thick + (header + 1) * row.Order.Thickness, joints + header))).Strict());
        }).Strict();

        double Header(double thickness) => layers.Min(layer => (thickness - (layer.Headers - 1) * ring.Joint) / layer.Share);

        static (int Headers, double Share) Summed(IEnumerable<(ArchOrder Order, int Layer)> layer)
            => layer.Aggregate((Headers: 0, Share: 0d), static (sum, row) => (sum.Headers + row.Order.Headers, sum.Share + row.Order.Headers * row.Order.Thickness));

        RingDistance Reaching(double headers, int joints) => new(Within(headers * crown + joints * ring.Joint, ring.Crown), Within(headers * foot + joints * ring.Joint, ring.Foot));

        static double Within(double reach, double back) => double.Abs(reach - back) <= ArchProfile.Tolerance ? back : reach;
    }

    [Description("A ring that can be laid on the arch, or the first limit it passes: its thickness, then its stones and keystone, then its abutments, courses and joints. Lengths are shares of the clear span, and courses of the wall are counted from the floor")]
    public static Fin<RingSection> Of(ArchShape shape, ArchRing ring, double tolerance = ArchProfile.Tolerance, Option<RingEnds> ends = default, double floor = 0d) {
        bool flat = shape.Type.HasSkewback;
        return ring switch {
            _ when !double.IsFinite(shape.Slope) => Fault.Of(MasonryReason.SlopeMissing, shape.Slope),
            _ when !(ring.Crown > tolerance) => Fault.Of(MasonryReason.RingClosed, ring.Crown),
            { Taper: not >= 0.25 } => Fault.Of(MasonryReason.FootBreaks, ring.Foot),
            _ when !(double.Max(ring.Crown, ring.Foot) <= shape.Profile.Thickest * (1d + ArchProfile.Tolerance) && double.IsFinite(ring.Foot))
                => Fault.Of(MasonryReason.HollowPassed, (ring.Crown, ring.Foot)),
            _ when flat && ring.Crown <= double.Abs(shape.Rise) => Fault.Of(MasonryReason.CamberExposed, ring.Crown),
            { Keystone: true, Count: < 3 } => Fault.Of(MasonryReason.KeystoneAlone, ring.Count),
            { Count: < 1 } => Fault.Of(MasonryReason.NoStone, ring.Count),
            { Count: > ArchRing.MaximumStones } => Fault.Of(MasonryReason.StonesThin, ring.Count),
            { Keystone: true, KeyWidth: not >= 0.5 } => Fault.Of(MasonryReason.KeystoneNarrow, ring.KeyWidth),
            { Keystone: true, KeyWidth: > 2d } => Fault.Of(MasonryReason.KeystoneWide, ring.KeyWidth),
            { Keystone: true, Projection: not >= 0d } => Fault.Of(MasonryReason.KeystoneSunk, ring.KeyProjection),
            { Keystone: true, Projection: double.PositiveInfinity } => Fault.Of(MasonryReason.HollowPassed, ring.KeyProjection),
            { Keystone: true, Drop: not (>= 0d and <= 1d) } => Fault.Of(MasonryReason.KeystoneHangs, ring.KeyDrop),
            { Keystone: true, KeyProud: not (>= 0d and < double.PositiveInfinity) } => Fault.Of(MasonryReason.BrickUnmeasured, ring.KeyProud),
            _ when flat && !(ring.Slope > 0d) => Fault.Of(MasonryReason.AbutmentFlat, ring.Slope),
            _ when flat && ring.Slope >= double.Pi / 2d => Fault.Of(MasonryReason.AbutmentSteep, ring.Slope),
            { Level: not (>= 0d and < 1d) } => Fault.Of(MasonryReason.CoursesLevel, ring.Level),
            _ when !ring.Orders.Exists(static order => order.Bears) => Fault.Of(MasonryReason.NothingBears, ring.Orders.Count),
            { Joint: not >= 0d } => Fault.Of(MasonryReason.JointClosed, ring.Joint),
            { CourseHeight: not (>= 0d and < double.PositiveInfinity) } => Fault.Of(MasonryReason.BrickUnmeasured, ring.CourseHeight),
            _ when !ring.Orders.ForAll(static order => double.IsFinite(order.Proud) && order.Toothed is >= 0d and < 1d && order.Returns is >= 0d and < double.PositiveInfinity && order.Length.ForAll(static length => length > 0d))
                => Fault.Of(MasonryReason.BrickUnmeasured, ring.Orders),
            _ when !ring.Screen.ForAll(static screen => Seq(screen.Length, screen.Height, screen.Depth).ForAll(static length => length is > 0d and < double.PositiveInfinity) && screen.Back is >= 0d and < double.PositiveInfinity)
                => Fault.Of(MasonryReason.BrickUnmeasured, ring.Screen),
            _ when !ring.Screen.ForAll(screen => double.Max(1d / screen.Length, double.Abs(shape.Rise) / screen.Height) <= ArchRing.MaximumStones) => Fault.Of(MasonryReason.StonesThin, ring.Screen),
            _ => new RingSection(shape, ring, ends.IfNone(static () => new RingEnds()), floor) switch {
                var section when !section.Spans.ForAll(static span => span.From < span.To) => Fault.Of(MasonryReason.JointsWide, ring.Joint),
                var section when !section._courses.Bind(static course => course.Headers).ForAll(header =>
                        header.High.Crown - header.Low.Crown > tolerance && header.High.Foot - header.Low.Foot > tolerance)
                    => Fault.Of(MasonryReason.RingsThin, (ring.Orders.Count, ring.Crown)),
                var section when section._courses.Exists(course => course.Order.Length.Exists(length => !(length * course.Module > double.Max(
                        ring.Joint, section._lines.Beds(course.Headers[0].Low).Girth / (ArchRing.MaximumStones * ring.Orders.Sum(static order => order.Headers))))))
                    => Fault.Of(MasonryReason.StonesThin, ring.Orders),
                var section => section,
            },
        };
    }

    public double Length => Profile.Bedding.TotalLength;

    [Description("Length available for equal stones on the shorter side, counted across both halves")]
    public double Available => 2d * _lines.Shortest;

    // --- [STONES]

    [Description("Every stone that bears from the left foot, through the whole thickness of the orders that do")]
    public Seq<MasonryUnit> Stones => _stones.Value;

    [Description("The ring cut across at stations close enough to draw it, at every bed among them")]
    public Seq<(double At, Joint Joint)> Sections => _sections.Value;

    public Joint Across(double along) => new(Inner(along), Outer(along));

    [Description("How far a stone stands above the back of the ring")]
    public double Raised(int stone) => Ring.KeyProjection * Keyed(stone);

    [Description("How much of the shape of the keystone a stone takes: all of it in the middle, less with each step down from there")]
    private double Keyed(int stone) => Ring.Keystone ? Middle.Map(middle => double.Max(0d, 1d - int.Abs(stone - middle) / (_steps + 1d))).IfNone(0d) : 0d;

    private (RingDistance Low, RingDistance High) Bearing(int stone) => Raised(stone) is > 0d and var raised ? (_bearing.Low, _back.Raised(raised)) : _bearing;

    [Description("A stone cut along a bed that runs through it")]
    internal Joint Through(int stone, double along) {
        (RingDistance low, RingDistance high) = Bearing(stone);
        RingBed bed = _lines.Bed(along);
        return new(_lines.At(low, bed), _lines.At(high, bed));
    }

    private MasonryUnit Stone(int stone) {
        (RingDistance low, RingDistance high) = Bearing(stone);
        (UnitKind kind, int before) = Ring.Keystone && Middle == Some(stone) ? (UnitKind.Key, 0) : (UnitKind.Voussoir, _courses[_first].Before);
        return Cut(kind, new UnitAddress(stone - Ring.Count / 2, before, _courses[_first].Layer), Flanks(stone), low, high, Drawn);
    }

    private (RingBed From, RingBed To, int FromPoint) Flanks(int stone)
        => (_lines.Bed(Spans[stone].From), _lines.Bed(Spans[stone].To), Middle.IsSome ? 1 : stone - Ring.Count / 2);

    private MasonryUnit Cut(UnitKind kind, UnitAddress address, (RingBed From, RingBed To, int FromPoint) ends, RingDistance low, RingDistance high, double tolerance,
        Option<(RingBed From, RingBed To)> joints = default) {
        (double Low, double High) from = (_lines.Station(low, ends.From), _lines.Station(high, ends.From));
        (double Low, double High) to = (_lines.Station(low, ends.To), _lines.Station(high, ends.To));
        Option<(double Low, double High)> point = ends.FromPoint is -1 or 0
            ? _lines.CrownCut(low, high, ends.FromPoint is 0 ? ends.To : ends.From, Ring.Joint / 2d) : None;
        (double Low, double High) start = ends.FromPoint is 0 ? point.IfNone(from) : from;
        (double Low, double High) stop = ends.FromPoint is -1 ? point.IfNone(to) : to;
        Seq<ArcVertex> back = _lines.Traced(high, stop.High, start.High, tolerance);
        return MasonryUnit.Of(kind, address, _lines.Traced(low, start.Low, stop.Low, tolerance),
            joints.Map(centers => Stepped(back, ends, centers, point.IsSome, high)).IfNone(back));
    }

    [Description("The back of a stone taken out along its beds to the courses of the wall. Where a bed runs out past the stone below, the side stands over that end")]
    private Seq<ArcVertex> Stepped(Seq<ArcVertex> back, (RingBed From, RingBed To, int FromPoint) ends, (RingBed From, RingBed To) joints, bool pointed, RingDistance high) {
        Complex from = Reaching(back[^1].Position, pointed && ends.FromPoint is 0 ? _lines.Bed(1d).Outward : ends.From.Outward, joints.From);
        Complex to = Reaching(back[0].Position, pointed && ends.FromPoint is -1 ? _lines.Bed(1d).Outward : ends.To.Outward, joints.To);
        double higher = double.Max(from.Imaginary, to.Imaginary);
        bool crowned = ends.From.Left && !ends.To.Left && !ends.To.Crown;
        double peak = Shape.Slope is 0d ? higher : back.Map(static corner => corner.Position.Imaginary).Max(higher);
        double top = double.Max(double.Max(peak, higher), crowned ? Coursed(_lines.Bed(1d)).IfNone(() => _lines.At(high, _lines.Bed(1d)).Imaginary) : peak);
        bool rising = Shape.Slope is 0d ? ends.From.Left : from.Imaginary <= to.Imaginary;
        double side = Shape.Slope is 0d ? double.Abs(from.Real) > double.Abs(to.Real) ? from.Real : to.Real : rising ? from.Real : to.Real;
        (double left, double right) = (crowned || !rising ? from.Real : side, crowned || rising ? to.Real : side);
        return Corners(Seq(to, new Complex(right, to.Imaginary), new Complex(right, top), new Complex(left, top), new Complex(left, from.Imaginary), from));

        Complex Reaching(Complex outer, Complex outward, RingBed center)
            => outward.Imaginary <= ArchProfile.Tolerance ? outer : Coursed(center)
                .Filter(level => double.Abs(level - outer.Imaginary) <= high.At(center.Along) * outward.Imaginary + ArchProfile.Tolerance)
                .Map(level => new Complex(outer.Real + (level - outer.Imaginary) * outward.Real / outward.Imaginary, level)).IfNone(outer);

        Option<double> Coursed(RingBed center) {
            double height = _lines.At(high, center).Imaginary;
            double level = _floor + Ring.CourseHeight * double.Ceiling((height - _floor) / Ring.CourseHeight - ArchProfile.Tolerance);
            return level - height <= high.At(center.Along) * center.Outward.Imaginary + ArchProfile.Tolerance ? Some(level) : None;
        }
    }

    [Description("The turns of the stepped edge. Two stones on the same course share a level, and a bed without mortar ends at one corner")]
    private static Seq<ArcVertex> Corners(Seq<Complex> path) {
        return path.Fold(Seq<ArcVertex>(), Added);

        static Seq<ArcVertex> Added(Seq<ArcVertex> held, Complex at)
            => held switch {
                [.., var last] when Complex.Abs(last.Position - at) <= ArchProfile.Tolerance => held,
                [.., var prior, var last] when Straight(prior.Position, last.Position, at) => Added(held.Init, at),
                _ => held.Add(new ArcVertex(at)),
            };

        static bool Straight(Complex first, Complex middle, Complex last)
            => double.Abs((middle - first).Cross(last - middle)) <= ArchProfile.Tolerance * (Complex.Abs(middle - first) + Complex.Abs(last - middle));
    }

    [Description("The outer edge of the stepped stones from the right foot to the left")]
    private Seq<ArcVertex> Rim(double tolerance) {
        Seq<MasonryUnit> outer = toSeq(Laid(_courses[_outer], _outer, tolerance, returns: false)
            .GroupBy(static unit => unit.Address.Place).Select(static pieces => pieces.Last())).Strict();
        Seq<MasonryUnit> keyed = _outer == _first ? [] : Laid(_courses[_first], _first, tolerance, returns: false)
            .Filter(unit => Keyed(unit.Address.Place + Ring.Count / 2) > 0d).Strict();
        Seq<MasonryUnit> stones = keyed.IsEmpty ? outer : outer.Filter(static unit => unit.Address.Place < 0) + keyed + outer.Filter(static unit => unit.Address.Place > 0);
        return Corners(stones.Rev().Bind(static unit => unit.Edges.Extrados.Map(static corner => corner.Position)));
    }

    // --- [BEDS]

    [Description("Shares of the rise up to which whole courses can lie level, from the first course up, each with its station. None on an arch that springs from a sloped bed")]
    public Seq<(double Share, double Station)> LevelCourses => _levels.Value;

    public (Complex At, Complex Outward) Bed(double along) {
        RingBed bed = _lines.Bed(along);
        return (bed.At, bed.Outward);
    }

    [Description("Where a bed stands at a count of stones, and the count that brings it to a station")]
    public (Func<double, double> AtWidths, Func<double, double> WidthsAt) Bedding(int bed) {
        bool left = bed <= Ring.Count / 2;
        double divisions = 2d * int.Min(bed, Ring.Count - bed);
        return (widths => _lines.Reached(Station(left, divisions / widths)), along => divisions / Station(left, _lines.Passed(along)));
    }

    private static double Station(bool left, double towardCrown) => left ? towardCrown : 2d - towardCrown;

    public Complex Inner(double along) => _lines.At(RingDistance.Soffit, _lines.Bed(along));

    [Description("The compass center each joint runs from, with its foot on the soffit, where the center is in reach")]
    public Seq<(Complex At, Complex Foot)> JointCenters
        => Beds.Tail.Init.Choose(along => (Aim || Profile.Bedding.Bed(along).Arc.Map(index => Profile.Arcs[index])
                .Filter(arc => arc.Radius <= CompassStroke.Reach && Complex.Abs(_lines.Bed(along).Outward - Profile.Bedding.Outward(along)) <= ArchProfile.Tolerance)
                .Map(arc => along > 1d ? -Complex.Conjugate(arc.Center) : arc.Center))
            .Map(aim => (aim, Inner(along)))).Strict();

    // --- [EXTRADOS]

    public Complex Outer(double along, double raised = 0d) => _lines.At(_back.Raised(raised), _lines.Bed(along));

    private Seq<ArcVertex> Back(double from, double to, double raised, double tolerance) {
        RingDistance back = _back.Raised(raised);
        return _lines.Traced(back, _lines.Station(back, _lines.Bed(to)), _lines.Station(back, _lines.Bed(from)), tolerance);
    }

    [Description("The back of the ring between two stations of the soffit, as the line it is drawn by")]
    public Seq<Complex> Extrados(double from, double to, double raised = 0d) => ArcPolygon.Flattened(Back(from, to, raised, Drawn), Drawn).Rev().Strict();

    // --- [OUTLINES]

    public Complex Haunch(bool left) {
        double station = left ? 0d : 2d;
        Complex springing = Profile.Line.At(station);
        Complex foot = _stepped ? left ? Roof[0] : Roof[^1] : Outer(station);
        return (left ? foot.Real < springing.Real : foot.Real > springing.Real) ? foot : springing + (left ? -Ring.Foot : Ring.Foot);
    }

    public Complex JambAt(double floor, bool left) {
        Complex springing = Profile.Line.At(left ? 0d : 2d);
        Complex haunch = Haunch(left);
        return new(floor > haunch.Imaginary && haunch.Imaginary < springing.Imaginary ? double.Lerp(springing.Real, haunch.Real, (floor - springing.Imaginary) / (haunch.Imaginary - springing.Imaginary)) : haunch.Real, floor);
    }

    private Seq<(double From, double To, double Raised)> RoofParts {
        get {
            Seq<(double From, double To, double Raised)> raised = Spans.Map((span, stone) => (span.From, span.To, Raised: Raised(stone))).Filter(static part => part.Raised > 0d).Strict();
            return raised is [var first, ..] ? (Seq((From: 0d, To: first.From, Raised: 0d)) + raised + Seq((From: raised[^1].To, To: 2d, Raised: 0d))).Strict() : [(0d, 2d, 0d)];
        }
    }

    [Description("The back of the ring from foot to foot, up and over a raised keystone")]
    public Seq<Complex> Roof => _roof.Value;

    public Seq<Complex> Outline(double floor) {
        double sill = Profile.Line.Floor(floor);
        Seq<Complex> whole = (Profile.Line.Sampled() + Jamb(left: false).Rev() + Roof.Rev() + Jamb(left: true) + Profile.Line.At(0d)).Strict();
        return Ends.Left.IsNone && Ends.Right.IsNone ? whole : BetweenPiers(new ArcPolygon(whole.Init.Map(static at => new ArcVertex(at)).Strict()), Drawn).Flattened(Drawn)[0];

        Seq<Complex> Jamb(bool left) {
            Complex foot = Profile.Line.At(left ? 0d : 2d);
            return sill < foot.Imaginary - ArchProfile.Tolerance ? [JambAt(sill, left), new(foot.Real, sill)] : [];
        }
    }

    [Description("What lies past the lines the ring ends on, and the gap before them")]
    private Seq<ArcPolygon> Cuts(ArcPolygon face, double gap)
        => Ends.Left.IsNone && Ends.Right.IsNone ? [] : Cuts(face.Bounds, gap);

    private Seq<ArcPolygon> Cuts(Bounds box, double gap) {
        double margin = double.Max(1d, double.Max(box.Size.X, box.Size.Y));
        double low = box.Min.Y - margin;
        double high = box.Max.Y + margin;
        return (Ends.Left.Map(line => ArchProfile.Foot.Real - line + gap).Filter(edge => edge > box.Min.X)
            .Map(edge => ArcPolygon.Rectangle(box.Min.X - margin, low, edge, high)).ToSeq()
            + Ends.Right.Map(line => -ArchProfile.Foot.Real + line - gap).Filter(edge => edge < box.Max.X)
                .Map(edge => ArcPolygon.Rectangle(edge, low, box.Max.X + margin, high)).ToSeq()).Strict();
    }

    private ArcPolygon BetweenPiers(ArcPolygon face, double tolerance)
        => toSeq(Cuts(face, 0d).Fold(Seq(face), (held, cut) => held.Bind(part => part.Difference(cut, tolerance)).Strict())
            .OrderByDescending(static part => part.Area)).Head.IfNone(face);

    [Description("The first stone of the bearing ring at either foot")]
    public bool AtFoot(UnitAddress address, bool left)
        => address == new UnitAddress((left ? 0 : Ring.Count - 1) - Ring.Count / 2, _courses[_first].Before, _courses[_first].Layer);

    [Description("What the lines leave of a unit. A sliver no mason would lay goes")]
    private Seq<MasonryUnit> Ended(MasonryUnit unit, double tolerance) {
        bool shared = Ends.Shared && (AtFoot(unit.Address, left: true) || AtFoot(unit.Address, left: false));
        return toSeq(Cuts(unit.Face, shared ? 0d : Ring.Joint / 2d)
            .Fold(Seq(unit), (held, cut) => held.Bind(part => part.Less(cut, tolerance)).Strict()).Filter(part => part.Face.Area > Sliver * unit.Face.Area)
            .OrderByDescending(static part => part.Face.Area)).Take(1).Strict();
    }

    [Description("Outline of the ring with its level returns and what it spans down to a floor, grown by the joint around it")]
    public ArcPolygon Opening(double joint, double tolerance, double floor = 0d)
        => BetweenPiers(_courses.Bind(course => Returns(course, -1, 0d) + Returns(course, 1, 0d)).Fold(Spanned(joint, tolerance, Profile.Line.Floor(floor)),
            (held, brick) => held.Union(brick.Inflated(joint), tolerance).Head.IfNone(held)), tolerance);

    private ArcPolygon Spanned(double joint, double tolerance, double floor) {
        ArcVertex Sill(bool left) {
            Complex foot = Profile.Line.At(left ? 0d : 2d);
            return new(floor < foot.Imaginary - ArchProfile.Tolerance ? JambAt(floor, left) : foot);
        }

        return new ArcPolygon((Seq(Sill(left: true), Sill(left: false))
            + (_stepped ? Rim(tolerance) : RoofParts.Rev().Bind(part => Back(part.From, part.To, part.Raised, tolerance)))).Strict()).Inflated(joint);
    }

    // --- [UNITS]

    [Description("Every unit as it is laid, from the left foot: that jamb upward, each order from the soffit out, the other jamb down, and the screen from the floor. Edges follow the arch to the tolerance")]
    public Seq<MasonryUnit> Units(double tolerance, double floor = 0d) {
        Seq<MasonryUnit> stones = _laid.GetOrAdd(tolerance, held => _courses.Map((course, index) => Laid(course, index, held)).Flatten().Bind(unit => Ended(unit, held)).Strict());
        double sill = Profile.Line.Floor(floor);
        return (Jambs(sill, -1).Bind(unit => Ended(unit, tolerance)) + stones + Jambs(sill, 1).Rev().Bind(unit => Ended(unit, tolerance))
            + Ring.Screen.Filter(_ => Profile.Rise - sill > 4d * Ring.Joint + tolerance).ToSeq().Bind(screen => Screened(screen, stones, tolerance, sill))).Strict();
    }

    [Description("Bricks of the screen in level courses, those along the edge cut to it. The middle of the opening holds one of the lowest")]
    private Seq<MasonryUnit> Screened(ArchScreen screen, Seq<MasonryUnit> stones, double tolerance, double floor) {
        ArcPolygon opening = Profile.Line.Opening(tolerance, floor).Inflated(-Ring.Joint);
        Seq<ArcPolygon> clear = Ring.KeyDrop > 0d ? stones.Find(static stone => stone.Kind with { Projection = 0d } == UnitKind.Key)
            .Map(key => opening.Difference(key.Face.Inflated(Ring.Joint), tolerance)).IfNone(Seq(opening)) : [opening];
        Bounds bounds = opening.Bounds;
        (double left, double bottom, double right, double top) = (bounds.Min.X, bounds.Min.Y, bounds.Max.X, bounds.Max.Y);
        (double along, double up) = (screen.Length + Ring.Joint, screen.Height + Ring.Joint);
        int reach = (int)double.Ceiling(double.Max(-left, right) / along) + 1;
        UnitKind kind = UnitKind.Screen with { Projection = -screen.Back };
        return toSeq(Range(0, (int)double.Ceiling((top - bottom) / up))).Bind(row => toSeq(Range(-reach, 2 * reach + 1))
            .Filter(place => screen.Closed || int.IsEvenInteger(row + place)).Bind(place => Brick(row, place))).Strict();

        Seq<MasonryUnit> Brick(int row, int place) {
            (double middle, double low) = ((place + (screen.Closed && int.IsOddInteger(row) ? 0.5 : 0d)) * along, bottom + row * up);
            ArcPolygon whole = ArcPolygon.Rectangle(middle - screen.Length / 2d, low, middle + screen.Length / 2d, low + screen.Height);
            return toSeq(clear.Bind(part => whole.Intersection(part, tolerance)).Filter(part => part.Area > Sliver * whole.Area).OrderByDescending(static part => part.Area)).Take(1)
                .Map(part => MasonryUnit.Of(kind, new UnitAddress(place, row, -1), part, Complex.One) with { Depth = Some(screen.Back + screen.Depth) });
        }
    }

    private Seq<MasonryUnit> Laid(Course course, int index, double tolerance, bool returns = true) {
        Option<int> key = Middle.Filter(_ => Ring.Keystone && course.Layer == _courses[_first].Layer);
        (double girth, Func<double, RingBed> at) = _lines.Beds(course.Headers[0].Low);
        bool whole = course.Order is { Strip: true, Length.IsNone: true };
        Seq<MasonryUnit> laid = index == _first
            ? Spans.Map((_, stone) => key.IsSome && Keyed(stone) is > 0d and var share
                ? Seq(Cut((key == Some(stone) ? UnitKind.Key : UnitKind.Voussoir) with { Projection = Ring.KeyProud * share },
                    new UnitAddress(stone - Ring.Count / 2, key == Some(stone) ? 0 : course.Before, course.Layer), Flanks(stone),
                    RingDistance.Soffit.Raised(key == Some(stone) ? -Ring.KeyDrop : 0d), _back.Raised(Raised(stone)), tolerance, Centers(stone)))
                : Pieces(stone - Ring.Count / 2, stone, Flanks(stone), Centers(stone))).Flatten()
            : key.Match(
                Some: middle => {
                    int stone = middle - _steps;
                    return Flank(Beds[stone], left: true) + Flank(Beds[Ring.Count - stone], left: false);

                    Seq<MasonryUnit> Flank(double station, bool left) {
                        double side = _lines.Laid(course.Headers[0].Low, station);
                        double stones = stone * side / _lines.Laid(RingDistance.Soffit, station);
                        return left ? Between(0d, side, stones, static count => -count) : Between(girth - side, girth, stones, static _ => 1);
                    }
                },
                None: () => Between(0d, girth, Ring.Count * girth / _lines.Length, static count => -(count / 2)));
        return returns && course.Order.Returns > 0d ? (Returned(laid[0].Address.Place, -1) + laid + Returned(laid[^1].Address.Place, 1)).Strict() : laid;

        Option<(RingBed From, RingBed To)> Centers(int stone)
            => _stepped ? Some((_lines.Bed(Beds[stone]), _lines.Bed(Beds[stone + 1]))) : None;

        Seq<MasonryUnit> Returned(int last, int side) {
            ArcPolygon spanned = Spanned(Ring.Joint, tolerance, double.Abs(Shape.Slope) / 2d);
            return Returns(course, side, Ring.Joint).Map((face, brick) => toSeq(MasonryUnit.Of(course.Order.Kind, new UnitAddress(last + side * (brick + 1), course.Before, course.Layer), face, Complex.One)
                .Less(spanned, tolerance).OrderByDescending(static part => part.Face.Area)).Take(1).Map(part => part with { Depth = course.Order.Depth })).Flatten().Strict();
        }

        Seq<MasonryUnit> Between(double from, double to, double stones, Func<int, int> first) {
            int count = whole ? 1 : Rounded(course.Order.Length.Map(length => (to - from) / (length * course.Module)).IfNone(stones))
                | (key.IsNone && !course.Order.Strip && (Profile.Pointed || course.Order.Open || (course.Order.Proud, course.Order.Toothed) is not (0d, 0d)) ? 1 : 0);
            double joint = Ring.Joint / 2d;
            return toSeq(Range(0, count)).Bind(stone => {
                double start = double.Lerp(from, to, (double)stone / count);
                double end = double.Lerp(from, to, (stone + 1d) / count);
                return Pieces(first(count) + stone, from is 0d ? stone : count - 1 - stone, (
                    at(start + (stone is 0 && from is 0d ? 0d : joint)),
                    at(end - (stone == count - 1 && to == girth ? 0d : joint)), 1),
                    _stepped && index == _outer ? Some((at(start), at(end))) : None);
            });
        }

        Seq<MasonryUnit> Pieces(int place, int fromFoot, (RingBed From, RingBed To, int FromPoint) ends, Option<(RingBed From, RingBed To)> centers) {
            (ArchOrder order, bool turned) = (course.Order, int.IsOddInteger(fromFoot));
            Seq<int> starts = toSeq(Range(0, order.Headers)).Filter(header => order.Open || header is 0 || int.IsOddInteger(header) == turned).Strict();
            return starts.Zip(starts.Tail.Add(order.Headers)).Filter(piece => !order.Open || int.IsOddInteger(piece.First) == turned).Map(piece => {
                (RingDistance low, RingDistance high) = (course.Headers[piece.First].Low, course.Headers[piece.Second - 1].High);
                double shy = turned && piece.First is 0 ? order.Toothed : 0d;
                MasonryUnit cut = Cut(order.Kind with { Projection = order.Kind.Projection + (turned ? 0d : order.Proud) }, new UnitAddress(place, course.Before + piece.First, course.Layer), ends,
                    new RingDistance(double.Lerp(low.Crown, high.Crown, shy), double.Lerp(low.Foot, high.Foot, shy)), high, tolerance,
                    index == _outer && piece.Second == order.Headers ? centers : None);
                return (order.Rough && !whole ? cut.Whole() : cut) with { Depth = order.Depth };
            });
        }
    }

    private static int Rounded(double stones) => int.Max(1, (int)double.Round(stones, MidpointRounding.ToEven));

    [Description("Bricks of the level course in which an order runs on along the wall from one foot. The nearest reaches under the ring, which cuts it")]
    private Seq<ArcPolygon> Returns(Course course, int side, double joint) {
        RingBed foot = _lines.Bed(side < 0 ? 0d : 2d);
        (Complex inner, Complex outer) = (_lines.At(course.Headers[0].Low, foot), _lines.At(course.Headers[^1].High, foot));
        (double low, double height, double reach) = (double.Min(inner.Imaginary, outer.Imaginary), Complex.Abs(outer - inner), course.Order.Returns * course.Module);
        int count = reach > 0d ? Rounded(course.Order.Returns / course.Order.Length.IfNone(course.Order.Returns)) : 0;
        return toSeq(Range(0, count)).Map(brick => {
            double near = brick is 0 ? double.Min(side * inner.Real, side * outer.Real) : side * outer.Real + reach * brick / count + joint / 2d;
            double far = side * outer.Real + reach * (brick + 1d) / count - (brick == count - 1 ? 0d : joint / 2d);
            return side < 0 ? ArcPolygon.Rectangle(-far, low, -near, low + height) : ArcPolygon.Rectangle(near, low, far, low + height);
        }).Strict();
    }

    private Seq<MasonryUnit> Jambs(double floor, int side) {
        bool left = side < 0;
        Complex foot = Profile.Line.At(left ? 0d : 2d);
        double height = foot.Imaginary - floor;
        double width = double.Max(Ring.Foot, (left ? Stones[0] : Stones[^1]).Lengths.Extrados);
        int rows = height > ArchProfile.Tolerance ? int.CreateSaturating(double.Clamp(double.Round(height / width, MidpointRounding.ToEven), 1d, ArchRing.MaximumStones)) : 0;
        double toe = JambAt(floor, left).Real;
        double top = double.Max(floor, Haunch(left).Imaginary);
        double gap = rows is 0 ? 0d : double.Min(Ring.Joint / 2d, double.Min(height, top - floor) / (3d * rows));
        Seq<(double From, double To, UnitKind Kind, int Layer, Option<double> Depth)> parts = Ring.JambsFollow
            ? _courses.Map(course => (course.Headers[0].Low.Foot / Ring.Foot, course.Headers[^1].High.Foot / Ring.Foot, Followed(course.Order), course.Layer, course.Order.Depth)).Strict()
            : [(0d, 1d, UnitKind.Jamb, 0, None)];
        return toSeq(Range(0, rows)).Bind(row => parts.Map((part, index) => {
            (double low, double high) = ((double)row / rows, (row + 1d) / rows);
            double bottom = row is 0 ? 0d : gap;
            (double inner, double outer) = (double.Lerp(foot.Real, toe, part.From), double.Lerp(foot.Real, toe, part.To));
            (double innerFrom, double innerTo) = (double.Lerp(floor, double.Lerp(foot.Imaginary, top, part.From), low) + bottom, double.Lerp(floor, double.Lerp(foot.Imaginary, top, part.From), high) - gap);
            (double outerFrom, double outerTo) = (double.Lerp(floor, double.Lerp(foot.Imaginary, top, part.To), low) + bottom, double.Lerp(floor, double.Lerp(foot.Imaginary, top, part.To), high) - gap);
            Seq<Complex> corners = Seq(new Complex(inner, innerFrom), new Complex(inner, innerTo)) + (outerTo > outerFrom ? Seq(new Complex(outer, outerTo)) : []) + new Complex(outer, outerFrom);
            return MasonryUnit.Of(part.Kind, new UnitAddress(side * (index + 1), row - rows, part.Layer),
                new ArcPolygon(corners.Map(static at => new ArcVertex(at)).Strict()), Complex.One) with { Depth = part.Depth };
        })).Strict();

        static UnitKind Followed(ArchOrder order)
            => order is { Returns: > 0d } or { Proud: not 0d } ? UnitKind.Jamb : order.Strip ? order.Kind : UnitKind.Jamb with { Projection = order.Kind.Projection };
    }

    // --- [STABILITY]

    [Description("The ring as blocks on their beds, each under its own weight and that of the wall above it. Gravity points straight down unless it is given")]
    public Fin<RigidBlockRing> Loaded(Option<WallLoad> wall = default, Option<Complex> gravity = default) {
        Complex pull = gravity.IfNone(new Complex(0d, -1d));
        return from projected in Fault.Unless(Complex.Abs(pull) > ArchProfile.Tolerance && Complex.IsFinite(pull), MasonryReason.GravityOutsideSection, pull)
               from toward in Fault.Unless(wall.IsNone || -pull.Imaginary > ArchProfile.Tolerance * Complex.Abs(pull), MasonryReason.WallGravityOutsideSection, pull)
               from above in wall.Map(load => load.Over(this, pull).MapFail(static error => Fault.Of(MasonryReason.LoadBroken, subject: null, inner: error))).IfNone(Seq<Seq<Load>>())
               from ring in RigidBlockRing.Of(Stones.Map(static stone => new Block(stone.Beds[0], stone.Beds[1], stone.Face)).Strict(),
                   1d, ArchProfile.Tolerance, above, pull)
               select ring;
    }

    [Description("Where the thrust runs in the ring and how much room it has. A ring that falls has an answer too, and refuses in its Standing")]
    public Fin<RingStability> Assess(Option<WallLoad> wall = default, Option<Complex> gravity = default, CancellationToken token = default)
        => Loaded(wall, gravity).Bind(ring => ring.Assess(RingStability.Bands, token: token)
            .Map(assessment => new RingStability(assessment, ring, this, wall, gravity.Map(Complex.Abs).IfNone(1d))))
            .MapFail(static error => error.HasReason(StaticsReason.Unstable) ? Fault.Of(MasonryReason.Unstable, subject: null, inner: error) : error);

    [Description("Least thickness at the crown at which the ring stands, and at which its line keeps to the middle third, none where it does not within the crowns given")]
    public static (Option<double> Standing, Option<double> Central) LeastCrowns(ArchShape shape, ArchRing ring, ParameterSpan crowns,
        Option<WallLoad> wall = default, Option<Complex> gravity = default, CancellationToken token = default) {
        double least = shape.Type.HasSkewback ? double.Max(crowns.Start, shape.Profile.Rise + 2d * ArchProfile.Tolerance) : crowns.Start;
        double most = double.Min(crowns.End, shape.Profile.Thickest / double.Max(1d, ring.Taper));
        Seq<ArchOrder> merged = ring.Merged;
        Func<double, Fin<RigidBlockRing>> loaded = memoUnsafe((double crown) => Of(shape, ring with { Crown = crown, Orders = merged }).Bind(section => section.Loaded(wall, gravity)));
        Option<double> standing = Least(least, ThrustBand.Ring);
        return (standing, standing.Bind(low => Least(low, ThrustBand.MiddleThird)));

        Option<double> Least(double from, ThrustBand band)
            => ParameterSpan.Validated(from, most).Bind(span => RigidBlockRing.Critical(loaded, span, band, 1e-5, token)).ToOption();
    }
}
