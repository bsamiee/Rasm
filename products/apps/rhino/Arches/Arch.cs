using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics.RootFinding;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchSpan {
    public Point3d Start { get; }
    public Point3d End { get; }
    public Vector3d Normal { get; }

    public double Length => Start.DistanceTo(End);

    [IgnoreMember]
    public Plane Frame => field.IsValid ? field : field = Framed(Start, End, Normal);

    private static Vector3d Level(Vector3d along) => Vector3d.CrossProduct(Vector3d.ZAxis, along);

    public Option<Plane> Turning
        => Level(Frame.XAxis) switch {
            var level when !level.IsTiny() => Some(new Plane(Frame.Origin, level, Vector3d.CrossProduct(Frame.XAxis, level))),
            _ => None,
        };

    public Option<double> Tilt => Turning.Map(turning => double.Atan2(Frame.YAxis * turning.YAxis, Frame.YAxis * turning.XAxis));

    public Fin<ArchSpan> Tilted(double angle)
        => Turning.ToFin(Fault.Of(ArchReason.Degenerate, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    // --- [PLAN]

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public Plane Plan(double still) => new(At(still), Level(Frame.XAxis).IsTiny() ? Normal : Vector3d.ZAxis);

    public double Heading => double.Atan2(Frame.XAxis * Plan(0d).YAxis, Frame.XAxis * Plan(0d).XAxis);

    public Fin<ArchSpan> Reaching(double length, double still = 0.5)
        => Fault.Unless(length > RhinoMath.ZeroTolerance && double.IsFinite(length) && double.IsFinite(still), ArchReason.Degenerate, (length, still))
            .Bind(_ => Validated(At(still) - Frame.XAxis * (still * length), At(still) + Frame.XAxis * ((1d - still) * length), Normal));

    public Fin<ArchSpan> Headed(double heading, double still) {
        Transform turn = Transform.Rotation(heading - Heading, Plan(still).ZAxis, At(still));
        return Validated(turn * Start, turn * End, turn * Normal);
    }

    public ArchSpan Reversed => Create(End, Start, -Normal);

    internal Fin<ArchSpan> Along(Line bay) {
        Vector3d direction = bay.UnitTangent;
        Vector3d level = Level(direction);
        Vector3d transported = Transform.Rotation(Frame.XAxis, direction, Point3d.Origin) * Normal;
        return Validated(bay.From, bay.To, transported).Bind(span =>
            Tilt.Filter(_ => !level.IsTiny()).Match(span.Tilted, () => span));
    }

    public static Fin<ArchSpan> Validated(Point3d start, Point3d end, Vector3d normal) => TryCreate(start, end, normal, out ArchSpan? span, out Fault<ArchReason>? fault) ? span : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref Point3d start, ref Point3d end, ref Vector3d normal)
        => (validationError, normal) = Framed(start, end, normal) switch {
            { IsValid: true } frame => (null, frame.ZAxis),
            _ => (Fault.Of(ArchReason.Degenerate, (start, end, normal)), normal),
        };

    private static Plane Framed(Point3d start, Point3d end, Vector3d normal) {
        Vector3d span = end - start;
        double length = span.Length;
        double normalLength = normal.Length;
        Vector3d up = Vector3d.CrossProduct(normal, span);
        double upLength = up.Length;
        return start.IsValid && end.IsValid && normal.IsValid
            && length > RhinoMath.ZeroTolerance && double.IsFinite(length)
            && normalLength > RhinoMath.ZeroTolerance && double.IsFinite(normalLength)
            && upLength > RhinoMath.ZeroTolerance * length * normalLength && double.IsFinite(upLength)
                ? new Plane(new Line(start, end).PointAt(0.5), span, up)
                : Plane.Unset;
    }
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchRail {
    internal Fin<T> Read<T>(Func<Curve, Fin<T>> read) {
        using CommonObject? decoded = CommonObject.FromJSON(_value);
        return decoded is Curve { IsValid: true } curve ? read(curve) : Fault.Of(RhinoReason.Unreadable, nameof(ArchRail));
    }

    public Fin<ArchRail> Moved(Transform motion)
        => Read(curve => Fault.Unless(curve.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(curve)));

    public static Fin<ArchRail> Of(Curve curve)
        => Fault.Unless(curve.IsValid, RhinoReason.Invalid, curve.ObjectType).Bind(_ =>
            Conversions.Present(curve.ToJSON(new SerializationOptions())).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType)));

    // --- [ARCADE]

    public sealed class Division {
        private readonly ArchRail _rail;
        private readonly double _pier;
        private readonly int _count;
        private readonly Line _ends;
        private readonly Option<Arc> _circle;
        private readonly bool _straight;

        private Division(ArchRail rail, Curve curve, double pier, int count) {
            (_rail, _pier, _count) = (rail, pier, count);
            _ends = new(curve.PointAtStart, curve.PointAtEnd);
            _circle = Conversions.Present(curve.TryGetArc(out Arc circle), circle);
            _straight = _circle.IsNone && curve.IsLinear();
        }

        private static int Stride(double pier) => pier > 0d ? 2 : 1;

        private int LastFoot => (_count - 1) * Stride(_pier);

        public static int Capacity(double pier) => 1 + (System.Array.MaxLength - 2) / Stride(pier);

        public static Fin<Division> On(ArchRail rail, double pier, int count)
            => (count, pier) switch {
                ( < 1, _) => Fault.Of(ArchReason.NoArch, count),
                (_, not (>= 0d and < double.PositiveInfinity)) => Fault.Of(ArchReason.Degenerate, pier),
                _ when count > Capacity(pier) => Fault.Of(ArchReason.CurveShort, count),
                _ => rail.Read<Division>(curve => new Division(rail, curve, pier, count)),
            };

        public Fin<Seq<Line>> Bays(double span) {
            Fin<Seq<Line>> Walk(Curve curve)
                => from stations in Walked(curve, span, LastFoot + 1, 4d * _count * RhinoMath.SqrtEpsilon)
                   from whole in Fault.Unless(stations.Count > LastFoot + 1, ArchReason.CurveShort, (span, _pier, _count))
                   select toSeq(Enumerable.Range(0, _count)).Map(bay => Stride(_pier) * bay)
                       .Map(foot => new Line(curve.PointAt(stations[foot]), curve.PointAt(stations[foot + 1]))).Strict();

            return from valid in Fault.Unless(span is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, ArchReason.Degenerate, span)
                   from bays in _count is 1
                       ? Fault.Unless(double.Abs(span - _ends.Length) <= span * RhinoMath.SqrtEpsilon, ArchReason.CurveShort, span).Map(_ => Seq(_ends))
                       : _circle.Match(
                           Some: circle => from width in Angle(span, circle)
                                           from gap in Angle(_pier, circle)
                                           from row in Distributed(width, gap, circle.Angle, at => circle.PointAt(circle.AngleDomain.T0 + at))
                                           select row,
                           None: () => _straight
                               ? Distributed(span, _pier, _ends.Length, distance => _ends.PointAt(distance / _ends.Length))
                               : _rail.Read(Walk))
                   select bays;
        }

        private Fin<Seq<Line>> Distributed(double width, double gap, double reach, Func<double, Point3d> point)
            => Fault.Unless(width * _count + gap * (_count - 1d) <= reach * (1d + RhinoMath.SqrtEpsilon), ArchReason.CurveShort, (width, gap, reach))
                .Map(_ => toSeq(Enumerable.Range(0, _count)).Map(index => {
                    double start = (width + gap) * index;
                    return new Line(point(start), point(double.Min(reach, start + width)));
                }));

        private static Fin<double> Angle(double chord, Arc circle) {
            double ratio = chord / (2d * circle.Radius);
            return Fault.Unless(ratio is >= 0d and <= 1d + RhinoMath.ZeroTolerance, ArchReason.CurveShort, chord)
                .Map(_ => 2d * double.Asin(double.Min(1d, ratio)));
        }

        public Fin<double> Span() {
            Fin<double> Positive(double width) => Fault.Unless(width is > RhinoMath.ZeroTolerance and < double.PositiveInfinity,
                ArchReason.CurveShort, (_pier, _count)).Map(_ => width);

            return (_count, _straight) switch {
                (1, _) => Positive(_ends.Length),
                (_, true) => Positive((_ends.Length - (_count - 1d) * _pier) / _count),
                _ => _circle.Match(Some: circle => from gap in Angle(_pier, circle)
                                                   let opening = (circle.Angle - (_count - 1d) * gap) / _count
                                                   from width in Positive(2d * circle.Radius * double.Sin(opening / 2d))
                                                   select width,
                    None: () => _rail.Read(curve => Positive((curve.GetLength() - (_count - 1d) * _pier) / _count)
                        .Bind(widest => Fitted(curve, widest)))),
            };
        }

        private Fin<double> Fitted(Curve curve, double widest) {
            int last = LastFoot;
            double Overshoot(double span)
                => Walked(curve, span, last, RhinoMath.SqrtEpsilon).ToOption().Bind(stations => stations.At(last))
                    .Map(start => curve.PointAtEnd.DistanceTo(curve.PointAt(start)) - span).IfNone(-span);

            double tolerance = widest * RhinoMath.SqrtEpsilon;
            return Overshoot(widest) >= -tolerance ? widest
                : Brent.TryFindRoot(Overshoot, tolerance, widest, tolerance, 100, out double root) ? root
                : Fault.Of(ArchReason.CurveShort, (_pier, _count));
        }

        private Fin<Seq<double>> Walked(Curve curve, double span, int last, double share)
            => Tolerances.Validated(span * share, RhinoMath.SqrtEpsilon, RhinoMath.DefaultAngleTolerance)
                .Bind(tolerances => new Spacing.Chords(Stride(_pier) is 1 ? [span] : [span, _pier]) { Maximum = last }.On(tolerances, curve));
    }
}

