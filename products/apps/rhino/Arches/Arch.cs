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

        private Division(Curve curve, double pier, int count) => (_curve, _pier, _count) = (curve, pier, count);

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

        public Fin<Seq<Line>> Bays(double span)
            => from valid in Fault.Unless(span is > RhinoMath.ZeroTolerance and < double.PositiveInfinity, ArchReason.Degenerate, span)
               let end = LastFoot + 1
               from stations in Walked(span, end, 4d * _count * RhinoMath.SqrtEpsilon)
               from whole in Fault.Unless(stations.Count > end, ArchReason.CurveShort, (span, _pier, _count))
               select toSeq(Range(0, _count)).Map(bay => Stride(_pier) * bay)
                   .Map(foot => new Line(_curve.PointAt(stations[foot]), _curve.PointAt(stations[foot + 1]))).Strict();

        public Fin<double> Span() {
            int last = LastFoot;
            double Overshoot(double span)
                => Walked(span, last, RhinoMath.SqrtEpsilon).ToOption().Bind(stations => stations.At(last))
                    .Map(start => _curve.PointAtEnd.DistanceTo(_curve.PointAt(start)) - span).IfNone(-span);

            double widest = _count is 1 ? _curve.PointAtStart.DistanceTo(_curve.PointAtEnd) : (_curve.GetLength() - (_count - 1) * _pier) / _count;
            double tolerance = widest * RhinoMath.SqrtEpsilon;
            return widest switch {
                not (> RhinoMath.ZeroTolerance and < double.PositiveInfinity) => Fault.Of(ArchReason.CurveShort, (_pier, _count)),
                _ when _count is 1 || _curve.IsLinear() || Overshoot(widest) >= -tolerance => widest,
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
        => Rail.Match(
            Some: rail => ArchRail.Division.On(rail, arch.Pier, Bays).Bind(row => row.Bays(arch.Length))
                .Map(bays => bays.Map(bay => new Plane(bay.PointAt(0.5), bay.Direction, arch.Span.Frame.YAxis)).Strict()),
            None: () => toSeq(Range(0, Bays)).Map(bay => arch.Span.Frame with { Origin = arch.Span.Frame.PointAt(bay * (arch.Length + arch.Pier), 0d) }).Strict());
}

internal sealed record ArchWall(double Top, double Depth);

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

    private static readonly ConditionalWeakTable<Arch, Lazy<Seq<Arch>>> s_stood = [];

    internal Seq<Arch> Stood
        => Row is { Bays: 1, Rail.IsNone: true }
            ? [this]
            : s_stood.GetValue(this, static arch => new(() => arch.Row.Frames(arch).Bind(frames => frames.Traverse(frame =>
                ArchSpan.Validated(frame.PointAt(-arch.Length / 2d, 0d), frame.PointAt(arch.Length / 2d, 0d), frame.ZAxis)
                    .Map(span => arch with { Span = span, Row = new() })).As()).IfFail([arch]))).Value;

    private static readonly ConditionalWeakTable<Arch, Lazy<Seq<Point3d>>> s_contours = [];

    [JsonIgnore]
    public Seq<Point3d> Contour
        => s_contours.GetValue(this, static arch => new(() => {
            System.Numerics.Complex floor = new(0d, -arch.Stilt / arch.Length);
            return arch.Section.Map(section => section.Outline(floor.Imaginary))
                .IfNone(() => arch.Stilt > 0d ? [Strokes.Foot + floor, .. arch.Shape.Profile.Line.Sampled(), floor - Strokes.Foot] : arch.Shape.Profile.Line.Sampled())
                .Map(arch.At).Strict();
        })).Value;

    public PolylineCurve Drawn(Seq<System.Numerics.Complex> through) => new(through.Map(At));

    public Point3d At(System.Numerics.Complex at) => Facing.PointAt(at.Real * Length, at.Imaginary * Length);

    public double Widened(double depth) => 1d + Ring.Map(ring => ring.Splay(depth)).IfNone(0d) / Length;

    public Transform Deep(double depth)
        => Transform.Translation(Inward * depth + Span.Frame.XAxis * Ring.Map(ring => ring.Skew(depth)).IfNone(0d)) * Transform.Scale(Facing, Widened(depth), Widened(depth), 1d);

    [JsonIgnore]
    public double Pier => Row.Pier.IfNone(() => 2d * Ring.Map(static ring => ring.Foot).IfNone(0d));

    // --- [CHANGES]

    public Fin<Arch> Deepened(double depth)
        => Fault.Unless(double.IsFinite(depth) && double.Abs(depth) > RhinoMath.ZeroTolerance, ArchReason.DepthClosed, depth)
            .Bind(_ => ArchSpan.Validated(Span.Start + Inward * double.Min(depth, 0d), Span.End + Inward * double.Min(depth, 0d), Span.Normal))
            .Map(span => this with { Span = span, Ring = Ring.Map(ring => ring with { Depth = double.Abs(depth) }) });

    public Fin<Arch> Rowed(ArchRow row) {
        Arch next = this with { Row = row };
        return row.Rail.Match(
            Some: rail => from division in ArchRail.Division.On(rail, next.Pier, row.Bays)
                          from bays in division.Span().Bind(division.Bays)
                          let first = bays[0]
                          from placed in ArchSpan.Validated(first.From, first.To, Vector3d.CrossProduct(first.Direction, Span.Frame.YAxis))
                          select next with { Span = placed },
            None: () => next);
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
               Wall = Wall.Map(wall => new ArchWall(wall.Top * double.Abs(change.Scale.Y), wall.Depth * double.Abs(change.Scale.Z))),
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
        => new ObjectTarget.All(new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Curve | ObjectType.Brep }).In(doc)
            .Map(static all => all.Choose(static found => Definition.State(found).ToOption().Map(arch => (found, arch))).Strict());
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
            new StateReading<(Seq<Arch> All, double Metres)>(Read(doc), DocumentEvents.PropertiesChanged.In(doc).Signal().Feed),
            (one, read) => new ArchState(one.Owned.State, Nearest(one.Owned.State, read.All), read.Metres) {
                Owner = one.Owned.Owner, Touched = touched.ForAll(one.Owned.Owner.Equals), Thrust = one.Thrust, Relatives = one.Menu.Family, MenuRow = one.Menu.Row,
            },
            static state => ((state.Owner, state.Arch), state.Thrust, (state.Relatives, state.MenuRow)));
    }

    public static Seq<Arch> Nearest(Arch arch, Seq<Arch> all) => toSeq(all.OrderBy(other => other.Span.Frame.Origin.DistanceTo(arch.Span.Frame.Origin)).Take(4)).Strict();

    public static IO<(Seq<Arch> All, double Metres)> Read(RhinoDoc doc)
        => from all in Arch.Found(doc)
           from viewport in IO.lift(() => Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport))
           select (
               All: all.Filter(row => row.Object.IsSelected(checkSubObjects: false) is 0 && viewport.ForAll(seen => seen.IsVisible(row.Arch.Span.Frame.Origin)))
                   .Map(static row => row.Arch).Strict(),
               Metres: LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters));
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
