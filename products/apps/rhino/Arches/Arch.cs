using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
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

    public Option<Plane> Turning
        => Vector3d.CrossProduct(Vector3d.ZAxis, Frame.XAxis) switch {
            var level when !level.IsTiny() => Some(new Plane(Frame.Origin, level, Vector3d.CrossProduct(Frame.XAxis, level))),
            _ => None,
        };

    public Option<double> Tilt => Turning.Map(turning => double.Atan2(Frame.YAxis * turning.YAxis, Frame.YAxis * turning.XAxis));

    public Fin<ArchSpan> Tilted(double angle)
        => Turning.ToFin(Fault.Of(ArchReason.Degenerate, angle))
            .Bind(turning => Validated(Start, End, Vector3d.CrossProduct(Frame.XAxis, turning.XAxis * double.Cos(angle) + turning.YAxis * double.Sin(angle))));

    // --- [PLAN]

    public Point3d At(double share) => new Line(Start, End).PointAt(share);

    public Plane Plan(double still) => new(At(still), double.Abs(Frame.XAxis.Z) < RhinoMath.SqrtEpsilon ? Vector3d.ZAxis : Normal);

    public double Heading => double.Atan2(Frame.XAxis * Plan(0d).YAxis, Frame.XAxis * Plan(0d).XAxis);

    public Fin<ArchSpan> Reaching(double length, double still = 0.5)
        => Fault.Unless(length > RhinoMath.ZeroTolerance && double.IsFinite(length) && double.IsFinite(still), ArchReason.Degenerate, (length, still))
            .Bind(_ => Validated(At(still) - Frame.XAxis * (still * length), At(still) + Frame.XAxis * ((1d - still) * length), Normal));

    public Fin<ArchSpan> Headed(double heading, double still) {
        Transform turn = Transform.Rotation(heading - Heading, Plan(still).ZAxis, At(still));
        return Validated(turn * Start, turn * End, turn * Normal);
    }

    public ArchSpan Reversed => Create(End, Start, -Normal);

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
    [IgnoreMember]
    private Curve? Decoded => field ??= CommonObject.FromJSON(_value) as Curve;

    private Fin<Curve> Curve => Optional(Decoded).ToFin(Fault.Of(RhinoReason.Unreadable, nameof(ArchRail)));

    public Fin<ArchRail> Moved(Transform motion)
        => Curve.Bind(curve => {
            using Curve copy = curve.DuplicateCurve();
            return Fault.Unless(copy.Transform(motion), RhinoReason.Declined, motion).Bind(_ => Of(copy));
        });

    public static Fin<ArchRail> Of(Curve curve)
        => Optional(curve.ToJSON(new SerializationOptions())).Filter(static text => text.Length > 0).Map(Create).ToFin(Fault.Of(RhinoReason.Unwritable, curve.ObjectType));

    // --- [ARCADE]

    public sealed class Division {
        private readonly Curve _curve;
        private readonly double _pier;
        private readonly int _count;
        private readonly Line _ends;
        private readonly Option<Arc> _circle;
        private readonly bool _straight;

        private Division(Curve curve, double pier, int count) {
            (_curve, _pier, _count) = (curve, pier, count);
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
                _ => rail.Curve.Map(curve => new Division(curve, pier, count)),
            };

        public Fin<Seq<Line>> Bays(double span) {
            Fin<Seq<Line>> Walk()
                => from stations in Walked(span, LastFoot + 1, 4d * _count * RhinoMath.SqrtEpsilon)
                   from whole in Fault.Unless(stations.Count > LastFoot + 1, ArchReason.CurveShort, (span, _pier, _count))
                   select toSeq(Enumerable.Range(0, _count)).Map(bay => Stride(_pier) * bay)
                       .Map(foot => new Line(_curve.PointAt(stations[foot]), _curve.PointAt(stations[foot + 1]))).Strict();

            return from valid in Fault.Unless(span is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, ArchReason.Degenerate, span)
                   from bays in _count is 1
                       ? Fault.Unless(double.Abs(span - _ends.Length) <= span * RhinoMath.SqrtEpsilon, ArchReason.CurveShort, span).Map(_ => Seq(_ends))
                       : _circle.Match(
                           Some: circle => Distributed(Angle(span, circle), Angle(_pier, circle), circle.Angle,
                               at => circle.PointAt(circle.AngleDomain.T0 + at)),
                           None: () => _straight
                               ? Distributed(span, _pier, _ends.Length, distance => _ends.PointAt(distance / _ends.Length))
                               : Walk())
                   select bays;
        }

        private Fin<Seq<Line>> Distributed(double width, double gap, double reach, Func<double, Point3d> point)
            => Fault.Unless(width * _count + gap * (_count - 1d) <= reach * (1d + RhinoMath.SqrtEpsilon), ArchReason.CurveShort, (width, gap, reach))
                .Map(_ => toSeq(Enumerable.Range(0, _count)).Map(index => {
                    double start = (width + gap) * index;
                    return new Line(point(start), point(double.Min(reach, start + width)));
                }));

        private static double Angle(double chord, Arc circle) => 2d * double.Asin(chord / (2d * circle.Radius));

        public Fin<double> Span() {
            int last = LastFoot;
            double Overshoot(double span)
                => Walked(span, last, RhinoMath.SqrtEpsilon).ToOption().Bind(stations => stations.At(last))
                    .Map(start => _curve.PointAtEnd.DistanceTo(_curve.PointAt(start)) - span).IfNone(-span);

            double widest = (_count, _straight) switch {
                (1, _) => _ends.Length,
                (_, true) => (_ends.Length - (_count - 1d) * _pier) / _count,
                _ => _circle.Map(circle => {
                    double opening = (circle.Angle - (_count - 1d) * Angle(_pier, circle)) / _count;
                    return opening > 0d ? 2d * circle.Radius * double.Sin(opening / 2d) : 0d;
                }).IfNone(() => (_curve.GetLength() - (_count - 1d) * _pier) / _count),
            };
            double tolerance = widest * RhinoMath.SqrtEpsilon;
            return widest switch {
                not (> RhinoMath.ZeroTolerance and < double.PositiveInfinity) => Fault.Of(ArchReason.CurveShort, (_pier, _count)),
                _ when _count is 1 || _straight || _circle.IsSome || Overshoot(widest) >= -tolerance => widest,
                _ when Brent.TryFindRoot(Overshoot, tolerance, widest, tolerance, 100, out double root) => root,
                _ => Fault.Of(ArchReason.CurveShort, (_pier, _count)),
            };
        }

        private Fin<Seq<double>> Walked(double span, int last, double share)
            => Tolerances.Validated(span * share, RhinoMath.SqrtEpsilon, RhinoMath.DefaultAngleTolerance)
                .Bind(tolerances => new Spacing.Chords(Stride(_pier) is 1 ? [span] : [span, _pier]) { Maximum = last }.On(tolerances, _curve));
    }
}

