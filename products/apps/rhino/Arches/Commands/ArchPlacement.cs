using System.ComponentModel;
using System.Runtime.CompilerServices;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchGround(Point3d Point, ViewFrame View, Option<(Point3d At, Plane Frame)> Face) {
    public Option<(RhinoObject Object, double Depth)> Wall { get; init; }

    public static Fin<ArchGround> Of(PointPick pick)
        => from view in pick.View.ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View)))
           from model in Fault.Unless(view.Space == Space.Model, ArchReason.ModelViewport, view.Viewport)
           select Resolved(pick.Resolved, view, pick.Face) with {
               Wall = pick.Face.Bind(WallFit.At),
           };

    public static ArchGround Resolved(Point3d point, ViewFrame view, Option<FaceHit> face)
        => new(point, view, face.Filter(Surface).Map(static hit => (hit.At, hit.Plane.IfNone(hit.Frame))));

    private const ObjectType Surfaces = ObjectType.Surface | ObjectType.Brep | ObjectType.Extrusion | ObjectType.Mesh | ObjectType.SubD;

    internal static bool Surface(FaceHit hit) => (hit.Object.ObjectType & Surfaces) is not ObjectType.None;

    // --- [PLANES]

    private Vector3d Right => Vector3d.CrossProduct(View.Direction, Vector3d.ZAxis);

    public bool FromAbove => double.Abs(View.Direction.Z) > Right.Length;
    public Plane Construction => View.ConstructionPlane;

    public Point3d At(ArchPlane plane) => plane == ArchPlane.Facing ? Face.Map(static hit => hit.At).IfNone(Point) : Point;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Facing
        => Face.Map(static hit => hit.Frame).Match(Some: On, None: () => FromAbove ? On(Construction) : Upright);

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Upright {
        get {
            Vector3d along = Unit(Right, Unit(new Vector3d(Construction.XAxis.X, Construction.XAxis.Y, 0d), Vector3d.XAxis));
            return (along, Vector3d.CrossProduct(along, Vector3d.ZAxis), Some(View.Direction));
        }
    }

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
    public static readonly ArchPlane Plumb = new(static ground => ground.Upright);
    public static readonly ArchPlane CPlane = new(static ground => (ground.Construction.XAxis, ground.Construction.ZAxis, None));

    [UseDelegateFromConstructor]
    public partial (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Laid(ArchGround ground);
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
            => Offered(state.Arch.Shape) && (!Masonry || state.Arch.Ring.IsSome) ? ArchPlacement.Settled(Member, state, Target) : (state, None);
    }
}

internal closed record PlacementSite(ArchGround Ground) {
    internal sealed record Springing(ArchGround Ground) : PlacementSite(Ground);
    internal sealed record Span(ArchGround Ground, ArchState State, ArchDraft Draft) : PlacementSite(Ground);
    internal sealed record Review(ArchGround Ground, ArchState Snapshot, StateSource<ArchState> Source, Seq<PlacementRefusal> Refusals)
        : PlacementSite(Ground);
}

internal sealed record PlacedArch(Placing Settings, Arch Arch, Seq<PlacementRefusal> Refusals) {
    public Option<RhinoObject> Wall => Settings.Wall.Filter(_ => Settings.Opening);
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

    // --- [PROPORTIONS]

    public (ArchState State, Seq<PlacementRefusal> Refusals) Proportioned(Arch arch) {
        Option<ArchRing> ring = Stones ? Some(Ring.Sized(arch.Length, Metres)) : None;
        ArchState bare = new(arch with {
            Row = Row,
            Stilt = StiltRatio * arch.Length,
            Wall = None,
            Ring = ring.Map(stones => PickedWall.Filter(_ => Opening).Map(held => stones with { Depth = held.Depth }).IfNone(stones)),
        }, Beside, Metres);
        return ArchPlacement.DimensionOrder.Choose(Edits.Find)
            .Filter(edit => !(Opening && Wall.IsSome) || edit.Key != ArchGuides.Depth.Key)
            .Fold((State: bare, Refusals: Seq<PlacementRefusal>()), static (held, edit) => {
                (ArchState state, Option<PlacementRefusal> refusal) = edit.Applied(held.State);
                return (state, held.Refusals + refusal.ToSeq());
            });
    }

    private Arch Dressed(Arch arch) => Proportioned(arch).State.Arch;

    private ArchShape Standing => Shape.Oriented(Flip ? -1d : 1d);

    public Option<ArchState> Shown
        => s_shown.GetValue(this, static placing => new(() => placing.AtSpan.Map(site =>
            placing.Proportioned(new Arch(placing.Standing, site.Draft.Span)).State))).Value;

