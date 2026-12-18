using System.ComponentModel;
using System.Runtime.CompilerServices;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchGround(Point3d Point, ViewFrame View, Option<FaceHit> Hit) {
    public Option<RhinoObject> Wall { get; init; }

    public static Fin<ArchGround> Of(PointPick pick)
        => from view in pick.View.ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View)))
           from model in Fault.Unless(view.Space == Space.Model, ArchReason.ModelViewport, view.Viewport)
           select new ArchGround(pick.Resolved, view, pick.Face) {
               Wall = pick.Face.Filter(static hit => WallOpening.Walled(hit.Object, hit.Plane)).Map(static hit => hit.Object),
           };

    // --- [PLANES]

    private Vector3d Eye => View.Direction;
    private Vector3d Right => Vector3d.CrossProduct(Eye, Vector3d.ZAxis);

    public bool FromAbove => double.Abs(Eye.Z) > Right.Length;
    public Plane Construction => View.ConstructionPlane;

    public Point3d At(ArchPlane plane) => plane == ArchPlane.Facing ? Hit.Map(static hit => hit.At).IfNone(Point) : Point;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Facing
        => Hit.Bind(static hit => hit.Plane).Match(Some: On, None: () => FromAbove ? On(Construction) : Upright);

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Upright {
        get {
            Vector3d along = Unit(Right, Unit(new Vector3d(Construction.XAxis.X, Construction.XAxis.Y, 0d), Vector3d.XAxis));
            return (along, Vector3d.CrossProduct(along, Vector3d.ZAxis), Some(Eye));
        }
    }

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) On(Plane plane)
        => (Unit(Right - plane.ZAxis * (Right * plane.ZAxis), plane.XAxis), Eye * plane.ZAxis > 0d ? -plane.ZAxis : plane.ZAxis, Some(Eye));

    private static Vector3d Unit(Vector3d along, Vector3d fallback) => along.IsTiny() ? fallback : along / along.Length;
}

[SmartEnum]
internal sealed partial class ArchPlane {
    public static readonly ArchPlane Facing = new(static ground => ground.Facing);
    public static readonly ArchPlane Plumb = new(static ground => ground.Upright);
    public static readonly ArchPlane CPlane = new(static ground => (ground.Construction.XAxis, ground.Construction.ZAxis, None));

    [UseDelegateFromConstructor]
    public partial (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Laid(ArchGround ground);
}

internal sealed record PlacementRefusal(Error Cause, Option<Scale> Scale) {
    public string Written(QuantityFormat format) => Scale.Bind(scale => scale.Extent(format)).Map(extent => $"{Cause.Message} ({extent})").IfNone(Cause.Message);
}

internal sealed record PlacedArch(Placing Settings, Arch Arch, Seq<PlacementRefusal> Refusals) {
    public Option<RhinoObject> Wall => Settings.Wall.Filter(_ => Settings.Opening);
}

internal sealed record Placing(ArchShape Shape, ArchRing Ring) {
    public double Metres { get; init; } = 1d;
    public Seq<Arch> Beside { get; init; }

    [Description("from the middle of its span")]
    public bool BothSides { get; init; }
    public ArchPlane Plane { get; init; } = ArchPlane.Facing;
    public bool Flip { get; init; }
    public bool Stones { get; init; }
    public bool Opening { get; init; } = true;

    public bool Named { get; init; }
    public Seq<(Key Key, Func<ArchState, (ArchState State, Option<PlacementRefusal> Refusal)> Write)> StoneEdits { get; init; }
    public Option<ArchGround> Ground { get; init; }
    public Option<ArchState> Spanned { get; init; }

    public ArchType Type => Shape.Type;
    public ArchCrown Crown => Shape.Crown;
    public int Lobes => Shape.Lobes;

    public static Placing First(ArchFamily family) {
        ArchShape shape = ArchShape.First(family.Types[0]);
        return new Placing(shape, ArchRing.Shares(shape));
    }

    public Option<RhinoObject> Wall => Ground.Filter(_ => Plane == ArchPlane.Facing).Bind(static ground => ground.Wall);