internal sealed record ArchRow(int Bays = 1) {
    public Option<double> Pier { get; init; }
    public Option<ArchRail> Rail { get; init; }

    public Fin<Seq<Plane>> Frames(Arch arch)
        => from valid in Fault.Unless(Bays > 0, ArchReason.NoArch, Bays)
           from pier in Fault.Unless(arch.Pier is >= 0d and < double.PositiveInfinity, ArchReason.Degenerate, arch.Pier)
           from frames in Rail.Match<Fin<Seq<Plane>>>(
               Some: rail => ArchRail.Division.On(rail, arch.Pier, Bays).Bind(row => row.Bays(arch.Length))
                   .Bind(bays => bays.Traverse(bay => ArchSpan.Validated(bay.From, bay.To, Vector3d.CrossProduct(bay.Direction, arch.Span.Frame.YAxis))
                       .Map(static span => span.Frame)).As()),
               None: () => toSeq(Enumerable.Range(0, Bays)).Map(bay => arch.Span.Frame with {
                   Origin = arch.Span.Frame.PointAt(bay * (arch.Length + arch.Pier), 0d),
               }))
           select frames;
}

internal sealed record ArchWall(double Top, double Depth) {
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Guid Source { get; init; }
}

internal sealed record Arch(ArchShape Shape, ArchSpan Span) {
    public double Stilt { get; init; }
    public Option<ArchRing> Ring { get; init; }
    public ArchRow Row { get; init; } = new();
    public Option<ArchWall> Wall { get; init; }

