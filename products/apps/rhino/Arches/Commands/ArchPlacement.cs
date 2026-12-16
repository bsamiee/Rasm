using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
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
}

[SmartEnum]
internal sealed partial class ArchPlane {
    public static readonly ArchPlane Facing = new(static ground => ground.Face || Some(ground.Construction).Filter(_ => double.Abs(ground.Eye * Vector3d.ZAxis) > Vector3d.CrossProduct(ground.Eye, Vector3d.ZAxis).Length)) { Turns = true };
    public static readonly ArchPlane Plumb = new(static _ => None) { Turns = true };
    public static readonly ArchPlane CPlane = new(static ground => ground.Construction);

    [IgnoreMember]
    public bool Turns { get; private init; }

    [UseDelegateFromConstructor]
    private partial Option<Plane> Lying(ArchGround ground);

    public (Vector3d Along, Vector3d Normal) Laid(ArchGround ground)
        => (Plane: Lying(ground), Right: Vector3d.CrossProduct(ground.Eye, Vector3d.ZAxis)) switch {
            ({ IsSome: true } plane, var right) => plane.Map(held => (Held: held, Side: Turns && ground.Eye * held.ZAxis > 0d ? -held.ZAxis : held.ZAxis, Across: right - right * held.ZAxis * held.ZAxis))
                .Map(row => (Turns && !row.Across.IsTiny() ? row.Across / row.Across.Length : row.Held.XAxis, row.Side)).IfNone((Vector3d.XAxis, Vector3d.ZAxis)),
            (_, var right) => (right.IsTiny() ? Vector3d.XAxis : right / right.Length) switch { var along => (along, Vector3d.CrossProduct(along, Vector3d.ZAxis)) },
        };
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

    public static Placing First(ArchFamily family) => ArchShape.First(family.Types[0]) switch { var shape => new(shape, ArchRing.Proportioned(shape, 1d)) };

    // --- [PROPORTIONS]

    private ArchState Proportioned(Arch arch) {
        double deepest = Ring.Depth.Equals(ArchRing.Proportioned(Shape, 1d).Depth) ? 0.8 / Metres : double.PositiveInfinity;
        Option<ArchWall> wall = Ground.Bind(static ground => ground.Wall).Map(held => WallOpening.Around(held.Solid, arch));
        ArchRing ring = Ring.Scaled(1d, arch.Length, arch.Length);
        return Typed.Fold(
            new ArchState(arch with { Wall = wall, Ring = ring with { Joint = Ring.Joint / Metres, Depth = wall.Map(static held => held.Depth).IfNone(double.Min(ring.Depth, deepest)) } }, Beside, Metres),
            static (state, typed) => typed(state).IfFail(state));
    }

    private Arch Dressed(Arch arch) => Proportioned(arch).Arch switch { var made => Stones ? made : made with { Ring = None } };

    public ArchState Sized => Proportioned(Spanned.Map(static state => state.Arch).IfNone(() => new Arch(Shape, ArchSpan.Create(Point3d.Origin, new Point3d(1d / Metres, 0d, 0d), Vector3d.ZAxis))));

    public Placing Remembered(Arch arch)
        => this with {
            Shape = arch.Shape,
            Ring = arch.Ring.Map(ring => ring.Scaled(1d, 1d / arch.Length, 1d / arch.Length) with { Joint = ring.Joint * Metres }).IfNone(Ring),
        };

    // --- [SPAN]

    public Fin<ArchState> Begun
        => from ground in Ground.ToFin(Fault.Of(RhinoReason.Missing, nameof(Ground)))
           let laid = Plane.Laid(ground)
           from span in ArchSpan.Validated(ground.At - laid.Along * (BothSides ? 0.5 / Metres : 0d), ground.At + laid.Along * ((BothSides ? 0.5 : 1d) / Metres), laid.Normal)
           let arch = Dressed(new Arch(Shape.Risen(double.CopySign(Shape.Rise, Flip ? -1d : 1d)), span))
           select new ArchState(arch, ArchState.Nearest(arch, Beside), Metres) {
               Named = Named, Centered = BothSides, Eye = Plane.Turns ? Some(ground.Eye) : None, Dress = Some<Func<Arch, Arch>>(Dressed),
           };

