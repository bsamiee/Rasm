using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rhino.Commands;
using Rhino.DocObjects;

namespace Arches.Commands;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchGround(Point3d At, Plane Construction, Vector3d Eye) {
    public Option<Plane> Face { get; init; }
    public Option<(Guid Id, Brep Solid)> Wall { get; init; }

    public static IO<ArchGround> Of(PointPick pick)
        => from view in IO.lift(pick.View.ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View))))
           from struck in IO.lift(() => pick.On.Bind(static reference => Optional(reference.Face()).Bind(face => face.TryGetPlane(out Plane plane) ? Some((Face: plane, Object: Optional(reference.Object()))) : None)))
           select new ArchGround(pick.Point, view.ConstructionPlane, view.Direction) {
               Face = struck.Map(static held => held.Face),
               Wall = struck.Filter(static held => held.Face.ZAxis.IsPerpendicularTo(Vector3d.ZAxis)).Bind(static held => held.Object).Bind(static found => WallOpening.Solid(found).ToOption().Map(solid => (found.Id, solid))),
           };

    // --- [PLANES]

    private Vector3d Right => Vector3d.CrossProduct(Eye, Vector3d.ZAxis);

    public bool FromAbove => double.Abs(Eye.Z) > Right.Length;

    public (Vector3d Along, Vector3d Normal) Upright => (Unit(Right, Construction.XAxis), Vector3d.CrossProduct(Unit(Right, Construction.XAxis), Vector3d.ZAxis));

    public (Vector3d Along, Vector3d Normal) On(Plane plane)
        => (Unit(Right - plane.ZAxis * (Right * plane.ZAxis), plane.XAxis), Eye * plane.ZAxis > 0d ? -plane.ZAxis : plane.ZAxis);

    private static Vector3d Unit(Vector3d along, Vector3d fallback) => along.IsTiny() ? fallback : along / along.Length;
}

[SmartEnum]
internal sealed partial class ArchPlane {
    public static readonly ArchPlane Facing = new(turns: true, static ground => ground.Face.Match(Some: ground.On, None: () => ground.FromAbove ? ground.On(ground.Construction) : ground.Upright));
    public static readonly ArchPlane Plumb = new(turns: true, static ground => ground.Upright);
    public static readonly ArchPlane CPlane = new(turns: false, static ground => (ground.Construction.XAxis, ground.Construction.ZAxis));

    public bool Turns { get; }

    [UseDelegateFromConstructor]
    public partial (Vector3d Along, Vector3d Normal) Laid(ArchGround ground);
}

internal sealed record Placing(ArchShape Shape, ArchRing Ring) {
    public double Metres { get; init; } = 1d;
    public Seq<Arch> Beside { get; init; }

    public bool BothSides { get; init; }
    public ArchPlane Plane { get; init; } = ArchPlane.Facing;
    public bool Flip { get; init; }
    public bool Stones { get; init; }
    public bool Opening { get; init; } = true;

    public bool Named { get; init; }
    public Seq<Func<ArchState, Fin<ArchState>>> Typed { get; init; }
    public Option<ArchGround> Ground { get; init; }
    public Option<ArchState> Spanned { get; init; }

    public ArchType Type => Shape.Type;
    public ArchCrown Crown => Shape.Crown;
    public int Lobes => Shape.Lobes;

    public static Placing First(ArchFamily family) => new(ArchShape.First(family.Types[0]), ArchRing.Shares(ArchShape.First(family.Types[0])));

    // --- [PROPORTIONS]

    private ArchState Proportioned(Arch arch) {
        ArchState bare = new(arch with { Wall = Ground.Bind(static ground => ground.Wall).Map(wall => WallOpening.Around(wall.Solid, arch)) }, Beside, Metres);
        return Typed.Fold(bare.With(bare.Arch with { Ring = bare.Walled(Ring.Sized(arch.Length, Metres)) }), static (state, typed) => typed(state).IfFail(state));
    }

    private Arch Dressed(Arch arch) => Stones ? Proportioned(arch).Arch : Proportioned(arch).Arch with { Ring = None };

    private ArchShape Standing => Shape.Risen(double.CopySign(Shape.Rise, Flip ? -1d : 1d));