    internal Option<PlacementSite.Span> AtSpan => Site.Bind(static site => Optional(site as PlacementSite.Span));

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
                        && !Edits.ContainsKey(ArchGuides.Depth.Key))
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
               Draft = new ArchDraft(span, Dressed, laid.Eye) {
                   Picks = [anchor], Named = Named, Centered = BothSides,
                   AlongFace = Plane == ArchPlane.Facing && ground.Face.IsSome,
               },
           };

    public Fin<Placing> Reached(ArchState state)
        => from ground in Ground.ToFin(Fault.Of(RhinoReason.Missing, nameof(Ground)))
           from draft in state.Draft.ToFin(Fault.Of(RhinoReason.Missing, nameof(ArchDraft)))
           select this with { Site = new PlacementSite.Span(ground, state with { Draft = None }, draft) };

    public ArchState Risen(PlacementSite.Span site) => site.State with {
        Arch = Dressed(site.State.Arch with { Shape = Standing, Span = site.Draft.Span }),
        Draft = site.Draft with {
            Picks = site.Draft.Picks.Add(site.Draft.Turned ? site.Draft.Span.Start : site.Draft.Span.End),
            Named = Named,
            Dressed = Dressed,
        },
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static (Property<Placing> Value, Func<Placing, bool> Offered) Dimension<T>(
        Property<ArchState, T> member, Func<ArchShape, bool> offered, Domain<T> beforeSpan, bool masonry = true) where T : notnull
        => (new Property<Placing, T>(member.Key, member.Name,
            placing => placing.Edits.Find(member.Key).Bind(static edit => edit is PlacementEdit.Value<T> pending ? Some(pending.Target) : None)
                || placing.Shown.Bind(member.Read)) {
            Help = member.Help,
            Domain = placing => placing.Shown.Map(member.Domain).IfNone(beforeSpan),
            Write = Some<Func<Placing, T, Fin<Placing>>>((placing, value) =>
                placing.Shown.Traverse(state => member.Written(state, value)).As().Map(_ => placing with {
                    Edits = placing.Edits.AddOrUpdate(member.Key, new PlacementEdit.Value<T>(member, value, offered, masonry)),
                })),
        },
            placing => (!masonry || placing.Stones) && offered(placing.Shape)
                && (member.Key != ArchGuides.Depth.Key || placing.Wall.IsNone || !placing.Opening));

    internal static (ArchState State, Option<PlacementRefusal> Refusal) Settled<T>(Property<ArchState, T> member, ArchState state, T value) where T : notnull {
        Domain<T> domain = member.Domain(state);
        (T at, Option<Error> refusal) = domain.Nearest(value);
        Option<Scale> scale = domain is Domain<T>.Measured { Scale: var limits } ? Some(limits) : None;
        return member.Written(state, at).Match(Succ: held => (held, refusal.Map(error => new PlacementRefusal(error, scale) { Adjusted = true })),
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
    private static readonly Property<Placing, bool> s_opening = Property.Of(static (Placing placing) => placing.Opening);

    private static readonly Domain<double>.Measured s_length = new(Scale.Length);

    private static readonly Seq<(Property<Placing> Value, Func<Placing, bool> Offered)> s_dimensions = [
        Dimension(ArchGuides.Stilt, static _ => true, s_length, masonry: false),
        Dimension(ArchGuides.Tilt, static _ => true, new Domain<double>.Measured(Scale.Angle), masonry: false),
        Dimension(ArchGuides.Ring, static _ => true, s_length),
        Dimension(ArchGuides.Foot, static shape => shape.Type.Focus.IsNone, s_length),
        Dimension(ArchGuides.Depth, static _ => true, s_length),
        Dimension(ArchGuides.Keystone, static _ => true, new Domain<bool>.Any()),
        Dimension(ArchGuides.Count, static _ => true, new Domain<int>.Measured(Scale.Count)),
        Dimension(ArchGuides.Joint, static _ => true, s_length),
        Dimension(ArchGuides.KeyProjection, static _ => true, s_length),
        Dimension(ArchGuides.KeyWidth, static _ => true, new Domain<double>.Measured(Scale.Free)),
        Dimension(ArchParts.Left.Member, static _ => true, new Domain<double>.Measured(Scale.Angle)),
        Dimension(ArchParts.Right.Member, static _ => true, new Domain<double>.Measured(Scale.Angle)),
        Dimension(ArchGuides.Slope, static shape => shape.Type.Focus.IsSome, ArchGuides.Skewback),
        Dimension(ArchGuides.Corner, static shape => shape.Type.Focus.IsNone && shape.Profile.Pointed, ArchGuides.Corners),
        Dimension(ArchGuides.Pier, static _ => true, s_length, masonry: false),
        Dimension(ArchGuides.Bays, static _ => true, new Domain<int>.Measured(Scale.Count), masonry: false),
    ];

    private static readonly Seq<(Property<Placing> Value, Func<Placing, bool> Offered)> s_setup = [
        (Type, static _ => true),
        (s_crown, static placing => placing.Type.Crowns.Count > 1),
        (s_lobes, static placing => placing.Type.Lobes.IsSome),
        (BothSides, static placing => placing.Site.IsNone),
        (s_plane, static placing => placing.AtSpan.IsNone),
        (Property.Of(static (Placing placing) => placing.Flip), static placing => placing.Site.IsSome),
        (s_stones, static _ => true),
    ];

    internal static Seq<Key> DimensionOrder { get; } = s_dimensions.Map(static option => option.Value.Key).Strict();

    private static readonly Seq<(Property<Placing> Value, Func<Placing, bool> Offered)> s_options =
        (s_setup + s_dimensions).Add((s_opening, static placing => placing.Site.IsNone || placing.Wall.IsSome));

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
        Property.Of(static (Placing placing) => placing.Row.Bays), Property.Of(static (Placing placing) => placing.StiltRatio),
    ];

    // --- [PROMPTS]

    private static Prompt<StageStep<Placing, PlacedArch>> Next(CommandRun run, Placing stage)
        => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review => Reviewing(run.Document, stage, review),
                PlacementSite.Span span => Held("Crown of arch or rise", ArchGuides.Rise, stage.Risen(span),
                    state => Prepare(run, stage, span.Ground, state)),
                PlacementSite.Springing springing => stage.Begun.Match(
                    Succ: begun => Held("End of span", stage.BothSides ? ArchGuides.BothFeet : ArchGuides.Span, begun,
                        state => Spanned(run, stage, springing.Ground, state)),
                    Fail: _ => Started(run, stage)),
            },
            None: () => Started(run, stage));

    private static IO<StageStep<Placing, PlacedArch>> Prepare(CommandRun run, Placing stage, ArchGround ground, ArchState state) {
        Arch candidate = state.Arch with { Span = state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span) };
        (ArchState final, Seq<PlacementRefusal> refusals) = stage.Proportioned(candidate);
        QuantityFormat format = RhinoQuantities.Of(run.Document);
        bool review = run.Mode is RunMode.Interactive && (stage.Stones || (stage.Opening && stage.Wall.IsSome));
        return (review, refusals.ForAll(static refusal => refusal.Adjusted)) switch {
            (_, false) => IO.pure<StageStep<Placing, PlacedArch>>(new StageStep<Placing, PlacedArch>.Retry(
                Error.New(string.Join(System.Environment.NewLine, refusals.Map(refusal => refusal.Written(format)))))),
            (false, true) => Finished(run.Document, stage, final.Arch, refusals),
            (true, true) => IO.pure<StageStep<Placing, PlacedArch>>(new StageStep<Placing, PlacedArch>.Next(stage with {
                Site = new PlacementSite.Review(ground, final, StateSource.Held(final), refusals),
            })),
        };
    }

    private static IO<StageStep<Placing, PlacedArch>> Finished(RhinoDoc doc, Placing stage, Arch candidate, Seq<PlacementRefusal> notes)
        => stage.Wall.Filter(_ => stage.Opening).Match(
            Some: wall => WallOpening.Check(doc, wall, candidate),
            None: () => IO.lift(() => (candidate with { Wall = None }).Accepted(doc.ModelAbsoluteTolerance)))
            .Map(arch => (StageStep<Placing, PlacedArch>)new StageStep<Placing, PlacedArch>.Done(new PlacedArch(stage, arch, notes)));

    private static Prompt<StageStep<Placing, PlacedArch>> Reviewing(RhinoDoc doc, Placing stage, PlacementSite.Review review) {
        bool opening = stage.Opening && stage.Wall.IsSome;
        Seq<Property<ArchState>> properties = toSeq(ArchParts.All.Filter(handle => handle.Offered(review.Snapshot)).Map(static handle => handle.Value)
            .Filter(property => !opening || property.Key != ArchGuides.Depth.Key)
            .DistinctBy(static property => property.Key)).Strict();
        IO<StageStep<Placing, PlacedArch>> Reopened()
            => from snapshot in review.Source.Read
               select (StageStep<Placing, PlacedArch>)new StageStep<Placing, PlacedArch>.Next(stage with {
                   Site = Some<PlacementSite>(review with { Snapshot = snapshot.Head.IfNone(review.Snapshot) }),
               }) { Undoable = false };
        IO<StageStep<Placing, PlacedArch>> Changed(Commit<ArchState> change) => review.Source.Write(change).Bind(_ => Reopened());
        WidgetDefinition<ArchState> drawing = ArchParts.Review;
        WidgetDefinition<ArchState> shown = opening
            ? drawing with { Of = state => drawing.Of(state) + GuideDrawing.Opening(state.Value.Arch) } : drawing;
        return Prompt.Of("Review the arch or press Enter to place it", new WidgetRequest<ArchState>(shown, review.Source),
            state => Finished(doc, stage, state.Arch, review.Refusals)) with {
            Options = PromptOptions.Of(properties, review.Snapshot, Changed, opening ? [] : ArchEditing.RowOptions(doc, review.Source.Write), Some(Reopened)),
        };
    }

    private static IO<StageStep<Placing, PlacedArch>> Spanned(CommandRun run, Placing stage, ArchGround ground, ArchState state)
        => state.Type.Own.IsSome
            ? IO.lift(stage.Reached(state)).Map(static StageStep<Placing, PlacedArch> (reached) => new StageStep<Placing, PlacedArch>.Next(reached))
            : Prepare(run, stage, ground, state);

    private static Prompt<StageStep<Placing, PlacedArch>> Started(CommandRun run, Placing stage)
        => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest {
            Faces = Conversions.Present<Func<FaceHit, bool>>(stage.Plane == ArchPlane.Facing, ArchGround.Surface),
            Preview = Some<Func<PointMove, Widget>>(move => move.View.Space == Space.Model
                ? GuideDrawing.Aimed(move, ArchGround.Resolved(move.Resolved, move.View, move.Face), stage.Plane) : Widget.Empty),
        }, pick => IO.lift(ArchGround.Of(pick))
            .Map(ground => stage with { Site = Some<PlacementSite>(new PlacementSite.Springing(ground)) })
            .Bind(grounded => IO.lift(grounded.Begun).Map(StageStep<Placing, PlacedArch> (_) => new StageStep<Placing, PlacedArch>.Next(grounded)))) with {
            Options = PromptOptions.Choose("FromLine", _ => FromLine(run, stage)),
        };

    private static IO<StageStep<Placing, PlacedArch>> FromLine(CommandRun run, Placing stage)
        => (from tolerance in IO.lift(() => run.Document.ModelAbsoluteTolerance)
            from baseline in Prompt.Of("Straight curve for the span", new ObjectRequest(ObjectType.Curve) {
                DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
                Filter = Some<GetObjectGeometryFilter>((found, geometry, _) => found.Attributes.Space is ActiveSpace.ModelSpace
                    && geometry is Curve curve && curve.IsLinear(tolerance)),
            }, picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Map(curve =>
                (Line: new Line(curve.PointAtStart, curve.PointAtEnd), View: Optional(picks[0].SelectionView()))))
                .Ask(run.Document)
            from view in IO.lift(() => (baseline.View || Optional(run.Document.Views.ActiveView)).ToFin(Fault.Of(RhinoReason.Missing, nameof(RhinoView))))
            from port in Scopes.Acquired(Calls.Of(() => view.ActiveViewport))
            let anchor = stage.BothSides ? baseline.Line.PointAt(0.5) : baseline.Line.From
            from ground in IO.lift(() => ArchGround.Of(new PointPick(anchor, run.Document.ModelUnits, Some(ViewFrame.Of(port)))))
            let placed = stage with { Site = Some<PlacementSite>(new PlacementSite.Springing(ground)) }
            from seed in IO.lift(placed.Begun)
            from length in IO.lift(() => ArchGuides.Span.Domain(seed).Admitted(baseline.Line.Length * stage.Metres, RhinoQuantities.Of(run.Document)))
            from span in IO.lift(() => seed.Spanned(0d, (draft, _) => ArchSpan.Validated(baseline.Line.From, baseline.Line.To, draft.Normal)))
            from next in Spanned(run, placed, ground, span)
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
        => from read in ArchState.Read(run.Document, includeSelected: true)
           let memory = run.Stored(s_remembered, fallback)
           from start in run.Mode switch {
               RunMode.Scripted => IO.pure(fallback with { Plane = ArchPlane.CPlane }),
               RunMode.Interactive => memory.Read,
           }
           from placed in new Stages<Placing, PlacedArch>(start with { Named = false, Metres = read.Metres, Beside = read.All }, stage => Next(run, stage)) {
               PropertiesAt = Some<Func<Placing, Seq<Property<Placing>>>>(stage => stage.Site.Exists(static site => site is PlacementSite.Review)
                   ? Conversions.Present<Property<Placing>>(stage.Wall.IsSome, s_opening).ToSeq()
                   : s_options.Filter(option => option.Offered(stage)).Map(static option => option.Value)),
               Rewind = static (current, previous) => current with { Site = previous.Site },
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
