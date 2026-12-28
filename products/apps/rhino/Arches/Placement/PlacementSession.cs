using System.ComponentModel;
using System.Runtime.CompilerServices;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RingProportions(ArchRing Share) {
    public Option<double> Deepest { get; init; }

    private double LeastCrown { get; init; }

    public static RingProportions Of(ArchType type)
        => type.HasSkewback
            ? new(new ArchRing(0.1, 0.25)) { Deepest = Some(0.8), LeastCrown = 0.22 }
            : new(new ArchRing(1d / 12d, 0.25)) { Deepest = Some(0.8) };

    public ArchRing Sized(double span, double metres)
        => Share.Scaled(1d / metres, 1d / metres, 1d / metres) with {
            Crown = double.Max(Share.Crown * span, LeastCrown / metres),
            Depth = Deepest.Map(deepest => double.Min(Share.Depth * span, deepest / metres)).IfNone(Share.Depth * span),
        };

    public RingProportions Taking(ArchType type) {
        RingProportions next = Of(type);
        return this with { Share = Share with { Crown = next.Share.Crown }, LeastCrown = next.LeastCrown };
    }

    public RingProportions Remembered(ArchRing ring, double span, double metres, bool walled, bool typed) {
        ArchRing share = ring.Scaled(metres, metres, metres) with { Crown = ring.Crown / span, Depth = ring.Depth / span };
        return walled || (!typed && Deepest.IsSome && ring.Depth.Equals(Sized(span, metres).Depth))
            ? this with { Share = share with { Depth = Share.Depth }, LeastCrown = 0d }
            : new(share);
    }
}

[Description("An arch on its way: the ground it was picked on, the plane chosen there and the span so far")]
internal sealed record ArchDraft(ArchGround Ground, ArchPlane Plane, ArchSpan Span, Func<Arch, ArchState> Dress) {
    public bool SpanPicked { get; init; }
    public bool Named { get; init; }
    public bool Centered { get; init; }
    public bool Turned { get; init; }

    public bool AlongFace => Plane == ArchPlane.Facing && Ground.Face.IsSome;
    public Option<Plane> Construction
        => Conversions.Present(Plane == ArchPlane.CPlane || (Plane == ArchPlane.Facing && Ground.Face.IsNone && Ground.FromAbove), Ground.Construction);
    public Seq<Point3d> Picks => SpanPicked ? [Ground.At(Plane), Turned ? Span.Start : Span.End] : [Ground.At(Plane)];

    public bool Faces(ArchSpan span) => Plane.Laid(Ground).Eye.ForAll(eye => span.Normal * eye <= 0d);
}

internal sealed record PlacementRefusal(bool Adjusted, Func<QuantityFormat, string> Written);

internal sealed record PlacementEdit(object Target, Func<ArchState, (ArchState State, Option<PlacementRefusal> Refusal)> Applied) {
    public static PlacementEdit Of<T>(Property<ArchState, T> member, T target, Func<ArchState, bool> offered) where T : notnull {
        return new(target, state => offered(state) ? Fitted(state) : (state, None));

        (ArchState State, Option<PlacementRefusal> Refusal) Fitted(ArchState state) {
            Domain<T> domain = member.Domain(state);
            (T at, Option<Error> refusal) = domain.Nearest(target);
            string Said(Error cause, QuantityFormat format) {
                string refused = ArchReason.Said(cause);
                return domain.Measure.Bind(scale => scale.Extent(format)).Map(extent => $"{refused} ({extent})").IfNone(refused);
            }

            return member.Written(state, at).Match(
                Succ: fitted => (fitted, refusal.Map(error => new PlacementRefusal(Adjusted: true, format => LocalText.Of("{0}. {1} is {2}", Said(error, format), LocalText.Of(member.Name).Local, domain.Written(format, at)).Local))),
                Fail: error => (state, Some(new PlacementRefusal(Adjusted: false, format => Said(error, format)))));
        }
    }
}

internal closed record PlacementSite(ArchGround Ground) {
    internal sealed record Springing(ArchGround Ground) : PlacementSite(Ground);
    internal sealed record Span(ArchDraft Draft) : PlacementSite(Draft.Ground);
    internal sealed record Review(ArchGround Ground, ArchState Snapshot, StateSource<ArchState> Source, Seq<PlacementRefusal> Refusals)
        : PlacementSite(Ground) {
        public Option<(double Distance, bool Outward)> FreeDepth { get; init; }
    }

    internal sealed record Placed(ArchGround Ground, Arch Arch, Seq<PlacementRefusal> Refusals) : PlacementSite(Ground);
}

internal sealed record PlacementSession(ArchShape Shape, RingProportions Ring) {
    private static readonly ConditionalWeakTable<PlacementSession, Lazy<ArchState>> s_settled = [];

    public double Metres { get; init; } = 1d;
    public Seq<(Guid Owner, Arch Arch)> Beside { get; init; }

    [Description("Start from the middle of the span")]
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

    public static PlacementSession First(ArchType type) => new(ArchShape.First(type), RingProportions.Of(type));