    // --- [PLACE]

    [JsonIgnore]
    public double Length => Span.Length;

    [JsonIgnore]
    public double Rise => Shape.Rise * Length;

    [JsonIgnore]
    public Vector3d Up => Span.Frame.YAxis * double.CopySign(1d, Shape.Rise);

    [JsonIgnore]
    public Vector3d Inward => -Span.Frame.ZAxis;

    [JsonIgnore]
    public Plane Facing => new(Span.Frame.Origin + Up * Stilt, Span.Frame.XAxis, Up);

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, double Span), RingSection> s_sections =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, double Span), RingSection>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    [JsonIgnore]
    public Option<RingSection> Section
        => Ring.Map(ring => s_sections.GetOrAdd((Shape, ring.Facing(), Length), static key => {
            double scale = 1d / key.Span;
            double limit = key.Shape.Profile.Thickest;
            double crown = double.Min(key.Ring.Crown * scale, limit);
            double foot = double.Min(key.Ring.Foot * scale, limit);
            return new RingSection(key.Shape, key.Ring.Scaled(scale, scale, scale) with { Crown = crown, Foot = foot });
        }));

    [JsonIgnore]
    public Point3d Top => Facing.PointAt(0d, Shape.Profile.Rise * Length);

    [JsonIgnore]
    public Option<double> Above => Wall.Map(wall => (wall.Top - Stilt) / Length);

    [JsonIgnore]
    public bool Plumb => Up.IsParallelTo(Vector3d.ZAxis) is not 0;

    private static readonly ConditionalWeakTable<Arch, Lazy<Fin<Seq<Plane>>>> s_frames = [];

    internal Fin<Seq<Plane>> Frames => s_frames.GetValue(this, static arch => new(() => arch.Row.Frames(arch))).Value;

    private static readonly ConditionalWeakTable<Arch, Lazy<Fin<Seq<Arch>>>> s_stood = [];

    internal Fin<Seq<Arch>> Bays
        => Row is { Bays: 1, Rail.IsNone: true } ? Seq(this)
            : s_stood.GetValue(this, static arch => new(() => arch.Frames.Map(frames => frames.Map(frame => arch with {
                Span = ArchSpan.Create(frame.PointAt(-arch.Length / 2d, 0d), frame.PointAt(arch.Length / 2d, 0d), frame.ZAxis),
                Row = new(),
            })))).Value;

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

    public PolylineCurve Drawn(Seq<System.Numerics.Complex> through) => new(At(through));

    public Point3d At(System.Numerics.Complex at) => Facing.PointAt(at.Real * Length, at.Imaginary * Length);

    public Seq<Point3d> At(Seq<System.Numerics.Complex> points) {
        (Plane frame, double length) = (Facing, Length);
        return points.Map(point => frame.PointAt(point.Real * length, point.Imaginary * length)).Strict();
    }

    public double Widened(double depth) => 1d + Ring.Map(ring => ring.Splay(depth)).IfNone(0d) / Length;

    public Transform Deep(double depth)
        => Transform.Translation(Inward * depth + Span.Frame.XAxis * Ring.Map(ring => ring.Skew(depth)).IfNone(0d)) * Transform.Scale(Facing, Widened(depth), Widened(depth), 1d);

    public Func<Point3d, Point3d> AtDepth(double depth) {
        (Plane frame, Vector3d up, double splay) = (Facing, Up, Widened(depth) - 1d);
        Vector3d shift = Inward * depth + frame.XAxis * Ring.Map(ring => ring.Skew(depth)).IfNone(0d);
        return point => {
            Vector3d offset = point - frame.Origin;
            return point + shift + (frame.XAxis * (offset * frame.XAxis) + up * double.Max(0d, offset * up)) * splay;
        };
    }

    [JsonIgnore]
    public double Pier => Row.Pier.IfNone(() => 2d * Ring.Map(static ring => ring.Foot).IfNone(0d));

    // --- [CHANGES]

    public Fin<Arch> Deepened(double depth)
        => Fault.Unless(double.IsFinite(depth) && double.Abs(depth) > RhinoMath.ZeroTolerance, ArchReason.DepthClosed, depth)
            .Bind(_ => ArchSpan.Validated(Span.Start + Inward * double.Min(depth, 0d), Span.End + Inward * double.Min(depth, 0d), Span.Normal))
            .Map(span => this with { Span = span, Ring = Ring.Map(ring => ring with { Depth = double.Abs(depth) }) });

    public Fin<Arch> Rowed(ArchRow row) {
        Arch next = this with { Row = row };
        return Fault.Unless(row.Bays > 0, ArchReason.NoArch, row.Bays).Bind(valid => row.Rail.Match(
            Some: rail => from division in ArchRail.Division.On(rail, next.Pier, row.Bays)
                          from bays in division.Span().Bind(division.Bays)
                          let first = bays[0]
                          from placed in ArchSpan.Validated(first.From, first.To, Vector3d.CrossProduct(first.Direction, Span.Frame.YAxis))
                          select next with { Span = placed },
            None: () => Fault.Unless(next.Pier is >= 0d and < double.PositiveInfinity, ArchReason.Degenerate, next.Pier).Map(_ => next)));
    }

    public Fin<Arch> Moved(FrameChange change)
        => from span in ArchSpan.Validated(
               change.Frame.Origin - change.Frame.XAxis * (Length * change.Scale.X / 2d),
               change.Frame.Origin + change.Frame.XAxis * (Length * change.Scale.X / 2d),
               change.Frame.ZAxis)
           from rail in Row.Rail.Traverse(held => held.Moved(
               Transform.PlaneToPlane(Plane.WorldXY, change.Frame) * Transform.Scale(Plane.WorldXY, change.Scale.X, change.Scale.Y, change.Scale.Z)
                   * Transform.PlaneToPlane(Span.Frame, Plane.WorldXY))).As()
           from faced in (this with {
               Span = span,
               Shape = change.Scale.X == change.Scale.Y ? Shape : Shape.Risen(Shape.Rise * change.Scale.Y / change.Scale.X),
               Stilt = Stilt * double.Abs(change.Scale.Y),
               Ring = Ring.Map(ring => ring.Scaled(double.Abs(change.Scale.X), double.Abs(change.Scale.Y), change.Scale.Z)),
               Row = Row with { Pier = Row.Pier.Map(pier => pier * double.Abs(change.Scale.X)), Rail = rail },
               Wall = Wall.Map(wall => wall with { Top = wall.Top * double.Abs(change.Scale.Y), Depth = wall.Depth * double.Abs(change.Scale.Z) }),
           }).Faced
           select faced;

    private Fin<Arch> Faced => Ring.Filter(static ring => ring.Depth < 0d).Match(Some: ring => Backed(ring, -ring.Depth), None: () => this);

    private Fin<Arch> Backed(ArchRing ring, double depth) {
        (double wide, Point3d middle) = (Length + ring.Splay(depth), Span.At(0.5) - Inward * depth + Span.Frame.XAxis * ring.Skew(depth));
        return Fault.Unless(wide > RhinoMath.ZeroTolerance && double.IsFinite(wide), ArchReason.JambsCross, (wide, depth))
            .Bind(_ => ArchSpan.Validated(middle - Span.Frame.XAxis * (wide / 2d), middle + Span.Frame.XAxis * (wide / 2d), Span.Normal))
            .Map(span => this with {
                Span = span,
                Ring = ring.Scaled(1d, wide / Length, 1d) with { Depth = depth, LeftJamb = -ring.LeftJamb, RightJamb = -ring.RightJamb },
            });
    }

    // --- [DOCUMENTS]

    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec.Json<Arch>(nameof(Arch), version: 2),
        static (conditions, arch) => ArchGeometry.Run(conditions, arch),
        static (arch, motion) => FrameChange.Of(arch.Span.Frame, motion).MapFail(inner => Fault.Of(ArchReason.Degenerate, motion, inner: inner)).Bind(arch.Moved)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchSolidObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Morphed = Some<Func<Arch, SpaceMorph, Fin<Arch>>>(static (arch, morph) =>
            FrameChange.Of(arch.Span.Frame, morph, morph.Tolerance).MapFail(inner => Fault.Of(ArchReason.Degenerate, morph, inner: inner)).Bind(arch.Moved)),
        Description = ("arch", "arches"),
    };

    public static IO<Seq<(RhinoObject Object, Arch Arch)>> Found(RhinoDoc doc)
        => Found(doc, static _ => true);

    internal static IO<Seq<(RhinoObject Object, Arch Arch)>> Found(RhinoDoc doc, Func<RhinoObject, bool> offered)
        => IO.lift(() => toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Curve | ObjectType.Brep }))
            .Filter(static found => found is ArchCurveObject or ArchSolidObject || found.Geometry.AttachedDictionary.ContainsKey(Definition.Codec.Name))
            .Filter(offered).Choose(static found => Definition.State(found).ToOption().Map(arch => (found, arch))).Strict()).OnMainThread;
}