internal sealed record ArchRow(int Bays = 1) {
    public Option<double> Pier { get; init; }
    public Option<ArchRail> Rail { get; init; }

    public Fin<Seq<Plane>> Frames(Arch arch)
        => from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
           from bounded in Fault.Unless(Bays <= arch.RowCapacity, ArchReason.TooManyBays, Bays)
           from pier in Fault.Unless(arch.Pier is >= 0d and < double.PositiveInfinity, ArchReason.Degenerate, arch.Pier)
           from frames in Rail.Match<Fin<Seq<Plane>>>(
               Some: rail => ArchRail.Division.On(rail, arch.Pier, Bays).Bind(row => row.Bays(arch.Length))
                   .Bind(bays => bays.Traverse(bay => arch.Span.Along(bay).Map(static span => span.Frame)).As()),
               None: () => toSeq(Enumerable.Range(0, Bays)).Map(bay => arch.Span.Frame with {
                   Origin = arch.Span.Frame.PointAt(bay * (arch.Length + arch.Pier), 0d),
               }).Traverse(frame => Fault.Unless(frame.IsValid, ArchReason.Degenerate, frame).Map(_ => frame)).As())
           select frames;
}

internal sealed record ArchWallStation(double Across, double CrestElevation, double Depth);

internal sealed record ArchWall(double Top, double Depth) {
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Guid Source { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Option<double> CrestElevation { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<ArchWallStation> Stations { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Option<ArchWall>> Bays { get; init; }

    public Option<ArchWall> AtBay(int index) => Bays.IsEmpty ? Some(this) : Bays.At(index).Bind(identity);
}

internal sealed record Arch(ArchShape Shape, ArchSpan Span) {
    public double Stilt { get; init; }
    public Option<ArchRing> Ring { get; init; }
    public ArchRow Row { get; init; } = new();
    public Option<ArchWall> Wall { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Guid> OpeningSources { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool OutwardDepth { get; init; }

    // --- [PLACE]

    [JsonIgnore]
    public double Length => Span.Length;

    [JsonIgnore]
    public double Rise => Shape.Rise * Length;

    [JsonIgnore]
    public Vector3d Up => Span.Frame.YAxis * double.CopySign(1d, Shape.Rise);

    [JsonIgnore]
    public Vector3d Inward => OutwardDepth ? Span.Frame.ZAxis : -Span.Frame.ZAxis;

    [JsonIgnore]
    public Plane Facing => new(Span.Frame.Origin + Up * Stilt, Span.Frame.XAxis, Up);

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, double Span), RingSection> s_sections =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, double Span), RingSection>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    [JsonIgnore]
    public Option<RingSection> Section => Ring.Map(SectionOf);

    internal Seq<System.Numerics.Complex> OpeningRoof => Section.Map(static section => section.Roof).IfNone(() => Shape.Profile.Line.Sampled());

    private RingSection SectionOf(ArchRing ring)
        => s_sections.GetOrAdd((Shape, ring.Facing(), Length), static key => {
            double scale = 1d / key.Span;
            return new RingSection(key.Shape, key.Ring.Scaled(scale, scale, scale));
        });

    [JsonIgnore]
    public Point3d Top => Facing.PointAt(0d, Shape.Profile.Rise * Length);

    [JsonIgnore]
    public Option<double> Above => Wall.Map(wall => (wall.Top - Stilt) / Length);

    [JsonIgnore]
    public bool Plumb => Up.IsParallelTo(Vector3d.ZAxis) is not 0;

    private static readonly ConditionalWeakTable<Arch, Lazy<Fin<Seq<Arch>>>> s_stood = [];

    internal Fin<Seq<Arch>> Bays
        => Row is { Bays: 1, Rail.IsNone: true } ? Seq(this)
            : s_stood.GetValue(this, static arch => new(() => arch.Row.Frames(arch).Bind(frames => frames.Map((frame, index) =>
                ArchSpan.Validated(frame.PointAt(-arch.Length / 2d, 0d), frame.PointAt(arch.Length / 2d, 0d), frame.ZAxis)
                    .Map(span => arch with { Span = span, Row = new(), Wall = arch.Wall.Bind(wall => wall.AtBay(index)) }))
                .Traverse(identity).As()))).Value;

    internal Seq<Arch> Stood => Bays.IfFail(Seq(this));

    private static readonly ConditionalWeakTable<Arch, Lazy<Seq<Point3d>>> s_contours = [];

    private static readonly ICache<(ArchShape Shape, Option<RingSection> Section, double Floor), Seq<System.Numerics.Complex>> s_envelopes =
        new ConcurrentLruBuilder<(ArchShape, Option<RingSection>, double), Seq<System.Numerics.Complex>>().WithCapacity(128).WithAtomicGetOrAdd().Build();

    [JsonIgnore]
    public Seq<Point3d> Contour
        => s_contours.GetValue(this, static arch => new(() => arch.At(s_envelopes.GetOrAdd((arch.Shape, arch.Section, -arch.Stilt / arch.Length),
            static key => key.Section.Map(section => section.Outline(key.Floor)).IfNone(() => {
                Seq<System.Numerics.Complex> line = key.Shape.Profile.Line.Sampled();
                System.Numerics.Complex floor = new(0d, key.Floor);
                return key.Floor < 0d ? (Strokes.Foot + floor).Cons(line).Add(floor - Strokes.Foot) : line;
            })))).Value;

    public Point3d At(System.Numerics.Complex at) => Facing.PointAt(at.Real * Length, at.Imaginary * Length);

    public Seq<Point3d> At(Seq<System.Numerics.Complex> points) {
        (Plane frame, double length) = (Facing, Length);
        return points.Map(point => frame.PointAt(point.Real * length, point.Imaginary * length)).Strict();
    }

    public double Widened(double depth) => 1d + Ring.Map(ring => ring.Splay(depth)).IfNone(0d) / Length;

    public Transform Deep(double depth, bool belowSpringing = false) {
        double widening = Widened(depth);
        Vector3d shift = Inward * depth + Span.Frame.XAxis * Ring.Map(ring => ring.Skew(depth)).IfNone(0d);
        return Transform.Translation(shift) * Transform.Scale(Facing, widening, belowSpringing ? 1d : widening, 1d);
    }

    public Func<Point3d, Point3d> AtDepth(double depth) {
        Plane frame = Facing;
        (Transform crown, Transform jamb) = (Deep(depth), Deep(depth, belowSpringing: true));
        return point => ((point - frame.Origin) * frame.YAxis < 0d ? jamb : crown) * point;
    }

    [JsonIgnore]
    public double Pier => Row.Pier.IfNone(() => 2d * Ring.Map(static ring => ring.Foot).IfNone(0d));

    [JsonIgnore]
    public int RowCapacity => int.Max(1, ArchRing.MaximumStones * ArchRing.MaximumStones /
        int.Max(int.Max(1, Shape.Profile.Arcs.Count), Ring.Map(ring => int.Clamp(ring.Count, 1, ArchRing.MaximumStones)
            + (Stilt > 0d ? 2 * ArchRing.MaximumStones : 0)).IfNone(1)));

    // --- [ACCEPTANCE]

    public Fin<Arch> Accepted(double tolerance = RhinoMath.ZeroTolerance)
        => from span in Fault.Unless(Length > tolerance && double.IsFinite(Rise), ArchReason.SpanClosed, Length)
           from springing in Fault.Unless(Stilt is >= 0d and < double.PositiveInfinity, ArchReason.SpringingSunk, Stilt)
           from wall in Fault.Unless(Wall.ForAll(static held => double.IsFinite(held.Top) && held.Depth is > 0d and < double.PositiveInfinity
               && held.CrestElevation.ForAll(double.IsFinite)),
               ArchReason.Degenerate, Wall)
           from pier in Fault.Unless(Pier is >= 0d and < double.PositiveInfinity, ArchReason.Degenerate, Pier)
           from ring in Ring.Traverse(held => Accepted(held, tolerance)).As()
           let accepted = Ring == ring ? this : this with { Ring = ring }
           from bays in accepted.Bays
           select accepted;

    private Fin<ArchRing> Accepted(ArchRing ring, double tolerance) {
        double thickest = Shape.Profile.Thickest * Length;
        return from width in Fault.Unless(ring.Crown > tolerance && ring.Crown <= thickest && ring.Foot <= thickest && double.IsFinite(ring.Foot),
                   ArchReason.HollowPassed, (ring.Crown, ring.Foot))
               from taper in Fault.Unless(ring.Taper >= 0.25, ArchReason.FootBreaks, ring.Foot)
               from camber in Fault.Unless(Shape.Type.Focus.IsNone || ring.Crown > double.Abs(Rise), ArchReason.CamberExposed, ring.Crown)
               from depth in Fault.Unless(ring.Depth > tolerance && double.IsFinite(ring.Depth), ArchReason.DepthClosed, ring.Depth)
               from jambs in Fault.Unless(1d + ring.Splay(ring.Depth) / Length is > 0d and < double.PositiveInfinity && double.IsFinite(ring.Skew(ring.Depth)),
                   ArchReason.JambsCross, ring.Depth)
               from count in Fault.Unless(ring.Count >= (ring.Keystone ? 3 : 1) && ring.Count <= ArchRing.MaximumStones,
                   ring.Keystone ? ArchReason.KeystoneAlone : ArchReason.StonesThin, ring.Count)
               from key in Fault.Unless(ring.KeyProjection is >= 0d and < double.PositiveInfinity && (!ring.Keystone || ring.KeyWidth is >= 0.5 and <= 2d),
                   ArchReason.KeystoneWide, (ring.KeyWidth, ring.KeyProjection))
               from slope in Fault.Unless(Shape.Type.Focus.IsNone || ring.Slope is > 0d and < double.Pi / 2d, ArchReason.AbutmentFlat, ring.Slope)
               from gap in Fault.Unless(ring.Joint is >= 0d and < double.PositiveInfinity, ArchReason.JointsWide, ring.Joint)
               from pier in Fault.Unless(Row.Bays == 1 || Pier >= 2d * ring.Foot, ArchReason.RingsOverlap, Pier)
               let section = SectionOf(ring)
               from beds in Fault.Unless(section.Stones.ForAll(stone => stone.To > stone.From), ArchReason.JointsWide, ring.Joint)
               select section.Ring.Projection == ring.Projection ? ring : ring with { Projection = section.Ring.Projection };
    }

    // --- [CHANGES]

    public Fin<Arch> Deepened(double depth)
        => from valid in Fault.Unless(double.IsFinite(depth) && double.Abs(depth) > RhinoMath.ZeroTolerance, ArchReason.DepthClosed, depth)
           from accepted in (this with {
               OutwardDepth = OutwardDepth != (depth < 0d),
               Ring = Ring.Map(ring => ring with { Depth = double.Abs(depth) }),
           }).Accepted()
           select accepted;

    public Fin<Arch> Rowed(ArchRow row) {
        Arch next = this with { Row = row };
        return Fault.Unless(row.Bays > 0, ArchReason.NoArch, row.Bays)
            .Bind(_ => Fault.Unless(row.Bays <= next.RowCapacity, ArchReason.TooManyBays, row.Bays)).Bind(valid => row.Rail.Match(
            Some: rail => from division in ArchRail.Division.On(rail, next.Pier, row.Bays)
                          from bays in division.Span().Bind(division.Bays)
                          from placed in Span.Along(bays[0])
                          select next with { Span = placed, Wall = placed.Frame.Equals(Span.Frame) ? Wall : None },
            None: () => Fin.Succ(next))).Bind(static held => held.Accepted());
    }

    public Fin<Arch> Moved(Transform motion) => motion.IsIdentity ? this :
        from frame in FrameChange.Of(Span.Frame, motion).MapFail(inner => Fault.Of(
            inner is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Unsupported ? ArchReason.ShapeChanged : ArchReason.Degenerate, motion, inner: inner))
        let scale = frame.Scale
        let through = double.Abs(scale.Z)
        from arcade in Fault.Unless(Row.Rail.IsNone || Row.Bays == 1 || (SameScale(scale.X, scale.Y) && SameScale(scale.X, through)),
            ArchReason.ShapeChanged, motion)
        from shape in Stretched(scale.Y / scale.X)
        from span in ArchSpan.Validated(motion * Span.Start, motion * Span.End, frame.Frame.ZAxis)
        from rail in Row.Rail.Traverse(held => held.Moved(motion)).As()
        from accepted in (this with {
            Span = span,
            Shape = shape,
            Stilt = Stilt * scale.Y,
            Ring = Ring.Map(ring => ring.Scaled(scale.X, scale.Y, through) with {
                LeftJamb = double.Atan2(double.Tan(ring.LeftJamb) * scale.X, through),
                RightJamb = double.Atan2(double.Tan(ring.RightJamb) * scale.X, through),
            }),
            Row = Row with { Pier = Row.Pier.Map(pier => pier * scale.X), Rail = rail },
            OutwardDepth = OutwardDepth != (scale.Z < 0d),
            Wall = None,
        }).Accepted()
        select accepted;

    private Fin<ArchShape> Stretched(double ratio)
        => (SameScale(ratio, 1d), Ring.IsSome, Shape.Type) switch {
            (true, _, _) => Shape,
            (_, false, var type) when type == ArchType.Flat || (type == ArchType.CamberedJack && Shape.Rise == 0d) => Shape,
            (_, false, var type) when type == ArchType.Elliptical || type == ArchType.Parabolic || type == ArchType.Semicircular =>
                Conic(type == ArchType.Semicircular ? ArchType.Elliptical : type, Shape.Rise * ratio),
            _ => Fault.Of(ArchReason.ShapeChanged, ratio),
        };

    private Fin<ArchShape> Conic(ArchType type, double rise)
        => Fault.Unless(double.IsFinite(rise), ArchReason.ShapeChanged, rise)
            .Map(_ => new ArchShape(type, Shape.Crown, Shape.Lobes, rise))
            .Bind(stretched => Fault.Unless(SameScale(double.Abs(rise), stretched.Profile.Rise), ArchReason.ShapeChanged, rise).Map(_ => stretched));

    private static bool SameScale(double first, double second)
        => double.Abs(first - second) <= RhinoMath.ZeroTolerance * double.Max(first, second);

    // --- [DOCUMENTS]

    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec.Json<Arch>(nameof(Arch), version: 2),
        static (conditions, arch) => IO.lift(() => arch.Accepted(conditions.Tolerances.Absolute)).Bind(accepted => ArchGeometry.Run(conditions, accepted)),
        static (arch, motion) => arch.Moved(motion)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchSolidObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Accept = Some<Func<Conditions, Arch, Fin<Arch>>>(static (conditions, arch) => arch.Accepted(conditions.Tolerances.Absolute)),
        Parts = Some<Func<Conditions, Arch, IO<Seq<GeometryBase>>>>(static (conditions, arch) => arch.Ring.IsSome
            ? ArchGeometry.Run(conditions, arch).Map(static solid => Seq(solid))
            : ArchGeometry.Soffits(conditions, arch).Map(static row => row.Values.Map(static GeometryBase (curve) => curve).Strict())),
        Description = ("arch", "arches"),
    };

    public static IO<Seq<(RhinoObject Object, Arch Arch)>> Found(RhinoDoc doc)
        => Found(doc, static _ => true);

    internal static IO<Seq<(RhinoObject Object, Arch Arch)>> Found(RhinoDoc doc, Func<RhinoObject, bool> offered)
        => IO.lift(() => toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Curve | ObjectType.Brep }))
            .Filter(Definition.HasState)
            .Filter(offered).Choose(static found => Definition.State(found).ToOption().Map(arch => (found, arch))).Strict()).OnMainThread;
}

