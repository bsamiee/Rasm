using System.ComponentModel;
using System.Runtime.CompilerServices;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rhino.DocObjects;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchGround(Point3d Point, ViewFrame View, Option<(Point3d At, Plane Frame)> Face) {
    public Option<(ObjectRevision Revision, double Depth)> Wall { get; init; }

    private const ObjectType Surfaces = ObjectType.Surface | ObjectType.Brep | ObjectType.Extrusion | ObjectType.Mesh | ObjectType.SubD;

    public static Fin<ArchGround> Of(PointPick pick, Option<ViewFrame> coordinates = default)
        => from view in (pick.View || coordinates).ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View)))
           from model in Fault.Unless(view.Space == Space.Model, ArchReason.ModelViewport, view.Viewport)
           from point in Fault.Ensure(pick.Resolved, static at => at.IsValid, ArchReason.Degenerate)
           select Resolved(point, view, pick.Face) with {
               Wall = pick.Face.Bind(WallFit.At).Map(static wall => (new ObjectRevision(wall.Object.Id, wall.Object.RuntimeSerialNumber), wall.Depth)),
           };

    public static ArchGround Resolved(Point3d point, ViewFrame view, Option<FaceHit> face)
        => new(point, view, face.Filter(Surface).Map(static hit => (hit.At, hit.Plane.IfNone(hit.Frame))));

    public static ViewFrame Coordinates => new(new ViewportTarget.Active(), Plane.WorldXY) { Direction = -Vector3d.ZAxis };

    private Vector3d Right => Vector3d.CrossProduct(View.Direction, Vector3d.ZAxis);

    public bool FromAbove => double.Abs(View.Direction.Z) > Right.Length;
    public Plane Construction => View.ConstructionPlane;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Facing
        => Face.Map(static hit => hit.Frame).Match(Some: On, None: () => FromAbove ? On(Construction) : Upright);

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Upright {
        get {
            Vector3d along = Unit(Right, Unit(new Vector3d(Construction.XAxis.X, Construction.XAxis.Y, 0d), Vector3d.XAxis));
            return (along, Vector3d.CrossProduct(along, Vector3d.ZAxis), Some(View.Direction));
        }
    }

    internal Fin<ArchSpan> Baseline(Line line, ArchPlane placement) {
        (Vector3d along, Vector3d normal, _) = placement.Laid(this);
        Vector3d direction = line.UnitTangent;
        Vector3d preferred = placement == ArchPlane.Vertical ? Vector3d.CrossProduct(direction, Vector3d.ZAxis) : normal;
        return ArchSpan.Validated(line.From, line.To, preferred).BindFail(_ => ArchSpan.Validated(line.From, line.To, placement == ArchPlane.Vertical
            ? normal : Vector3d.CrossProduct(direction, Vector3d.CrossProduct(normal, along))));
    }

    internal static bool Surface(FaceHit hit) => (hit.Object.ObjectType & Surfaces) is not ObjectType.None;

    public Point3d At(ArchPlane plane) => plane == ArchPlane.Facing ? Face.Map(static hit => hit.At).IfNone(Point) : Point;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) On(Plane plane) {
        Vector3d normal = View.Direction * plane.Normal > 0d ? -plane.Normal : plane.Normal;
        Vector3d level = Vector3d.CrossProduct(Vector3d.ZAxis, normal);
        return (Unit(level, Unit(Right - normal * (Right * normal), plane.XAxis)), normal, Some(View.Direction));
    }

    private static Vector3d Unit(Vector3d along, Vector3d fallback) => along.IsTiny() ? fallback : along / along.Length;
}

[SmartEnum]
internal sealed partial class ArchPlane {
    public static readonly ArchPlane Facing = new(static ground => ground.Facing);
    public static readonly ArchPlane Vertical = new(static ground => ground.Upright);
    public static readonly ArchPlane CPlane = new(static ground => (ground.Construction.XAxis, ground.Construction.ZAxis, None));

    [UseDelegateFromConstructor]
    public partial (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Laid(ArchGround ground);
}

internal sealed record RingProportions(ArchRing Share) {
    public Option<double> Deepest { get; init; }

    private double LeastCrown { get; init; }

    public static RingProportions Of(ArchType type)
        => type.HasSkewback
            ? new(new ArchRing(0.1, 0.25)) { Deepest = Some(0.8), LeastCrown = 0.22 }
            : new(new ArchRing(1d / 12d, 0.25)) { Deepest = Some(0.8) };

    public ArchRing Sized(double span, double metres)
        => Share with {
            Crown = double.Max(Share.Crown * span, LeastCrown / metres),
            Joint = Share.Joint / metres,
            Step = Share.Step / metres,
            Depth = Deepest.Map(deepest => double.Min(Share.Depth * span, deepest / metres)).IfNone(Share.Depth * span),
        };

    public RingProportions Taking(ArchType type) {
        RingProportions next = Of(type);
        return this with { Share = Share with { Crown = next.Share.Crown }, LeastCrown = next.LeastCrown };
    }