internal sealed record ArchDraft(ArchSpan Span, Func<Arch, Arch> Dressed, Option<Vector3d> Eye) {
    public Seq<Point3d> Picks { get; init; }
    public bool Named { get; init; }
    public bool Centered { get; init; }
    public bool Turned { get; init; }

    public bool Faces(ArchSpan span) => Eye.ForAll(eye => span.Normal * eye <= 0d);
}

internal sealed record ArchState(Arch Arch, Seq<Arch> Beside, double Metres, Arch Placed) {
    public ArchState(Arch arch, Seq<Arch> beside, double metres) : this(arch, beside, metres, arch) { }

    public Guid Owner { get; private init; }
    public bool Touched { get; init; } = true;
    public Option<ArchDraft> Draft { get; init; }

    [Display(Name = "Thrust line")]
    public bool Thrust { get; init; }
    public Option<ArchFamily> Relatives { get; init; }
    public int MenuRow { get; init; }
    public Option<(Guid Owner, ArchFamily Family)> Primary { get; init; }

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
    public ArchFamily Family => Relatives.IfNone(Arch.Shape.Type.Family);

    public double Metre => 1d / Metres;

    private bool Named => Draft.Exists(static draft => draft.Named);

    public Option<Scale> Reach => Named ? Type.Own : Type.Reach;

