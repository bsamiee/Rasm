using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;
using Arches.Placement;
using Arches.Walls;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;

namespace Arches;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Arch(ArchShape Shape, ArchSpan Span) {
    public double Stilt { get; init; }
    public Option<ArchRing> Ring { get; init; }
    public Arcade Row { get; init; } = new();
    internal Option<ArchWall> Wall { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Guid> Walls { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool OutwardDepth { get; init; }

    [Description("Where the neighbors of a row end the ring of this one")]
    internal RingEnds Ends { get; init; } = s_free;

    private static readonly RingEnds s_free = new();

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, RingEnds Ends, double Floor, double Span, double Tolerance), Fin<RingSection>> s_sections =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, RingEnds Ends, double Floor, double Span, double Tolerance), Fin<RingSection>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static readonly ConditionalWeakTable<Arch, Lazy<Fin<Seq<Arch>>>> s_bays = [];
    private static readonly ConditionalWeakTable<Arch, Lazy<Seq<Point3d>>> s_contours = [];
    private static readonly ConditionalWeakTable<Arch, Lazy<((double Clear, double Ring) Left, (double Clear, double Ring) Right)>> s_reaches = [];

    private static readonly ICache<(ArchShape Shape, Option<RingSection> Section, double Floor), Seq<Complex>> s_envelopes =
        new ConcurrentLruBuilder<(ArchShape, Option<RingSection>, double), Seq<Complex>>().WithCapacity(128).WithAtomicGetOrAdd().Build();

    // --- [PLACE]

    internal double Length => Span.Length;

    internal double Rise => Shape.Rise * Length;

    internal double Depth => Ring.Map(static ring => ring.Depth).IfNone(0d);

    internal double Ramp => Shape.Slope * Length;
    internal double Springing => Stilt + double.Abs(Ramp) / 2d;
    internal double Floor => -Springing / Length;
    internal Point3d Foot(bool left) => At(Shape.Profile.Line.At(left ? 0d : 2d));

    internal Vector3d Up => Span.Frame.YAxis * double.CopySign(1d, Shape.Rise);

    internal Vector3d Inward => OutwardDepth ? Span.Frame.ZAxis : -Span.Frame.ZAxis;

    internal Rhino.Geometry.Plane Facing => new(Span.Frame.Origin + Up * Springing, Span.Frame.XAxis, Up);

    internal Option<RingSection> Section => Stonework.ToOption();

    internal Fin<RingSection> Stonework => Ring.ToFin(Fault.Of(ArchReason.Line, subject: null)).Bind(ring => SectionOf(ring));

    internal Seq<Complex> OpeningOutline => Section.Map(section => section.Opening(0d, ArchStone.Drawn, Floor).Flattened(ArchStone.Drawn)[0])
        .IfNone(() => Shape.Profile.Line.Opening(ArchStone.Drawn, Floor).Flattened(ArchStone.Drawn)[0]);

    private Fin<RingSection> SectionOf(ArchRing ring, double tolerance = RhinoMath.ZeroTolerance)
        => s_sections.GetOrAdd((Shape, ring.Facing(), Ends, ring.CourseHeight > 0d ? Floor : 0d, Length, tolerance), static key => {
            double scale = 1d / key.Span;
            return RingSection.Of(key.Shape, key.Ring.Scaled(scale, scale, scale), key.Tolerance * scale, Some(key.Ends.Scaled(scale)), key.Floor);
        });

    internal Point3d Top => Facing.PointAt(0d, Shape.Profile.Rise * Length);

    internal bool Plumb => Up.IsParallelTo(Vector3d.ZAxis) is not 0;

    // --- [OUTLINES]

    internal Seq<Point3d> Contour
        => s_contours.GetValue(this, static arch => new(() => arch.At(s_envelopes.GetOrAdd((arch.Shape, arch.Section, arch.Floor),
            static key => key.Section.Map(section => section.Outline(key.Floor)).IfNone(() => {
                Seq<Complex> line = key.Shape.Profile.Line.Sampled();
                return (Sill(line[0]) + line + Sill(line[^1])).Strict();

                Seq<Complex> Sill(Complex foot) => key.Floor < foot.Imaginary - ArchProfile.Tolerance ? [new(foot.Real, key.Floor)] : [];
            }))))).Value;

    public Point3d At(Complex at) => Facing.PointAt(at.Real * Length, at.Imaginary * Length);