internal sealed record ArchDraft(ArchSpan Span, Func<Arch, Arch> Dressed, Option<Vector3d> Eye) {
    public Seq<Point3d> Picks { get; init; }
    public bool Named { get; init; }
    public bool Centered { get; init; }
    public bool Turned { get; init; }
    public bool AlongFace { get; init; }

    public bool Faces(ArchSpan span) => Eye.ForAll(eye => span.Normal * eye <= 0d);
}

internal sealed record ProfileMenu(ArchFamily Family, Option<Guid> Viewport = default, int Row = 0);

internal sealed record ArchState(Arch Arch, Seq<Arch> Beside, double Metres, Arch Placed) {
    public ArchState(Arch arch, Seq<Arch> beside, double metres) : this(arch, beside, metres, arch) { }

    public Guid Owner { get; private init; }
    public bool Touched { get; init; } = true;
    public Option<ArchDraft> Draft { get; init; }

    [Display(Name = "Thrust line")]
    public bool Thrust { get; init; }
    public Option<ProfileMenu> Menu { get; init; }
    public Option<(Guid Owner, ArchFamily Family)> Primary { get; init; }
    public ArchIncrements Increments { get; init; } = ArchIncrements.Current;

    // --- [VALUES]

    public double Rise => Arch.Rise;
    public double Span => Arch.Length;
    public double Heading => Arch.Span.Heading;
    public double Tilt => Arch.Span.Tilt.IfNone(0d);
    public double Ring => Arch.Ring.Map(static ring => ring.Crown).IfNone(0d);
    public double Depth => Arch.Ring.Map(static ring => ring.Depth).IfNone(0d);
    public int Bays => Arch.Row.Bays;
    public double Pier => Arch.Pier;
    public ArchType Type => Arch.Shape.Type;
    public ArchCrown Crown => Arch.Shape.Crown;
    public int Lobes => Arch.Shape.Lobes;
    public ArchFamily Family => Menu.Map(static menu => menu.Family).IfNone(Arch.Shape.Type.Family);