    public ArchRing Stone => Arch.Ring.IfNone(() => Walled(ArchRing.Shares(Arch.Shape).Sized(Span, Metres)));

    public ArchRing Walled(ArchRing ring) => ring with { Depth = Arch.Wall.Map(static wall => wall.Depth).IfNone(ring.Depth) };

    public Option<Arch> Other(Landmark mark) => mark.Of.Bind(static key => key is Key.Ordinal { Index: var index } ? Some((int)index) : None).Bind(index => Beside.At(index));

    // --- [CHANGES]

    public ArchState With(Arch arch) => this with { Arch = arch, Relatives = None };

    public Fin<ArchState> Fitted(Arch arch) => arch.Row.Rail.IsSome && (arch.Length, arch.Pier) != (Span, Pier) ? arch.Rowed(arch.Row).Map(With) : With(arch);

    public ArchState Shaped(ArchShape shape) => With(Arch with { Shape = shape });

    public Fin<ArchState> Risen(double rise)
        => Reach.IsSome || Arch.Shape.Rise is 0d
            ? Shaped(Named ? new ArchShape(Type, Crown, Lobes, rise / Span) : Arch.Shape.Risen(rise / Span))
            : Arch.Span.Reaching(double.Abs(rise / Arch.Shape.Rise)).Bind(span => Fitted(Arch with { Span = span, Shape = Arch.Shape.Oriented(rise) }));

    public bool Turned => Draft.Exists(static draft => draft.Turned);

    public Fin<ArchState> Spanned(double still, Func<ArchSpan, double, Fin<ArchSpan>> change)
        => change(Draft.Map(static draft => draft.Span).IfNone(Arch.Span), Turned ? 1d - still : still).Bind(span => Draft.Match(
            Some: draft => {
                bool faces = draft.Faces(span);
                ArchSpan held = faces ? span : span.Reversed;
                return With(draft.Dressed(Arch with { Span = held })) with { Draft = draft with { Span = held, Turned = faces ? draft.Turned : !draft.Turned } };
            },
            None: () => Fitted(Arch with { Span = span })));