    public Seq<Point3d> At(Seq<Complex> points) {
        (Rhino.Geometry.Plane frame, double length) = (Facing, Length);
        return points.Map(point => frame.PointAt(point.Real * length, point.Imaginary * length)).Strict();
    }

    public double Widened(double depth) => 1d + Ring.Map(ring => ring.Splay(depth)).IfNone(0d) / Length;

    public Func<Point3d, Point3d> AtDepth(double depth) {
        Rhino.Geometry.Plane frame = Facing;
        return point => At(Splayed(point.ToComplex(frame) / Length, depth)) + depth * Inward;
    }

    internal Func<Point3d, Point3d> Back => AtDepth(Depth);

    private Complex Splayed(Complex at, double depth) {
        double widening = Widened(depth);
        return new(widening * at.Real + Ring.Map(ring => ring.Skew(depth)).IfNone(0d) / Length, at.Imaginary + (widening - 1d) * double.Max(0d, at.Imaginary - Shape.Slope * double.Clamp(at.Real, -0.5d, 0.5d)));
    }

    public ArcPolygon Splayed(ArcPolygon face, double depth)
        => new(face.Shell.Map(corner => corner with { Position = Splayed(corner.Position, depth) }).Strict());

    public (Line Front, Line Back) Footprint(bool outsideRing = false) {
        Point3d End(bool left) => Section.Filter(_ => outsideRing).Map(section => Facing.PointAt(section.JambAt(Floor, left).Real * Length, -Springing))
            .IfNone(() => left ? Span.Start : Span.End);
        Line front = new(End(left: true), End(left: false));
        return (front, Ring.Map(_ => Back).Map(back => new Line(back(front.From), back(front.To))).IfNone(front));
    }

    // --- [BAYS]

    internal Seq<double> Piers => toSeq(Range(0, int.Max(0, Row.Bays - 1))).Map(PierAfter).Strict();

    internal int PierBay => int.Max(0, int.Min(Row.Lead, Row.Bays - 2));

    internal double Pier => PierAfter(PierBay);

    [Description("Narrowest a pier can be. Along a line the rings of neighbors end on an upright line over it, so the openings alone have to stay apart")]
    internal double PierLimit => Widest(LeastAfter);

    [Description("Width of a pier at which the rings beside it just meet")]
    internal double PierMeeting => Widest(FeetAfter);

    internal bool RingsMeet => Row.Rail.IsNone && !Row.Piers.IsEmpty && Piers.Map((pier, bay) => pier < FeetAfter(bay) - RhinoMath.ZeroTolerance).Exists(identity);

    private double Widest(Func<int, double> width)
        => toSeq(Range(0, int.Max(1, Row.Bays - 1))).Filter(bay => Row.Piers.IsEmpty || bay % Row.Piers.Count == PierBay % Row.Piers.Count).Map(width).Max(0d);

    internal double FootLimit
        => Row.Piers.IsEmpty || Row.Rail.IsNone ? double.PositiveInfinity : toSeq(Range(0, int.Max(0, Row.Bays - 1))).Choose(bay => {
            Seq<int> altered = Seq(bay, bay + 1).Filter(side => Row.OwnAt(side).IsSome).Strict();
            return altered.Count < 2 ? Some((PierAfter(bay) - altered.Sum(side => ReachAt(side, side != bay).Ring)) / (2 - altered.Count)) : None;
        }).Min(double.PositiveInfinity);

    private double PierAfter(int bay) => Row.Piers.IsEmpty ? FeetAfter(bay) : Row.Piers[bay % Row.Piers.Count];

    private double FeetAfter(int bay) => ReachAt(bay, left: false).Ring + ReachAt(bay + 1, left: true).Ring;

    private double LeastAfter(int bay) => Row.Rail.IsSome ? FeetAfter(bay) : ReachAt(bay, left: false).Clear + ReachAt(bay + 1, left: true).Clear;