    public Placing Standing(ArchState state) => this with { Shape = state.Arch.Shape, Spanned = Some(state) };

    public ArchState Turned(ArchState state) => state.With(Dressed(state.Arch with { Shape = Shape.Risen(double.CopySign(Shape.Rise, Flip ? -1d : 1d)) })) with { Named = Named, Dress = Some<Func<Arch, Arch>>(Dressed) };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static Property<Placing, T> Lifted<T>(Property<ArchState, T> own) where T : notnull
        => own.Under<Placing>(static placing => Some(placing.Sized), static (placing, _) => placing) with {
            Write = Some<Func<Placing, T, Fin<Placing>>>((placing, value) => own.Written(placing.Sized, value).Map(_ => placing with { Typed = placing.Typed.Add(state => own.Written(state, value)) })),
        };

    public static Property<Placing, ArchType> Type { get; } = Property.Of(
        static (Placing placing) => placing.Type,
        static (placing, type) => placing with { Named = true, Shape = ArchShape.Create(type, placing.Crown, type.Lobes.IfNone(1), type.Start) }) with {
            Domain = static placing => new Domain<ArchType>.Offered(placing.Type.Family.Types),
        };

    public static Property<Placing, bool> BothSides { get; } = Property.Of(static (Placing placing) => placing.BothSides);

    private static readonly Property<Placing, ArchCrown> s_crown = Property.Of(static (Placing placing) => placing.Crown, static (placing, crown) => placing with { Shape = placing.Shape.Crowned(crown) });

    private static readonly Property<Placing, int> s_lobes = Property.Of(static (Placing placing) => placing.Lobes, static (placing, lobes) => placing with { Shape = placing.Shape.Lobed(lobes) }) with {
        Domain = static placing => ArchParts.Lobes.Domain(placing.Sized),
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
            (_, { IsSome: true } spanned) => Held("Crown of arch or rise", ArchParts.Rise, spanned.Map(stage.Turned).ToFin(Fault.Of(RhinoReason.Missing, nameof(Placing.Spanned))),
                state => new StageStep<Placing, Placing>.Done(stage.Standing(state))),
            ({ IsSome: true }, _) => Held("End of span", stage.BothSides ? ArchParts.BothFeet : ArchParts.Span, stage.Begun,
                state => state.Type.Chosen
                    ? new StageStep<Placing, Placing>.Next(stage.Standing(state))
                    : new StageStep<Placing, Placing>.Done(stage.Standing(state))),
            _ => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest(), pick =>
                ArchGround.Of(pick).Map(StageStep<Placing, Placing> (ground) => new StageStep<Placing, Placing>.Next(stage with { Ground = Some(ground) }))),
        };

    private static Prompt<StageStep<Placing, Placing>> Held(
        string prompt, Property<ArchState> value, Fin<ArchState> start, Func<ArchState, StageStep<Placing, Placing>> then)
        => Prompt.Of(prompt, new WidgetRequest<ArchState>(ArchParts.Placing, start.ThrowIfFail()) { Holding = Some(value) }, state => IO.pure(then(state)));

    // --- [COMMANDS]

    public static FrozenDictionary<ArchFamily, CommandDefinition> Definitions { get; } = ArchFamily.Items.ToFrozenDictionary(static family => family, static family =>
        new CommandDefinition($"{family.Key}{nameof(Arch)}", new CommandInput.Document(run => Placed(run, family)) {
            Properties = CommandProperties.Of(Some(Placing.First(family)), s_options.Map(static option => option.Value)),
        }) { History = Some<HistoryReplay>(WallOpening.History) });

    private static IO<Unit> Placed(CommandRun run, ArchFamily family)
        => from read in ArchState.Read(run.Document, None)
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