    public RingProportions Remembered(ArchRing ring, double span, double metres, bool walled, bool typed) {
        ArchRing share = ring with { Crown = ring.Crown / span, Joint = ring.Joint * metres, Step = ring.Step * metres, Depth = ring.Depth / span };
        return walled || (!typed && Deepest.IsSome && ring.Depth.Equals(Sized(span, metres).Depth))
            ? this with { Share = share with { Depth = Share.Depth }, LeastCrown = 0d }
            : new(share);
    }
}

internal sealed record ArchDraft(ArchSpan Span, Point3d Anchor, Func<Arch, ArchState> Dress, Option<Vector3d> Eye) {
    public bool SpanPicked { get; init; }
    public bool Named { get; init; }
    public bool Centered { get; init; }
    public bool Turned { get; init; }
    public bool AlongFace { get; init; }
    public Option<Plane> Construction { get; init; }

    public Seq<Point3d> Picks => SpanPicked ? [Anchor, Turned ? Span.Start : Span.End] : [Anchor];
    public bool Faces(ArchSpan span) => Eye.ForAll(eye => span.Normal * eye <= 0d);
}

internal sealed record PlacementRefusal(Error Cause, Option<Scale> Scale) {
    public Option<Func<QuantityFormat, string>> Adjustment { get; init; }
    public string Written(QuantityFormat format) {
        string reason = Scale.Bind(scale => scale.Extent(format)).Map(extent => $"{Cause.Message} ({extent})").IfNone(Cause.Message);
        return Adjustment.Map(say => $"{reason}. {say(format)}").IfNone(reason);
    }
}

internal abstract record PlacementEdit(Key Key) {
    internal sealed record Value<T>(Property<ArchState, T> Member, T Target, Func<ArchShape, bool> Offered, bool Masonry)
        : PlacementEdit(Member.Key) where T : notnull {
        public override (ArchState State, Option<PlacementRefusal> Refusal) Applied(ArchState state)
            => Offered(state.Arch.Shape) && (!Masonry || state.Arch.Ring.IsSome) ? Fitted(state) : (state, None);

        private (ArchState State, Option<PlacementRefusal> Refusal) Fitted(ArchState state) {
            Domain<T> domain = Member.Domain(state);
            (T at, Option<Error> refusal) = domain.Nearest(Target);
            Option<Scale> scale = domain is Domain<T>.Measured measured ? Some(measured.Scale) : None;
            return Member.Written(state, at).Match(
                Succ: fitted => (fitted, refusal.Map(error => new PlacementRefusal(error, scale) { Adjustment = Some<Func<QuantityFormat, string>>(format => Member.Said(fitted, format)) })),
                Fail: error => (state, Some(new PlacementRefusal(error, scale))));
        }
    }

    public abstract (ArchState State, Option<PlacementRefusal> Refusal) Applied(ArchState state);
}

internal closed record PlacementSite(ArchGround Ground) {
    internal sealed record Springing(ArchGround Ground) : PlacementSite(Ground);
    internal sealed record Span(ArchGround Ground, ArchDraft Draft) : PlacementSite(Ground);
    internal sealed record Review(ArchGround Ground, ArchState Snapshot, StateSource<ArchState> Source, Seq<PlacementRefusal> Refusals)
        : PlacementSite(Ground) {
        public Option<(double Distance, bool Outward)> FreeDepth { get; init; }
    }

    internal sealed record Placed(ArchGround Ground, Arch Arch, Seq<PlacementRefusal> Refusals) : PlacementSite(Ground);
}

internal sealed record PlacementSession(ArchShape Shape, RingProportions Ring) {
    private static readonly ConditionalWeakTable<PlacementSession, Lazy<Option<ArchState>>> s_shown = [];

    public double Metres { get; init; } = 1d;
    public Seq<(Guid Owner, Arch Arch)> Beside { get; init; }

    [Description("from the middle of its span")]
    public bool BothSides { get; init; }
    public ArchPlane Plane { get; init; } = ArchPlane.Facing;
    public bool Flip { get; init; }
    public bool Stones { get; init; }
    public bool Opening { get; init; } = true;
    public Arcade Row { get; init; } = new();
    public double StiltRatio { get; init; }
    public double Reach { get; init; }
    public Option<double> Height { get; init; }
    public Option<ObjectRevision> Into { get; init; }

    public bool Named { get; init; }
    public bool Editing { get; init; }
    public HashMap<Key, PlacementEdit> Edits { get; init; }
    public Option<PlacementSite> Site { get; init; }

    public ArchType Type => Shape.Type;
    public int Rings => Edits.Find(ArchParameters.Rings.Key).Bind(static edit => edit is PlacementEdit.Value<int> pending ? Some(pending.Target) : None)
        .IfNone(Ring.Share.Rings);

    public static PlacementSession First(ArchType type) => new(ArchShape.First(type), RingProportions.Of(type));

    private Option<ArchGround> Ground => Site.Map(static site => site.Ground);

