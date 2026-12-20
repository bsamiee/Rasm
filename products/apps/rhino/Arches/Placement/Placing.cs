using System.ComponentModel;
using System.Runtime.CompilerServices;
using Arches.Arcades;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Viewport;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rhino.DocObjects;

namespace Arches.Placement;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchDraft(ArchSpan Span, Point3d Anchor, Func<Arch, ArchState> Dress, Option<Vector3d> Eye) {
    public bool SpanPicked { get; init; }
    public bool Named { get; init; }
    public bool Centered { get; init; }
    public bool Turned { get; init; }
    public bool AlongFace { get; init; }

    public Seq<Point3d> Picks => SpanPicked ? [Anchor, Turned ? Span.Start : Span.End] : [Anchor];
    public bool Faces(ArchSpan span) => Eye.ForAll(eye => span.Normal * eye <= 0d);
}

internal sealed record PlacementRefusal(Error Cause, Option<Scale> Scale) {
    public bool Adjusted { get; init; }
    public string Written(QuantityFormat format) => Scale.Bind(scale => scale.Extent(format)).Map(extent => $"{Cause.Message} ({extent})").IfNone(Cause.Message);
}

internal abstract record PlacementEdit(Key Key) {
    public abstract (ArchState State, Option<PlacementRefusal> Refusal) Applied(ArchState state);

    internal sealed record Value<T>(Property<ArchState, T> Member, T Target, Func<ArchShape, bool> Offered, bool Masonry)
        : PlacementEdit(Member.Key) where T : notnull {
        public override (ArchState State, Option<PlacementRefusal> Refusal) Applied(ArchState state)
            => Offered(state.Arch.Shape) && (!Masonry || state.Arch.Ring.IsSome) ? Fitted(state) : (state, None);

        private (ArchState State, Option<PlacementRefusal> Refusal) Fitted(ArchState state) {
            Domain<T> domain = Member.Domain(state);
            (T at, Option<Error> refusal) = domain.Nearest(Target);
            Option<Scale> scale = domain is Domain<T>.Measured measured ? Some(measured.Scale) : None;
            return Member.Written(state, at).Match(
                Succ: fitted => (fitted, refusal.Map(error => new PlacementRefusal(error, scale) { Adjusted = true })),
                Fail: error => (state, Some(new PlacementRefusal(error, scale))));
        }
    }
}

internal closed record PlacementSite(ArchGround Ground) {
    internal sealed record Springing(ArchGround Ground) : PlacementSite(Ground);
    internal sealed record Span(ArchGround Ground, ArchDraft Draft) : PlacementSite(Ground);
    internal sealed record Review(ArchGround Ground, ArchState Snapshot, StateSource<ArchState> Source, Seq<PlacementRefusal> Refusals)
        : PlacementSite(Ground);
}

internal sealed record PlacedArch(Placing Settings, Arch Arch, Seq<PlacementRefusal> Refusals) {
    public Option<RhinoObject> Wall => Settings.CuttingWall;
}

internal sealed record Placing(ArchShape Shape, ArchRing Ring) {
    private static readonly ConditionalWeakTable<Placing, Lazy<Option<ArchState>>> s_shown = [];

    public double Metres { get; init; } = 1d;
    public Seq<Arch> Beside { get; init; }

    [Description("from the middle of its span")]
    public bool BothSides { get; init; }
    public ArchPlane Plane { get; init; } = ArchPlane.Facing;
    public bool Flip { get; init; }
    public bool Stones { get; init; }
    public bool Opening { get; init; } = true;
    public ArchRow Row { get; init; } = new();
    public double StiltRatio { get; init; }

    public bool Named { get; init; }
    public HashMap<Key, PlacementEdit> Edits { get; init; }
    public Option<PlacementSite> Site { get; init; }

    public ArchType Type => Shape.Type;
    public ArchCrown Crown => Shape.Crown;
    public int Lobes => Shape.Lobes;

    public static Placing First(ArchFamily family) {
        ArchShape shape = ArchShape.First(family.Types[0]);
        return new Placing(shape, ArchRing.Shares(shape));
    }

    private Option<ArchGround> Ground => Site.Map(static site => site.Ground);

    private Option<(RhinoObject Object, double Depth)> PickedWall => Ground.Filter(_ => Plane == ArchPlane.Facing).Bind(static ground => ground.Wall);
    public Option<RhinoObject> Wall => PickedWall.Map(static wall => wall.Object);
    public Option<RhinoObject> CuttingWall => Opening ? Wall : None;

    // --- [PROPORTIONS]

    public (ArchState State, Seq<PlacementRefusal> Refusals) Proportioned(Arch arch) {
        Option<ArchRing> ring = Stones ? Some(Ring.Sized(arch.Length, Metres)) : None;
        ArchState bare = new(new Arch(arch.Shape, arch.Span) {
            Row = Row,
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

    public Placing Taking(ArchType type) {
        ArchShape shape = AtSpan.IsSome ? Shape.Taking(type)
            : ArchShape.First(type).Crowned(Crown).Lobed(Type.Lobes.IsSome ? Lobes : type.Lobes.IfNone(1));
        return this with {
            Named = true,
            Shape = shape,
            Ring = Type.Focus.IsSome == type.Focus.IsSome ? Ring : Ring with { Crown = ArchRing.Shares(shape).Crown },
        };
    }

    public Placing Remembered(Arch arch)
        => this with {
            Shape = arch.Shape.Oriented(1d),
            Stones = arch.Ring.IsSome,
            Row = arch.Row with { Rail = None },
            StiltRatio = arch.Stilt / arch.Length,
            Ring = arch.Ring.Map(ring => {
                ArchRing share = ring.Shared(arch.Length, Metres);
                return arch.Wall.IsSome || (Ring.Deepest.IsSome && ring.Depth.Equals(Ring.Sized(arch.Length, Metres).Depth)
                        && !Edits.ContainsKey(ArchParameters.Depth.Key))
                    ? share with { Depth = Ring.Depth, Deepest = Ring.Deepest }
                    : share;
            }).IfNone(Ring),
        };

    // --- [STAGES]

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
               },
           };

    public Fin<Placing> Reached(ArchState state)
        => from ground in Ground.ToFin(Fault.Of(RhinoReason.Missing, nameof(Ground)))
           from draft in state.Draft.ToFin(Fault.Of(RhinoReason.Missing, nameof(ArchDraft)))
           select this with { Site = new PlacementSite.Span(ground, draft) };

    public ArchState Risen(PlacementSite.Span site) => Dressed(new Arch(Standing, site.Draft.Span)) with {
        Draft = site.Draft with {
            SpanPicked = true,
            Named = Named,
            Dress = Dressed,
        },
    };
}