    // --- [DOCUMENTS]

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<HashSet<Guid>>> s_pinned = [];

    internal static Atom<HashSet<Guid>> Pinned(RhinoDoc doc) => s_pinned.GetValue(doc, static _ => Atom(HashSet<Guid>()));

    public static StateSource<ArchState> Selected(RhinoDoc doc, Option<Guid> touched = default) {
        Atom<HashSet<Guid>> pinned = Pinned(doc);
        StateSource<(Guid Owner, Arch State)> arches = Arch.Definition.Owned(doc, touched);
        HostEvent<Unit> nearby = (DocumentEvents.PropertiesChanged.In(doc).Signal() + DocumentEvents.SelectionChanged.In(doc).Signal()
            + DocumentEvents.UnitsChanged.In(doc).Signal()
            + DocumentEvents.ObjectAdded.In(doc).Choose(static args => Conversions.Present(args.TheObject is ArchCurveObject or ArchSolidObject, unit))
            + DocumentEvents.ObjectDeleted.In(doc).Choose(static args => Conversions.Present(args.TheObject is ArchCurveObject or ArchSolidObject, unit))
            + DocumentEvents.ObjectUndeleted.In(doc).Choose(static args => Conversions.Present(args.TheObject is ArchCurveObject or ArchSolidObject, unit))
            + DocumentEvents.ObjectReplaced.In(doc).Signal()).PerTurn().Signal();
        IO<Seq<Guid>> scope = touched.Match(Some: static id => IO.pure(Seq(id)), None: () => arches.Read.Map(static rows => rows.Map(static row => row.Owner)));
        StateSource<bool> thrust = new(
            scope.Map(ids => Seq(ids.Exists(pinned.Value.Contains))),
            HostEvent.Of(pinned).Signal().Feed,
            commit => from ids in scope
                      from visible in IO.lift(commit.Change(ids.Exists(pinned.Value.Contains)))
                      from changed in pinned.SwapIO(current => visible ? current.AddRange(ids) : current.RemoveRange(ids))
                      select unit);
        return StateSource.Join(
            StateSource.Join(arches, thrust, StateSource.Held((Family: Option<ArchFamily>.None, Row: 0)),
                static (owned, shown, menu) => (Owned: owned, Thrust: shown, Menu: menu), static held => held),
            new StateReading<(Seq<Arch> All, double Metres, Option<(Guid Owner, ArchFamily Family)> Primary)>(Read(doc), nearby.Feed),
            (one, read) => new ArchState(one.Owned.State, Nearest(one.Owned.State, read.All), read.Metres) {
                Owner = one.Owned.Owner, Touched = touched.ForAll(one.Owned.Owner.Equals), Thrust = one.Thrust, Relatives = one.Menu.Family, MenuRow = one.Menu.Row,
                Primary = read.Primary,
            },
            static state => ((state.Owner, state.Arch), state.Thrust, (state.Relatives, state.MenuRow)));
    }

    public static Seq<Arch> Nearest(Arch arch, Seq<Arch> all) {
        Point3d at = arch.Span.Frame.Origin;
        return toSeq(all.AsEnumerable().OrderBy(other => {
            Line baseline = new(other.Span.Start, other.Span.End);
            return baseline.ClosestPoint(at, limitToFiniteSegment: true).DistanceToSquared(at);
        }).Take(4)).Strict();
    }

    public static IO<(Seq<Arch> All, double Metres, Option<(Guid Owner, ArchFamily Family)> Primary)> Read(RhinoDoc doc)
        => (from viewport in IO.lift(() => Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))
           from all in Arch.Found(doc, found => found.IsSelected(checkSubObjects: false) is not 0
               || viewport.ForAll(seen => seen.IsVisible(found.Geometry.GetBoundingBox(accurate: false))))
           select (
               All: all.Filter(static row => row.Object.IsSelected(checkSubObjects: false) is 0).Map(static row => row.Arch).Strict(),
               Metres: LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters),
               Primary: all.Find(static row => row.Object.IsSelected(checkSubObjects: false) is not 0)
                   .Map(static row => (row.Object.Id, row.Arch.Shape.Type.Family)))).OnMainThread;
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