    public double Metre => 1d / Metres;

    private bool Named => Draft.Exists(static draft => draft.Named);

    public Option<Scale> Reach => Named ? Type.Own : Type.Reach;

    public ArchRing Stone => Arch.Ring.IfNone(() => Walled(ArchRing.Shares(Arch.Shape).Sized(Span, Metres)));

    public ArchRing Walled(ArchRing ring) => ring with { Depth = Arch.Wall.Map(static wall => wall.Depth).IfNone(ring.Depth) };

    public Option<Arch> Other(Landmark mark) => mark.Of.Bind(static key => key is Key.Ordinal { Index: var index } ? Some((int)index) : None).Bind(index => Beside.At(index));

    // --- [CHANGES]

    public ArchState With(Arch arch) => this with { Arch = arch, Menu = None };

    public Fin<ArchState> Fitted(Arch arch)
        => (arch.Row.Rail.IsSome && (arch.Length, arch.Pier) != (Span, Pier) ? arch.Rowed(arch.Row) : Fin.Succ(arch))
            .Bind(held => (Draft.IsNone && (!held.Span.Frame.Equals(Arch.Span.Frame) || held.Up != Arch.Up || held.Inward != Arch.Inward)
                ? held with { Wall = None } : held).Accepted()).Map(With);

    public Fin<ArchState> Shaped(ArchShape shape) => Fitted(Arch with { Shape = shape });