    [Description("The wall picked, with its thickness there")]
    public Option<(ObjectRevision Revision, double Depth)> Wall
        => Site.Filter(_ => Plane == ArchPlane.Facing).Bind(static site => site.Ground.Wall);

    [Description("The wall to be cut")]
    public Option<(ObjectRevision Revision, double Depth)> Cut => Wall.Filter(_ => Opening);

    // --- [PROPORTIONS]

    public (ArchState State, Seq<PlacementRefusal> Refusals) Proportioned(Arch arch) {
        Option<ArchRing> ring = Stones ? Some(Ring.Sized(arch.Length, Metres)) : None;
        ArchState bare = new(new Arch(arch.Shape, arch.Span) {
            Row = Row with { Piers = Row.Piers.Map(share => share * arch.Length).Strict() },
            Stilt = StiltRatio * arch.Length,
            Ring = ring.Map(stones => Cut.Map(held => stones with { Depth = held.Depth }).IfNone(stones)),
        }, ArchState.Nearest(arch, Beside), Metres) { WallCourses = Site.Map(static site => site.Ground.Courses).IfNone([]) };
        return ArchPlacement.DimensionOrder.Filter(key => Cut.IsNone || key != ArchParameters.Depth.Key).Choose(Edits.Find)
            .Fold((State: bare, Refusals: Seq<PlacementRefusal>()), static (held, edit) => {
                (ArchState state, Option<PlacementRefusal> refusal) = edit.Applied(held.State);
                return (state, held.Refusals + refusal.ToSeq());
            });
    }

    private ArchState Dressed(Arch arch) => Proportioned(arch).State;

    private ArchShape Standing => Shape.Oriented(Flip ? -1d : 1d);

    [Description("The arch as far as it is settled. Until its span is picked it stands on one of a hundred meters, which takes whatever is typed")]
    public ArchState Settled
        => s_settled.GetValue(this, static placing => new(() => placing.Dressed(new Arch(placing.Standing,
            placing.AtSpan.Map(static site => site.Draft.Span).IfNone(() => ArchSpan.Unit.Reaching(100d / placing.Metres).IfFail(ArchSpan.Unit)))))).Value;

    public Option<ArchState> Shown => AtSpan.Map(_ => Settled);

    internal Option<PlacementSite.Span> AtSpan => Site.Bind(static site => site is PlacementSite.Span spanned ? Some(spanned) : None);

    public PlacementSession Taking(ArchType type, Option<double> rise = default) {
        ArchShape shape = AtSpan.IsSome ? Shape : ArchShape.First(type).Crowned(Shape.Crown).Lobed(Type.Lobes.IsSome ? Shape.Lobes : type.Lobes.IfNone(1));
        return this with {
            Named = true,
            Shape = shape.Taking(type, rise) with { Slope = Shape.Slope },
            Height = Height.Filter(_ => rise.IsNone),
            Ring = Type.HasSkewback == type.HasSkewback ? Ring : Ring.Taking(type),
        };
    }

    public PlacementSession Remembered(Arch arch)
        => this with {
            Shape = arch.Shape.Oriented(1d),
            Stones = arch.Ring.IsSome,
            Row = new Arcade(arch.Row.Bays) { Piers = arch.Row.Piers.Map(pier => pier / arch.Length).Strict(), SharesSpringers = arch.Row.SharesSpringers },
            StiltRatio = arch.Stilt / arch.Length,
            Reach = arch.Length * Metres,
            Ring = arch.Ring.Map(ring => Ring.Remembered(ring, arch.Length, Metres,
                walled: arch.Wall.IsSome, typed: Edits.ContainsKey(ArchParameters.Depth.Key))).IfNone(Ring),
        };

    // --- [STAGES]

    public Option<ArchState> Repeated
        => Reach > 0d ? Begun.Bind(begun => begun.Spanned(BothSides ? 0.5 : 0d, (span, still) => span.Reaching(Reach / Metres, still))).ToOption() : None;

    public Fin<ArchState> Begun
        => from ground in Site.Map(static site => site.Ground).ToFin(Fault.Of(RhinoReason.Missing, nameof(Site)))
           let laid = Plane.Laid(ground)
           let start = ground.At(Plane) - laid.Along * ((BothSides ? 0.5 : 0d) / Metres)
           from span in ArchSpan.Validated(start, start + laid.Along / Metres, laid.Normal)
           select Dressed(new Arch(Standing, span)) with { Draft = new ArchDraft(ground, Plane, span, Dressed) { Named = Named, Centered = BothSides } };

    public Fin<PlacementSession> At(ArchGround ground) {
        PlacementSession located = this with { Site = new PlacementSite.Springing(ground) };
        return located.Begun.Map(_ => located);
    }

    public Fin<PlacementSession> Reached(ArchState state)
        => state.Draft.ToFin(Fault.Of(RhinoReason.Missing, nameof(ArchDraft)))
            .Map(draft => this with { Shape = state.Arch.Shape.Oriented(1d), Site = new PlacementSite.Span(draft) });

    public ArchState Risen(ArchDraft draft)
        => Dressed(new Arch(Standing, draft.Span)) with { Draft = draft with { SpanPicked = true, Named = Named, Dress = Dressed } };
}