    private Option<(ObjectRevision Revision, double Depth)> PickedWall => Ground.Filter(_ => Plane == ArchPlane.Facing).Bind(static ground => ground.Wall);
    public Option<ObjectRevision> Wall => PickedWall.Map(static wall => wall.Revision);
    public Option<ObjectRevision> CuttingWall => Opening ? Wall : None;

    // --- [PROPORTIONS]

    public (ArchState State, Seq<PlacementRefusal> Refusals) Proportioned(Arch arch) {
        Option<ArchRing> ring = Stones ? Some(Ring.Sized(arch.Length, Metres)) : None;
        ArchState bare = new(new Arch(arch.Shape, arch.Span) {
            Row = Row with { Piers = Row.Piers.Map(share => share * arch.Length).Strict() },
            Stilt = StiltRatio * arch.Length,
            Ring = ring.Map(stones => PickedWall.Filter(_ => Opening).Map(held => stones with { Depth = held.Depth }).IfNone(stones)),
        }, ArchState.Nearest(arch, Beside), Metres);
        return ArchPlacement.DimensionOrder.Choose(Edits.Find)
            .Filter(edit => CuttingWall.IsNone || edit.Key != ArchParameters.Depth.Key)
            .Fold((State: bare, Refusals: Seq<PlacementRefusal>()), static (held, edit) => {
                (ArchState state, Option<PlacementRefusal> refusal) = edit.Applied(held.State);
                return (state, held.Refusals + refusal.ToSeq());
            });
    }

    private ArchState Dressed(Arch arch) => Proportioned(arch).State;

    private ArchShape Standing => Shape.Oriented(Flip ? -1d : 1d);

    public Option<ArchState> Shown
        => s_shown.GetValue(this, static placing => new(() => placing.AtSpan.Map(site =>
            placing.Dressed(new Arch(placing.Standing, site.Draft.Span))))).Value;

    internal Option<PlacementSite.Span> AtSpan => Site.Bind(static site => site is PlacementSite.Span spanned ? Some(spanned) : None);

    public PlacementSession Taking(ArchType type, Option<double> rise = default) {
        ArchShape shape = AtSpan.IsSome ? Shape : ArchShape.First(type).Crowned(Shape.Crown).Lobed(Type.Lobes.IsSome ? Shape.Lobes : type.Lobes.IfNone(1));
        return this with {
            Named = true,
            Shape = shape.Taking(type, rise),
            Height = Height.Filter(_ => rise.IsNone),
            Ring = Type.HasSkewback == type.HasSkewback ? Ring : Ring.Taking(type),
        };
    }

    public PlacementSession Remembered(Arch arch)
        => this with {
            Shape = arch.Shape.Oriented(1d),
            Stones = arch.Ring.IsSome,
            Row = new Arcade(arch.Row.Bays) { Piers = arch.Row.Piers.Map(pier => pier / arch.Length).Strict() },
            StiltRatio = arch.Stilt / arch.Length,
            Reach = arch.Length * Metres,
            Ring = arch.Ring.Map(ring => Ring.Remembered(ring, arch.Length, Metres,
                walled: arch.Wall.IsSome, typed: Edits.ContainsKey(ArchParameters.Depth.Key))).IfNone(Ring),
        };

    // --- [STAGES]

    public Option<ArchState> Repeated
        => Reach > 0d ? Begun.Bind(begun => begun.Spanned(BothSides ? 0.5 : 0d, (span, still) => span.Reaching(Reach / Metres, still))).ToOption() : None;

    public Fin<ArchState> Begun
        => from ground in Ground.ToFin(Fault.Of(RhinoReason.Missing, nameof(Ground)))
           let laid = Plane.Laid(ground)
           let anchor = ground.At(Plane)
           let start = anchor - laid.Along * ((BothSides ? 0.5 : 0d) / Metres)
           from span in ArchSpan.Validated(start, start + laid.Along / Metres, laid.Normal)
           select Dressed(new Arch(Standing, span)) with {
               Draft = new ArchDraft(span, anchor, Dressed, laid.Eye) {
                   Named = Named, Centered = BothSides,
                   AlongFace = Plane == ArchPlane.Facing && ground.Face.IsSome,
                   Construction = Plane == ArchPlane.CPlane || (Plane == ArchPlane.Facing && ground.Face.IsNone && ground.FromAbove)
                       ? Some(ground.Construction) : None,
               },
           };

    public Fin<PlacementSession> At(ArchGround ground) {
        PlacementSession located = this with { Site = new PlacementSite.Springing(ground) };
        return located.Begun.Map(_ => located);
    }

    public Fin<PlacementSession> Reached(ArchState state)
        => from ground in Ground.ToFin(Fault.Of(RhinoReason.Missing, nameof(Ground)))
           from draft in state.Draft.ToFin(Fault.Of(RhinoReason.Missing, nameof(ArchDraft)))
           select this with { Shape = state.Arch.Shape.Oriented(1d), Site = new PlacementSite.Span(ground, draft) };

    public ArchState Risen(PlacementSite.Span site) => Dressed(new Arch(Standing, site.Draft.Span)) with {
        Draft = site.Draft with {
            SpanPicked = true,
            Named = Named,
            Dress = Dressed,
        },
    };
}