    public Fin<ArchState> Risen(double rise)
        => !double.IsFinite(rise) ? Fault.Of(ArchReason.Degenerate, rise) : Reach.IsSome || Arch.Shape.Rise is 0d
            ? Shaped(Named ? new ArchShape(Type, Crown, Lobes, rise / Span) : Arch.Shape.Risen(rise / Span))
            : Arch.Span.Reaching(double.Abs(rise / Arch.Shape.Rise)).Bind(span => Fitted(Arch with { Span = span, Shape = Arch.Shape.Oriented(rise) }));

    public bool Turned => Draft.Exists(static draft => draft.Turned);

    public Fin<ArchState> Spanned(double still, Func<ArchSpan, double, Fin<ArchSpan>> change)
        => change(Draft.Map(static draft => draft.Span).IfNone(Arch.Span), Turned ? 1d - still : still).Bind(span => Draft.Match(
            Some: draft => {
                bool faces = draft.Faces(span);
                ArchSpan held = faces ? span : span.Reversed;
                return draft.Dressed(Arch with { Span = held }).Accepted().Map(next => With(next) with {
                    Draft = draft with { Span = held, Turned = faces ? draft.Turned : !draft.Turned },
                });
            },
            None: () => Fitted(Arch with { Span = span })));

    // --- [DOCUMENTS]

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<HashSet<Guid>>> s_pinned = [];