    // --- [PROPORTIONS]

    public (ArchState State, Seq<PlacementRefusal> Refusals) Proportioned(Arch arch) {
        Option<ArchWall> wall = Wall.Map(picked => WallOpening.Around(picked.Geometry, arch));
        Option<ArchRing> ring = Stones ? Some(Ring.Sized(arch.Length, Metres)) : None;
        ArchState bare = new(arch with { Wall = wall, Ring = ring.Map(stones => wall.Map(held => stones with { Depth = held.Depth }).IfNone(stones)) }, Beside, Metres);
        return Stones
            ? StoneEdits.Filter(edit => wall.IsNone || edit.Key != ArchGuides.Depth.Key)
                .Fold((State: bare, Refusals: Seq<PlacementRefusal>()), static (held, edit) => {
                    (ArchState state, Option<PlacementRefusal> refusal) = edit.Write(held.State);
                    return (state, held.Refusals + refusal.ToSeq());
                })
            : (bare, []);
    }

    private Arch Dressed(Arch arch) => Proportioned(arch).State.Arch;

    private ArchShape Standing => Shape.Oriented(Flip ? -1d : 1d);

    private static readonly ConditionalWeakTable<Placing, Lazy<Option<ArchState>>> s_shown = [];

    public Option<ArchState> Shown
        => s_shown.GetValue(this, static placing => new(() =>
        (placing.Spanned.Map(static state => state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span))
            || ArchSpan.Validated(Point3d.Origin, new Point3d(1d / placing.Metres, 0d, 0d), Vector3d.ZAxis).ToOption())
        .Map(span => (placing with { Stones = true }).Proportioned(new Arch(placing.Standing, span)).State))).Value;