    [Description("How far the opening and then the whole ring reach beyond a foot, including a horseshoe's haunches and a hood's returns")]
    private (double Clear, double Ring) ReachAt(int bay, bool left) {
        ((double Clear, double Ring) before, (double Clear, double Ring) after) = s_reaches.GetValue(Row.OwnAt(bay).IfNone(this), static own => new(() => {
            Bounds clear = own.Shape.Profile.Line.Opening(ArchStone.Drawn, own.Floor).Bounds;
            Bounds reach = own.Section.Map(section => section.Opening(0d, ArchStone.Drawn, own.Floor).Bounds).IfNone(clear);
            double foot = own.Ring.Map(static ring => ring.Foot).IfNone(0d);
            return (Beyond(-clear.Min.X, -reach.Min.X), Beyond(clear.Max.X, reach.Max.X));

            (double, double) Beyond(double opening, double ring) => (double.Max(0d, opening + ArchProfile.Foot.Real) * own.Length,
                double.Max(foot, (double.Max(opening, ring) + ArchProfile.Foot.Real) * own.Length));
        })).Value;
        return left ? before : after;
    }

    [Description("How far out from the foot of a bay the line over a pier beside it stands, none where the rings do not meet. Rings of unlike thickness lose the same share")]
    private Option<double> LineAt(int bay, int pier) {
        (double width, double feet, double least) = (PierAfter(pier), FeetAfter(pier), LeastAfter(pier));
        (double clear, double ring) = ReachAt(bay, bay > pier);
        return Row.Rail.IsNone && width < feet - RhinoMath.ZeroTolerance && feet > least
            ? Some(double.Lerp(clear, ring, (width - least) / (feet - least))) : None;
    }

    private RingEnds EndsAt(int bay)
        => (bay > 0 ? LineAt(bay, bay - 1) : None, bay < Row.Bays - 1 ? LineAt(bay, bay) : None) switch {
            ( { IsNone: true }, { IsNone: true }) => s_free,
            var (left, right) => new RingEnds(left, right) { Shared = Row.SharesSpringers },
        };

    internal int RowCapacity => int.Max(1, ArchRing.MaximumStones * ArchRing.MaximumStones /
        int.Max(int.Max(1, Shape.Profile.Bedding.Level.Arcs.Count), Ring.Map(ring => ring.Orders.Sum(static order => order.Headers) * int.Clamp(ring.Count, 1, ArchRing.MaximumStones)
            + (Springing > 0d ? 2 * ArchRing.MaximumStones : 0)).IfNone(1)));

    internal Fin<Seq<Arch>> Bays => Resolved();

    private Fin<Seq<Arch>> Resolved(Option<Seq<ArchSpan>> fitted = default)
        => Row is { Bays: 1, Rail.IsNone: true } ? Seq(this)
            : s_bays.GetValue(this, arch => new(() => fitted.Match(
                Some: spans => spans,
                None: () => arch.Row.Spans(arch)).Map(spans => spans.Map((span, index) => arch.Row.OwnAt(index).IfNone(arch) with {
                    Span = span,
                    Row = new(),
                    Wall = arch.Wall.Bind(wall => wall.AtBay(index)),
                    Walls = arch.Walls,
                    OutwardDepth = arch.OutwardDepth,
                    Ends = arch.EndsAt(index),
                }).Strict()))).Value;

    internal Seq<Arch> Stood => Bays.ToOption().IfNone([]);

    internal Option<Arch> Standard => Stood.At(Row.Lead);

    internal Fin<Arch> Varied(params Seq<(int Bay, Func<Arch, Fin<Arch>> Change)> changes)
        => from bays in Bays
           from own in changes.Traverse(row => bays.At(row.Bay).ToFin(Fault.Of(ArchReason.NoArch, row.Bay)).Bind(row.Change)
               .Map(next => (row.Bay, Own: Some(next with { Row = new(), Wall = None, Walls = [], Ends = s_free }).Filter(Differs)))).As()
           from varied in Owning(bays, own)
           select varied;

    internal Fin<Arch> Matched(int bay) => Bays.Bind(bays => Owning(bays, [(bay, None)]));

    [Description("The pier after an arch moved along the row, as far as its opening grows. The openings on both sides give and take the way, and all others stay")]
    internal Fin<Arch> Shifted(int bay, double by)
        => Varied((bay, arch => arch.Reaching(arch.Length + by, 0d)), (bay + 1, arch => arch.Reaching(arch.Length - by, 1d)));

    private Fin<Arch> Reaching(double length, double still) => Span.Reaching(length, still).Map(span => this with { Span = span });

    private bool Differs(Arch other)
        => (other.Shape, other.Ring, other.Stilt) != (Shape, Ring, Stilt) || double.Abs(other.Length - Length) > RhinoMath.SqrtEpsilon * Length;