    internal static Atom<HashSet<Guid>> Pinned(RhinoDoc doc) => s_pinned.GetValue(doc, static _ => Atom(HashSet<Guid>()));

    public static StateSource<ArchState> Selected(RhinoDoc doc, Option<Guid> touched = default) {
        Atom<HashSet<Guid>> pinned = Pinned(doc);
        StateSource<(Guid Owner, Arch State)> raw = Arch.Definition.Owned(doc, touched);
        (Guid Owner, Arch State) Current((Guid Owner, Arch State) row) => (row.Owner, WallOpening.Current(doc, row.Owner, row.State));
        StateSource<(Guid Owner, Arch State)> arches = raw with {
            Read = raw.Read.Bind(rows => IO.lift(() => rows.Map(Current).Strict()).OnMainThread),
            Write = commit => raw.Write(commit with {
                Change = row => {
                    (Guid Owner, Arch State) current = Current(row);
                    return commit.Change(current).Map(next => next == current ? row : next);
                }
            }),
        };
        HostEvent<Unit> nearby = (HostEvent.Of(Index(doc)).Signal() + ArchIncrements.Changed
            + DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.UnitsChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal()).PerTurn().Signal();
        IO<Seq<Guid>> scope = touched.Match(Some: static id => IO.pure(Seq(id)), None: () => arches.Read.Map(static rows => rows.Map(static row => row.Owner)));
        StateSource<bool> thrust = new(
            scope.Map(ids => Seq(ids.Exists(pinned.Value.Contains))),
            HostEvent.Of(pinned).Signal().Feed,
            commit => from ids in scope
                      from visible in IO.lift(commit.Change(ids.Exists(pinned.Value.Contains)))
                      from changed in pinned.SwapIO(current => visible ? current.AddRange(ids) : current.RemoveRange(ids))
                      select unit);
        return StateSource.Join(
            StateSource.Join(arches, thrust, StateSource.Held(Option<ProfileMenu>.None),
                static (owned, shown, menu) => (Owned: owned, Thrust: shown, Menu: menu), static held => held),
            new StateReading<(Seq<Arch> All, double Metres, Option<(Guid Owner, ArchFamily Family)> Primary)>(Read(doc), nearby.Feed),
            (one, read) => new ArchState(one.Owned.State, Nearest(one.Owned.State, read.All), read.Metres) {
                Owner = one.Owned.Owner, Touched = touched.ForAll(one.Owned.Owner.Equals), Thrust = one.Thrust, Menu = one.Menu,
                Primary = read.Primary, Increments = ArchIncrements.Current,
            },
            static state => ((state.Owner, state.Arch), state.Thrust, state.Menu));
    }