    public ArchState Shown
        => Proportioned(Spanned.Map(static state => state.Arch).IfNone(() => new Arch(Shape, ArchSpan.Create(Point3d.Origin, new Point3d(1d / Metres, 0d, 0d), Vector3d.ZAxis))));

    public Placing Remembered(Arch arch) => this with { Shape = arch.Shape, Ring = arch.Ring.Map(ring => ring.Shared(arch.Length, Metres)).IfNone(Ring) };

    // --- [STAGES]

    public Fin<ArchState> Begun
        => from ground in Ground.ToFin(Fault.Of(RhinoReason.Missing, nameof(Ground)))
           let laid = Plane.Laid(ground)
           let start = ground.At - laid.Along * ((BothSides ? 0.5 : 0d) / Metres)
           from span in ArchSpan.Validated(start, start + laid.Along / Metres, laid.Normal)
           let arch = Dressed(new Arch(Standing, span))
           select new ArchState(arch, ArchState.Nearest(arch, Beside), Metres) {
               Draft = new ArchDraft(Dressed, Some(ground.Eye).Filter(_ => Plane.Turns)) { Picks = [ground.At], Named = Named, Centered = BothSides },
           };

    public Placing Reached(ArchState state) => this with { Shape = state.Arch.Shape, Spanned = Some(state) };

    public Option<ArchState> Rising
        => Spanned.Map(state => state with { Arch = Dressed(state.Arch with { Shape = Standing }), Draft = state.Draft.Map(draft => draft with { Picks = draft.Picks.Add(draft.Turned ? state.Arch.Span.Start : state.Arch.Span.End), Named = Named, Dressed = Dressed }) });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static Property<Placing, T> Lifted<T>(Property<ArchState, T> own) where T : notnull
        => own.Under<Placing>(static placing => Some(placing.Shown), static (placing, _) => placing) with {
            Write = Some<Func<Placing, T, Fin<Placing>>>((placing, value) => own.Written(placing.Shown, value).Map(_ => placing with { Typed = placing.Typed.Add(state => own.Written(state, value)) })),
        };

    public static Property<Placing, ArchType> Type { get; } = Property.Of(
        static (Placing placing) => placing.Type,
        static (placing, type) => placing with { Named = true, Shape = ArchShape.Create(type, placing.Crown, type.Lobes.IfNone(1), type.Start) }) with {
            Domain = static placing => new Domain<ArchType>.Offered(placing.Type.Family.Types),
        };

    public static Property<Placing, bool> BothSides { get; } = Property.Of(static (Placing placing) => placing.BothSides);

    private static readonly Property<Placing, ArchCrown> s_crown = Property.Of(static (Placing placing) => placing.Crown, static (placing, crown) => placing with { Shape = placing.Shape.Crowned(crown) });

    private static readonly Property<Placing, int> s_lobes = Property.Of(static (Placing placing) => placing.Lobes, static (placing, lobes) => placing with { Shape = placing.Shape.Lobed(lobes) }) with {
        Domain = static placing => ArchParts.Lobes.Domain(placing.Shown),
    };

    private static readonly Property<Placing, bool> s_stones = Property.Of(static (Placing placing) => placing.Stones);

    private static readonly Property<Placing, ArchPlane> s_plane = Property.Of(static (Placing placing) => placing.Plane);

    private static readonly Seq<(Property<Placing> Value, Func<Placing, bool> Offered)> s_options = [
        (Type, static _ => true),
        (s_crown, static placing => placing.Type.Crowns.Count > 1),
        (s_lobes, static placing => placing.Type.Lobes.IsSome),
        (BothSides, static placing => placing.Ground.IsNone),
        (s_plane, static placing => placing.Spanned.IsNone),
        (Property.Of(static (Placing placing) => placing.Flip), static placing => placing.Ground.IsSome),
        (s_stones, static _ => true),
        (Lifted(ArchParts.Ring), static placing => placing.Stones),
        (Lifted(ArchParts.Foot), static placing => placing.Stones && placing.Type.Family != ArchFamily.Flat),
        (Lifted(ArchParts.Depth), static placing => placing.Stones),
        (Lifted(ArchParts.Count), static placing => placing.Stones),
        (Lifted(ArchParts.Joint), static placing => placing.Stones),
        (Lifted(ArchParts.Keystone), static placing => placing.Stones),
        (Lifted(ArchParts.Slope), static placing => placing.Stones && placing.Type.Family == ArchFamily.Flat),
        (Property.Of(static (Placing placing) => placing.Opening), static placing => placing.Ground.Exists(static ground => ground.Wall.IsSome)),
    ];