    private Fin<Arch> Owning(Seq<Arch> bays, Seq<(int Bay, Option<Arch> Own)> changes) {
        Arcade row = Row with { Own = toSeq(Range(0, Row.Bays)).Map(index => changes.Find(change => change.Bay == index).Map(static change => change.Own).IfNone(() => Row.OwnAt(index))).Strict() };
        return from lead in bays.At(row.Lead).ToFin(Fault.Of(ArchReason.NoArch, row.Lead))
               from span in row.Lead == Row.Lead ? Span : lead.Span.Reaching(Length, 0d)
               from fitted in (this with { Span = span }).Rowed(row)
               select fitted;
    }

    internal bool Coincides(Arch other, double tolerance) {
        (Seq<Arch> bays, Seq<Arch> others) = (Stood, other.Stood);
        return OutwardDepth == other.OutwardDepth && !bays.IsEmpty && bays.Count == others.Count && bays.Zip(others).ForAll(pair =>
            (pair.First.Shape, pair.First.Ring, pair.First.Stilt, pair.First.Ends) == (pair.Second.Shape, pair.Second.Ring, pair.Second.Stilt, pair.Second.Ends)
            && double.Max(pair.First.Span.Start.DistanceTo(pair.Second.Span.Start), pair.First.Span.End.DistanceTo(pair.Second.Span.End))
                <= double.Max(tolerance, RhinoMath.ZeroTolerance)
            && (pair.First.Span.Normal - pair.Second.Span.Normal).Length <= RhinoMath.SqrtEpsilon);
    }

    // --- [ACCEPTANCE]

    public Fin<Arch> Accepted(double tolerance = RhinoMath.ZeroTolerance, Option<Seq<ArchSpan>> fitted = default)
        => from span in Fault.Unless(Length > tolerance && double.IsFinite(Rise), ArchReason.SpanClosed, Length)
           from ramp in Fault.Unless(double.IsFinite(Ramp), MasonryReason.SlopeMissing, Shape.Slope)
           from sides in Fault.Unless(Stilt is >= 0d and < double.PositiveInfinity, ArchReason.FeetSunk, Stilt)
           from wall in Fault.Unless(Wall.ForAll(static held => double.IsFinite(held.Top) && held.Depth is > 0d and < double.PositiveInfinity
               && held.CrestElevation.ForAll(double.IsFinite)),
               MasonryReason.LoadBroken, Wall)
           from piers in Fault.Unless(Row.Piers.ForAll(static pier => pier is >= 0d and < double.PositiveInfinity), ArchReason.PierUnmeasured, Row.Piers)
           from apart in Fault.Unless(Row.Piers.IsEmpty || Piers.Map((pier, bay) => pier >= LeastAfter(bay) - RhinoMath.ZeroTolerance).ForAll(identity),
               ArchReason.RingsOverlap, Row.Piers)
           from ring in Ring.Traverse(held => Accepted(held, tolerance)).As()
           let accepted = Ring == ring ? this : this with { Ring = ring }
           from bays in accepted.Resolved(fitted)
           from sections in bays.Filter(bay => (bay.Shape, bay.Ring, bay.Stilt, bay.Length, bay.Ends) != (accepted.Shape, accepted.Ring, accepted.Stilt, accepted.Length, accepted.Ends))
               .Traverse(bay => Fault.Unless(bay.Length > tolerance && double.IsFinite(bay.Rise), ArchReason.SpanClosed, bay.Length)
                   .Bind(_ => bay.Ring.Traverse(held => bay.Accepted(held, tolerance)).As())).As()
           select accepted;

    private Fin<ArchRing> Accepted(ArchRing ring, double tolerance)
        => from section in SectionOf(ring, tolerance)
           from depth in Fault.Unless(ring.Depth > tolerance && double.IsFinite(ring.Depth), ArchReason.DepthClosed, ring.Depth)
           from orders in Fault.Unless(ring.Orders.ForAll(order => double.IsFinite(order.Kind.Projection) && -(order.Kind.Projection + double.Min(0d, order.Proud)) < order.Depth.IfNone(ring.Depth) - tolerance),
               ArchReason.OrdersDeep, ring.Orders)
           from jambs in Fault.Unless(1d + ring.Splay(ring.Depth) / Length is > 0d and < double.PositiveInfinity && double.IsFinite(ring.Skew(ring.Depth)),
               ArchReason.JambsCross, ring.Depth)
           select section.Ring.Projection == ring.Projection ? ring : ring with { Projection = section.Ring.Projection };