    public static Seq<Arch> Nearest(Arch arch, Seq<Arch> all) {
        Point3d at = arch.Span.Frame.Origin;
        double Distance(Arch other) {
            Line baseline = new(other.Span.Start, other.Span.End);
            return baseline.ClosestPoint(at, limitToFiniteSegment: true).DistanceToSquared(at);
        }
        return toSeq(all.Choose(other => Optional(other.Stood.MinBy(Distance))).OrderBy(Distance).Take(4)).Strict();
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<HashMap<Guid, Arch>>>> s_index = [];

    private static Atom<Option<HashMap<Guid, Arch>>> Index(RhinoDoc doc)
        => s_index.GetValue(doc, static _ => Atom(Option<HashMap<Guid, Arch>>.None));

    internal static IO<Unit> Follow(RhinoDoc doc) {
        Atom<Option<HashMap<Guid, Arch>>> index = Index(doc);
        HostEvent<Guid> objects = (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectUndeleted.In(doc) + DocumentEvents.ObjectDeleted.In(doc))
            .Choose(static args => Some(args.ObjectId));
        HostEvent<Guid> edits = DocumentEvents.ObjectReplaced.In(doc).Choose(static replaced => Some(replaced.Deleted.Id))
            + DocumentEvents.UserDataTransformed.In(doc).Choose(static transformed => Some(transformed.Owner.Id));
        return from observations in (objects + edits).Within(id =>
                   from owner in IO.lift(() => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted))
                   let state = owner.Filter(Arch.Definition.HasState).Bind(static found => Arch.Definition.State(found).ToOption())
                   from updated in index.SwapMaybeIO(prior =>
                       from rows in prior
                       let next = state.Match(arch => rows.AddOrUpdate(id, arch), () => rows.Remove(id))
                       where rows != next
                       select Some(next))
                   select unit)
               from loaded in Arch.Found(doc)
               from indexed in index.SwapIO(_ => Some(toHashMap(loaded.Map(static row => (row.Object.Id, row.Arch)))))
               select unit;
    }