    private static readonly Seq<Property<Placing>> s_remembered = [
        Type, s_crown, s_lobes, s_plane, s_stones,
        Property.Of(static (Placing placing) => placing.Ring.Crown), Property.Of(static (Placing placing) => placing.Ring.Taper), Property.Of(static (Placing placing) => placing.Ring.Depth),
        Property.Of(static (Placing placing) => placing.Ring.Count), Property.Of(static (Placing placing) => placing.Ring.Joint), Property.Of(static (Placing placing) => placing.Ring.Keystone),
        Property.Of(static (Placing placing) => placing.Ring.Slope),
    ];

    // --- [PROMPTS]

    private static Prompt<StageStep<Placing, Placing>> Next(Placing stage)
        => (stage.Ground, stage.Spanned) switch {
            (_, { IsSome: true }) => Held("Crown of arch or rise", ArchParts.Rise, stage.Rising.ToFin(Fault.Of(RhinoReason.Missing, nameof(Placing.Spanned))),
                state => new StageStep<Placing, Placing>.Done(stage.Reached(state))),
            ({ IsSome: true }, _) => Held("End of span", stage.BothSides ? ArchParts.BothFeet : ArchParts.Span, stage.Begun,
                state => state.Type.Chosen
                    ? new StageStep<Placing, Placing>.Next(stage.Reached(state))
                    : new StageStep<Placing, Placing>.Done(stage.Reached(state))),
            _ => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest(), pick =>
                ArchGround.Of(pick).Map(StageStep<Placing, Placing> (ground) => new StageStep<Placing, Placing>.Next(stage with { Ground = Some(ground) }))),
        };

    private static Prompt<StageStep<Placing, Placing>> Held(
        string prompt, Property<ArchState> value, Fin<ArchState> start, Func<ArchState, StageStep<Placing, Placing>> then)
        => Prompt.Of(prompt, new WidgetRequest<ArchState>(ArchParts.Prompted, start.ThrowIfFail()) { Holding = Some(value) }, state => IO.pure(then(state)));

    // --- [COMMANDS]

    public static FrozenDictionary<ArchFamily, CommandDefinition> Definitions { get; } = ArchFamily.Items.ToFrozenDictionary(static family => family, static family =>
        new CommandDefinition($"{family.Key}{nameof(Arch)}", new CommandInput.Document(run => Placed(run, family)) {
            Properties = CommandProperties.Of(Some(Placing.First(family)), s_options.Map(static option => option.Value)),
        }) { History = Some(WallOpening.History) });

    private static IO<Unit> Placed(CommandRun run, ArchFamily family)
        => from read in ArchState.Read(run.Document)
           let memory = run.Stored(s_remembered, Placing.First(family))
           from start in run.Mode is RunMode.Scripted ? IO.pure(Placing.First(family) with { Plane = ArchPlane.CPlane }) : memory.Read
           from placed in new Stages<Placing, Placing>(start with { Named = false, Metres = read.Metres, Beside = read.All }, Next) {
               Properties = new Func<Placing, Seq<Property<Placing>>>(static stage => s_options.Filter(option => option.Offered(stage)).Map(static option => option.Value)),
           }.Ask(run.Document)
           from state in IO.lift(placed.Spanned.ToFin(Fault.Of(RhinoReason.Missing, nameof(Placing.Spanned))))
           from added in Commits.Commit(run.Document, $"{family.Title} arch",
               from id in Arch.Definition.Add(run.Document, state.Arch)
               from opened in placed.Ground.Bind(static ground => ground.Wall).Filter(_ => placed.Opening).Map(wall => WallOpening.Open(run, wall.Id, [id])).IfNone(unitIO)
               from selected in (Selection.Empty with { Objects = [(id, ObjectSelection.Persistent)] }).Select(run.Document, SelectionChange.Replaced)
               select unit,
               Some<Redraw>(new Redraw.AllViews(Deferred: true)))
           from stored in when(run.Mode is RunMode.Interactive, memory.Write(placed.Remembered(state.Arch))).As()
           select unit;
}