    // --- [CHANGES]

    public Fin<Arch> Deepened(double depth)
        => Fault.Unless(double.IsFinite(depth) && double.Abs(depth) > RhinoMath.ZeroTolerance, ArchReason.DepthClosed, depth)
           .Bind(_ => (this with {
               OutwardDepth = OutwardDepth != (depth < 0d),
               Ring = Ring.Map(ring => ring with { Depth = double.Abs(depth) }),
           }).Accepted());

    public Fin<Arch> Rowed(Arcade row) {
        Arch next = this with { Row = row };
        return row.Rail.IsNone ? next.Accepted() : row.Spans(next, filling: true).Bind(spans => {
            ArchSpan lead = spans[row.Lead];
            return (next with { Span = lead, Wall = lead.Frame.Equals(Span.Frame) ? Wall : None }).Accepted(RhinoMath.ZeroTolerance, Some(spans));
        });
    }

    public Fin<Arch> Moved(Transform motion) => motion.IsIdentity ? this :
        from frame in FrameChange.Of(Span.Frame, motion).MapFail(inner => Fault.Of(
            inner.FoldM(static leaf => Seq(leaf is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Unsupported)).As().Exists(static unsupported => unsupported)
                ? ArchReason.ShapeChanged : ArchReason.FeetMeet, motion, inner: inner))
        let scale = new Vector3d(Unscaled(frame.Scale.X), Unscaled(frame.Scale.Y), Unscaled(frame.Scale.Z))
        let through = double.Abs(scale.Z)
        let skewed = fun((double angle) => scale.X.Equals(through) ? angle : double.Atan2(double.Tan(angle) * scale.X, through))
        from arcade in Fault.Unless(Row.Rail.IsNone || Row.Bays is 1 || (SameScale(scale.X, scale.Y) && SameScale(scale.X, through)),
            ArchReason.ShapeChanged, motion)
        from shape in Stretched(scale.Y / scale.X)
        from span in ArchSpan.Validated(motion * Span.Start, motion * Span.End, frame.Frame.ZAxis)
        from rail in Row.Rail.Traverse(held => held.Moved(motion)).As()
        from bays in Row.Own.IsEmpty ? Seq<Arch>() : Bays
        from own in Row.Own.Zip(bays).Traverse(bay => bay.First.Traverse(held => (held with { Span = bay.Second.Span }).Moved(motion)).As()).As()
        from accepted in (this with {
            Span = span,
            Shape = shape,
            Stilt = Stilt * scale.Y,
            Ring = Ring.Map(ring => ring.Scaled(scale.X, scale.Y, through) with {
                LeftJamb = skewed(ring.LeftJamb),
                RightJamb = skewed(ring.RightJamb),
            }),
            Row = Row with { Piers = Row.Piers.Map(pier => pier * scale.X).Strict(), Rail = rail, Own = own },
            OutwardDepth = OutwardDepth != (scale.Z < 0d),
            Wall = None,
        }).Accepted()
        select accepted;

    private Fin<ArchShape> Stretched(double ratio) {
        ArchType type = Shape.Type;
        bool level = type == ArchType.Flat || (type == ArchType.CamberedJack && Shape.Rise is 0d);
        return SameScale(ratio, 1d) ? Shape : Ring.IsNone && level ? Shape with { Slope = Shape.Slope * ratio }
            : Ring.IsNone && (type == ArchType.Elliptical || type == ArchType.Parabolic || type == ArchType.Semicircular)
                ? Conic(type == ArchType.Semicircular ? ArchType.Elliptical : type, Shape.Rise * ratio)
                : Fault.Of(ArchReason.ShapeChanged, ratio);
    }

    private Fin<ArchShape> Conic(ArchType type, double rise)
        => ArchShape.Of(type, rise, slope: Shape.Slope * (rise / Shape.Rise)).MapFail(inner => Fault.Of(ArchReason.ShapeChanged, rise, inner: inner));

    private static double Unscaled(double scale) => SameScale(double.Abs(scale), 1d) ? double.CopySign(1d, scale) : scale;

    private static bool SameScale(double first, double second)
        => double.Abs(first - second) <= RhinoMath.ZeroTolerance * double.Max(first, second);
}