    public static IO<(Seq<Arch> All, double Metres, Option<(Guid Owner, ArchFamily Family)> Primary)> Read(RhinoDoc doc, bool includeSelected = false)
        => (from view in IO.lift(() => Optional(doc.Views.ActiveView))
            from viewport in view.Traverse(active => Scopes.Acquired(Calls.Of(() => active.ActiveViewport))).As()
            from all in Index(doc).Value.Match(
                Some: rows => IO.lift(() => toSeq(rows.AsIterable()).Choose(row => Optional(doc.Objects.FindId(row.Key))
                    .Filter(static found => !found.IsDeleted && !Arch.Definition.IsDetached(found)).Map(found => (Object: found, Arch: row.Value))).Strict()),
                None: () => Arch.Found(doc))
            let selected = all.Filter(static row => row.Object.IsSelected(checkSubObjects: false) is not 0)
            let neighbours = all.Filter(row => (includeSelected || row.Object.IsSelected(checkSubObjects: false) is 0)
                && viewport.ForAll(seen => seen.IsVisible(row.Object.Geometry.GetBoundingBox(accurate: false))
                    || Arch.Definition.ObjectIds(row.Object).Tail.Exists(id => doc.Objects.FindId(id) is { } member && seen.IsVisible(member.Geometry.GetBoundingBox(accurate: false)))))
            select (
                All: neighbours.Map(row => WallOpening.Current(doc, row.Object.Id, row.Arch)).Strict(),
                Metres: LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters),
                Primary: selected.Head.Map(static row => (row.Object.Id, row.Arch.Shape.Type.Family)))).Bracket().OnMainThread;

}

// --- [SERVICES] ------------------------------------------------------------------------

[Guid("0328037c-264c-4563-9343-08d885e7d8ac")]
internal sealed class ArchCurveObject : DefinedCurveObject<ArchCurveObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchCurveObject() { }

    public ArchCurveObject(Curve curve) : base(curve) { }

    public static CustomObjectDefinition<Arch> Definition => Arch.Definition;
}

[Guid("8fd97f96-9558-4296-9895-fd0f5c6f56c2")]
internal sealed class ArchSolidObject : DefinedBrepObject<ArchSolidObject, Arch>, IDefined<CustomObjectDefinition<Arch>> {
    public ArchSolidObject() { }

    public ArchSolidObject(Brep brep) : base(brep) { }

    public static CustomObjectDefinition<Arch> Definition => Arch.Definition;
}