    public Placing Taking(ArchType type) {
        ArchShape shape = Spanned.IsSome ? Shape.Taking(type)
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
            Ring = arch.Ring.Map(ring => {
                ArchRing share = ring.Shared(arch.Length, Metres);
                return arch.Wall.IsSome || (Ring.Deepest.IsSome && ring.Depth.Equals(Ring.Sized(arch.Length, Metres).Depth)
                        && !StoneEdits.Exists(static edit => edit.Key == ArchGuides.Depth.Key))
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
           let arch = Dressed(new Arch(Standing, span))
           select new ArchState(arch, ArchState.Nearest(arch, Beside), Metres) {
               Draft = new ArchDraft(span, Dressed, laid.Eye) { Picks = [anchor], Named = Named, Centered = BothSides },
           };

    public Placing Reached(ArchState state) => this with { Shape = state.Arch.Shape, Spanned = Some(state) };

    public Placing Rewind(Placing previous) => this with { Ground = previous.Ground, Spanned = previous.Spanned };

    public Option<ArchState> Rising
        => from state in Spanned
           from draft in state.Draft
           select state with {
               Arch = Dressed(state.Arch with { Shape = Standing, Span = draft.Span }),
               Draft = draft with { Picks = draft.Picks.Add(draft.Turned ? draft.Span.Start : draft.Span.End), Named = Named, Dressed = Dressed },
           };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static (Property<Placing> Value, Func<Placing, bool> Offered) StoneOption<T>(
        Property<ArchState, T> member, Func<ArchShape, bool> offered, Domain<T> beforeSpan) where T : notnull
        => (member.Under<Placing>(static placing => placing.Shown, static (placing, _) => placing) with {
            Domain = placing => placing.Spanned.Bind(_ => placing.Shown).Map(member.Domain).IfNone(beforeSpan),
            Write = Some<Func<Placing, T, Fin<Placing>>>((placing, value) =>
                placing.Spanned.Bind(_ => placing.Shown).Traverse(state => member.Written(state, value)).As().Map(_ => placing with {
                    StoneEdits = placing.StoneEdits.Filter(edit => edit.Key != member.Key)
                        .Add((member.Key, state => offered(state.Arch.Shape) ? Settled(member, state, value) : (state, None))),
                })),
        },
            placing => placing.Stones && offered(placing.Shape)
                && (member.Key != ArchGuides.Depth.Key || placing.Wall.IsNone));

    private static (ArchState State, Option<PlacementRefusal> Refusal) Settled<T>(Property<ArchState, T> member, ArchState state, T value) where T : notnull {
        Domain<T> domain = member.Domain(state);
        (T at, Option<Error> refusal) = domain.Nearest(value);
        Option<Scale> scale = domain is Domain<T>.Measured { Scale: var limits } ? Some(limits) : None;
        return member.Written(state, at).Match(Succ: held => (held, refusal.Map(error => new PlacementRefusal(error, scale))),
            Fail: error => (state, Some(new PlacementRefusal(error, scale))));
    }

    public static Property<Placing, ArchType> Type { get; } = Property.Of(
        static (Placing placing) => placing.Type,
        static (placing, type) => placing.Taking(type)) with {
        Domain = static placing => new Domain<ArchType>.Offered(placing.Type.Family.Types),
    };

    public static Property<Placing, bool> BothSides { get; } = Property.Of(static (Placing placing) => placing.BothSides);

    private static readonly Property<Placing, ArchCrown> s_crown =
        Property.Of(static (Placing placing) => placing.Crown, static (placing, crown) => placing with { Shape = placing.Shape.Crowned(crown) }) with {
            Domain = static placing => new Domain<ArchCrown>.Offered(placing.Type.Crowns),
        };

    private static readonly Property<Placing, int> s_lobes = Property.Of(
        static (Placing placing) => placing.Lobes, static (placing, lobes) => placing with { Shape = placing.Shape.Lobed(lobes) }) with {
        Domain = static _ => ArchGuides.LobeCount,
    };

    private static readonly Property<Placing, bool> s_stones = Property.Of(static (Placing placing) => placing.Stones);

    private static readonly Property<Placing, ArchPlane> s_plane = Property.Of(static (Placing placing) => placing.Plane);

    private static readonly Domain<double>.Measured s_length = new(Scale.Length);

    private static readonly Seq<(Property<Placing> Value, Func<Placing, bool> Offered)> s_options = [
        (Type, static _ => true),
        (s_crown, static placing => placing.Type.Crowns.Count > 1),
        (s_lobes, static placing => placing.Type.Lobes.IsSome),
        (BothSides, static placing => placing.Ground.IsNone),
        (s_plane, static placing => placing.Spanned.IsNone),
        (Property.Of(static (Placing placing) => placing.Flip), static placing => placing.Ground.IsSome),
        (s_stones, static _ => true),
        StoneOption(ArchGuides.Ring, static _ => true, s_length),
        StoneOption(ArchGuides.Foot, static shape => shape.Type.Focus.IsNone, s_length),
        StoneOption(ArchGuides.Depth, static _ => true, s_length),
        StoneOption(ArchGuides.Count, static _ => true, new Domain<int>.Measured(Scale.Count)),
        StoneOption(ArchGuides.Joint, static _ => true, s_length),
        StoneOption(ArchGuides.Keystone, static _ => true, new Domain<bool>.Any()),
        StoneOption(ArchGuides.KeyProjection, static _ => true, s_length),
        StoneOption(ArchGuides.KeyWidth, static _ => true, new Domain<double>.Measured(Scale.Free)),
        StoneOption(ArchParts.Left.Member, static _ => true, new Domain<double>.Measured(Scale.Angle)),
        StoneOption(ArchParts.Right.Member, static _ => true, new Domain<double>.Measured(Scale.Angle)),
        StoneOption(ArchGuides.Slope, static shape => shape.Type.Focus.IsSome, ArchGuides.Skewback),
        StoneOption(ArchGuides.Corner, static shape => shape.Type.Focus.IsNone && shape.Profile.Pointed, ArchGuides.Corners),
        (Property.Of(static (Placing placing) => placing.Opening), static placing => placing.Wall.IsSome),
    ];

    private static readonly Seq<Property<Placing>> s_remembered = [
        Type, s_crown, s_lobes, s_plane, s_stones,
        Property.Of(static (Placing placing) => placing.Ring.Crown), Property.Of(static (Placing placing) => placing.Ring.Taper),
        Property.Of(static (Placing placing) => placing.Ring.Depth),
        Property.Of(static (Placing placing) => placing.Ring.Count), Property.Of(static (Placing placing) => placing.Ring.Joint),
        Property.Of(static (Placing placing) => placing.Ring.Keystone),
        Property.Of(static (Placing placing) => placing.Ring.Projection), Property.Of(static (Placing placing) => placing.Ring.KeyWidth),
        Property.Of(static (Placing placing) => placing.Ring.LeftJamb), Property.Of(static (Placing placing) => placing.Ring.RightJamb),
        Property.Of(static (Placing placing) => placing.Ring.Slope), Property.Of(static (Placing placing) => placing.Ring.Corner),
        Property.Of(static (Placing placing) => placing.Ring.Deepest),
    ];

    // --- [PROMPTS]

    private static Prompt<StageStep<Placing, PlacedArch>> Next(RhinoDoc doc, Placing stage)
        => stage.Rising.Match(
            Some: rising => stage.Type.Own.IsSome
                ? Held("Crown of arch or rise", ArchGuides.Rise, rising, state => Finished(doc, stage, state))
                : Prompt.Of($"Press Enter to place {stage.Type.Title}", new WidgetRequest<ArchState>(ArchParts.Prompted, rising), state => Finished(doc, stage, state)),
            None: () => stage.Begun.Match(
                Succ: begun => Held("End of span", stage.BothSides ? ArchGuides.BothFeet : ArchGuides.Span, begun, state => Spanned(doc, stage, state)),
                Fail: _ => Started(stage, stage.BothSides ? "Middle of span" : "Start of span")));

    private static IO<StageStep<Placing, PlacedArch>> Finished(RhinoDoc doc, Placing stage, ArchState state) {
        (ArchState final, Seq<PlacementRefusal> refusals) = stage.Proportioned(state.Arch with { Span = state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span) });
        PlacedArch placed = new(stage, final.Arch, refusals);
        return placed.Wall.Match(Some: wall => WallOpening.Check(doc, wall, placed.Arch),
                None: () => IO.lift(() => placed.Arch.Accepted(doc.ModelAbsoluteTolerance)))
            .Map(StageStep<Placing, PlacedArch> arch => new StageStep<Placing, PlacedArch>.Done(placed with { Arch = arch }));
    }

    private static IO<StageStep<Placing, PlacedArch>> Spanned(RhinoDoc doc, Placing stage, ArchState state) => state.Type.Own.IsSome
        ? IO.pure<StageStep<Placing, PlacedArch>>(new StageStep<Placing, PlacedArch>.Next(stage.Reached(state))) : Finished(doc, stage, state);

    private static Prompt<StageStep<Placing, PlacedArch>> Started(Placing stage, string prompt)
        => Prompt.Of(prompt, new PointRequest {
            Faces = Some<Func<FaceHit, bool>>(static hit => hit.Plane.IsSome),
            Preview = Some<Func<PointMove, Widget>>(move => move.View.Space == Space.Model
                ? GuideDrawing.Aimed(move, prompt, stage.Plane == ArchPlane.Facing) : Widget.Empty),
        }, pick => IO.lift(ArchGround.Of(pick))
            .Map(ground => stage with { Ground = Some(ground) })
            .Bind(grounded => IO.lift(grounded.Begun).Map(StageStep<Placing, PlacedArch> (_) => new StageStep<Placing, PlacedArch>.Next(grounded)))) with {
                Options = PromptOptions.Choose("FromLine", doc => FromLine(doc, stage)),
            };

    private static IO<StageStep<Placing, PlacedArch>> FromLine(RhinoDoc doc, Placing stage)
        => (from tolerance in IO.lift(() => doc.ModelAbsoluteTolerance)
            from baseline in Prompt.Of("Straight curve for the span", new ObjectRequest(ObjectType.Curve) {
                DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
                Filter = Some<GetObjectGeometryFilter>((found, geometry, _) => found.Attributes.Space == ActiveSpace.ModelSpace
                    && geometry is Curve curve && curve.IsLinear(tolerance)),
            }, picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Map(curve =>
                (Line: new Line(curve.PointAtStart, curve.PointAtEnd), View: Optional(picks[0].SelectionView()))))
                .Ask(doc)
            from port in IO.lift(() => (baseline.View || Optional(doc.Views.ActiveView))
                .Map(static view => view.ActiveViewport).ToFin(Fault.Of(RhinoReason.Missing, nameof(RhinoView))))
            let anchor = stage.BothSides ? baseline.Line.PointAt(0.5) : baseline.Line.From
            from ground in IO.lift(() => ArchGround.Of(new PointPick(anchor, doc.ModelUnits, Some(ViewFrame.Of(port)))))
            let placed = stage with { Ground = Some(ground) }
            from seed in IO.lift(placed.Begun)
            from length in IO.lift(() => ArchGuides.Span.Domain(seed).Admitted(baseline.Line.Length * stage.Metres, RhinoQuantities.Of(doc)))
            from span in IO.lift(() => seed.Spanned(0d, (draft, _) => ArchSpan.Validated(baseline.Line.From, baseline.Line.To, draft.Normal)))
            from next in Spanned(doc, placed, span)
            select next).Bracket();

    private static Prompt<StageStep<Placing, PlacedArch>> Held(
        string prompt, Property<ArchState> value, ArchState start, Func<ArchState, IO<StageStep<Placing, PlacedArch>>> then)
        => Prompt.Of(prompt, new WidgetRequest<ArchState>(ArchParts.Prompted, start) { Holding = Some(value) }, then);

    // --- [COMMANDS]

    public static FrozenDictionary<ArchFamily, CommandDefinition> Definitions { get; } = ArchFamily.Items.ToFrozenDictionary(static family => family, static family => {
        string name = family.Key + nameof(Arch);
        Placing first = Placing.First(family);
        return new CommandDefinition(name, new CommandInput.Document(run => Placed(run, family, first)) {
            Properties = CommandProperties.Of(Some(first), s_options.Map(static option => option.Value)),
        }) {
            Presentation = new(name) { Caption = family.Title, Help = $"{family.Title} Arch: {family.Forms}", Icon = ArchesPlugIn.Icon(first.Type.Key) },
            History = Some(WallOpening.History),
        };
    });

    private static IO<Unit> Placed(CommandRun run, ArchFamily family, Placing fallback)
        => from read in ArchState.Read(run.Document)
           let memory = run.Stored(s_remembered, fallback)
           from start in run.Mode switch {
               RunMode.Scripted => IO.pure(fallback with { Plane = ArchPlane.CPlane }),
               RunMode.Interactive => memory.Read,
           }
           from placed in new Stages<Placing, PlacedArch>(start with { Named = false, Metres = read.Metres, Beside = read.All }, stage => Next(run.Document, stage)) {
               PropertiesAt = Some<Func<Placing, Seq<Property<Placing>>>>(static stage => s_options.Filter(option => option.Offered(stage)).Map(static option => option.Value)),
               Rewind = static (current, previous) => current.Rewind(previous),
           }.Ask(run.Document)
           from added in run.Commit($"{family.Title} arch", EditTransaction.Run(transaction =>
               from id in Arch.Definition.Add(run.Document, placed.Arch, transaction)
               from opened in placed.Wall.Map(found => WallOpening.Open(run, found.Id, [id], transaction)).IfNone(unitIO)
               from selected in (Selection.Empty with { Objects = [(id, ObjectSelection.Persistent)] }).Select(run.Document, SelectionChange.Replaced)
               select unit))
           let format = RhinoQuantities.Of(run.Document)
           from told in placed.Refusals.MapM(refusal => CommandRun.Tell(refusal.Written(format)))
           from stored in when(run.Mode is RunMode.Interactive, memory.Write(placed.Settings.Remembered(placed.Arch))).As()
           select unit;
}
