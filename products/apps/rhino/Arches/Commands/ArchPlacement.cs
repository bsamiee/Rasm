using Arches.Masonry;
using Arches.Placement;
using Arches.Profiles;
using Arches.Viewport;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static (Property<Placing> Value, Func<Placing, bool> Offered) Dimension<T>(
        Property<ArchState, T> member, Domain<T> beforeSpan, Func<ArchShape, bool>? shape = null, bool masonry = true) where T : notnull {
        bool Offered(ArchShape arch) => shape?.Invoke(arch) ?? true;
        return (new Property<Placing, T>(member.Key, member.Name,
            placing => placing.Edits.Find(member.Key).Bind(static edit => edit is PlacementEdit.Value<T> pending ? Some(pending.Target) : None)
                || placing.Shown.Bind(member.Read)) {
            Help = member.Help,
            Domain = placing => placing.Shown.Map(member.Domain).IfNone(beforeSpan),
            Write = Some<Func<Placing, T, Fin<Placing>>>((placing, value) =>
                placing.Shown.Traverse(state => member.Written(state, value)).As().Map(_ => placing with {
                    Edits = placing.Edits.AddOrUpdate(member.Key, new PlacementEdit.Value<T>(member, value, Offered, masonry)),
                })),
        },
            placing => (!masonry || placing.Stones) && Offered(placing.Shape)
                && (member.Key != ArchParameters.Depth.Key || placing.CuttingWall.IsNone));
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
        Domain = static _ => ArchParameters.LobeCount,
    };

    private static readonly Property<Placing, bool> s_stones = Property.Of(static (Placing placing) => placing.Stones);

    private static readonly Property<Placing, ArchPlane> s_plane = Property.Of(static (Placing placing) => placing.Plane);
    private static readonly Property<Placing, bool> s_opening = Property.Of(static (Placing placing) => placing.Opening);

    private static readonly Domain<double>.Measured s_length = new(Scale.Length);
    private static readonly Domain<double>.Measured s_angle = new(Scale.Angle);
    private static readonly Domain<int>.Measured s_count = new(Scale.Count);

    private static readonly Seq<(Property<Placing> Value, Func<Placing, bool> Offered)> s_dimensions = [
        Dimension(ArchParameters.Stilt, s_length, masonry: false),
        Dimension(ArchParameters.Tilt, s_angle, masonry: false),
        Dimension(ArchParameters.Ring, s_length),
        Dimension(ArchParameters.Foot, s_length, static shape => shape.Type.Focus.IsNone),
        Dimension(ArchParameters.Depth, s_length),
        Dimension(ArchParameters.Keystone, new Domain<bool>.Any()),
        Dimension(ArchParameters.Count, s_count),
        Dimension(ArchParameters.Joint, s_length),
        Dimension(ArchParameters.KeyProjection, s_length),
        Dimension(ArchParameters.KeyWidth, new Domain<double>.Measured(Scale.Free)),
        Dimension(ArchParts.Left.Member, s_angle),
        Dimension(ArchParts.Right.Member, s_angle),
        Dimension(ArchParameters.Slope, ArchParameters.Skewback, static shape => shape.Type.Focus.IsSome),
        Dimension(ArchParameters.Corner, ArchParameters.Corners, static shape => shape.Type.Focus.IsNone && shape.Profile.Pointed),
        Dimension(ArchParameters.Pier, s_length, masonry: false),
        Dimension(ArchParameters.Bays, s_count, masonry: false),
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

    private static readonly Property<Placing, ArchRing> s_ring = Property.Of(static (Placing placing) => placing.Ring);
    private static readonly Key s_deepest = Property.Of(static (ArchRing ring) => ring.Deepest).Key;
    private static readonly HashSet<Key> s_derivedDimensions = HashSet(
        Property.Of(static (ArchRing ring) => ring.Foot).Key, Property.Of(static (ArchRing ring) => ring.KeyProjection).Key);

    private static readonly Seq<Property<Placing>> s_remembered =
        Seq<Property<Placing>>(Type, s_crown, s_lobes, s_plane, s_stones,
            Property.Of(static (Placing placing) => placing.Row.Bays), Property.Of(static (Placing placing) => placing.StiltRatio))
        + toSeq(Property.Derived<ArchRing>().Filter(property => !s_derivedDimensions.Contains(property.Key)).OrderBy(property => property.Key == s_deepest)
            .Select(property => property.Under<Placing>(s_ring.Read, s_ring.Written) with { Key = property.Key.Under(s_ring.Key) }));

    // --- [PROMPTS]

    private static Prompt<StageStep<Placing, PlacedArch>> Next(CommandRun run, Placing stage)
        => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review => Reviewing(run.Document, stage, review),
                PlacementSite.Span span => Held("Crown of arch or rise", ArchParameters.Rise, stage.Risen(span),
                    state => Prepare(run, stage, span.Ground, state)),
                PlacementSite.Springing springing => stage.Begun.Match(
                    Succ: begun => Held("End of span", stage.BothSides ? ArchParameters.BothFeet : ArchParameters.Span, begun,
                        state => Spanned(run, stage, springing.Ground, state)),
                    Fail: _ => Started(run, stage)),
            },
            None: () => Started(run, stage));

    private static IO<StageStep<Placing, PlacedArch>> Prepare(CommandRun run, Placing stage, ArchGround ground, ArchState state) {
        Arch candidate = state.Arch with { Span = state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span) };
        (ArchState final, Seq<PlacementRefusal> refusals) = stage.Proportioned(candidate);
        QuantityFormat format = RhinoQuantities.Of(run.Document);
        bool review = run.Mode is RunMode.Interactive && (stage.Stones || stage.CuttingWall.IsSome);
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
        => stage.CuttingWall.Match(
            Some: wall => WallOpening.Check(doc, wall, candidate),
            None: () => IO.lift(() => (candidate with { Wall = None }).Accepted(doc.ModelAbsoluteTolerance)))
            .Map(arch => (StageStep<Placing, PlacedArch>)new StageStep<Placing, PlacedArch>.Done(new PlacedArch(stage, arch, notes)));

    private static Prompt<StageStep<Placing, PlacedArch>> Reviewing(RhinoDoc doc, Placing stage, PlacementSite.Review review) {
        bool opening = stage.CuttingWall.IsSome;
        Seq<Property<ArchState>> properties = toSeq(ArchParts.All.Filter(handle => handle.Offered(review.Snapshot)).Map(static handle => handle.Value)
            .Filter(property => !opening || property.Key != ArchParameters.Depth.Key)
            .DistinctBy(static property => property.Key)).Strict();
        IO<StageStep<Placing, PlacedArch>> Reopened()
            => from snapshot in review.Source.Read
               select (StageStep<Placing, PlacedArch>)new StageStep<Placing, PlacedArch>.Next(stage with {
                   Site = Some<PlacementSite>(review with { Snapshot = snapshot.Head.IfNone(review.Snapshot) }),
               }) { Undoable = false };
        IO<StageStep<Placing, PlacedArch>> Changed(Commit<ArchState> change) => review.Source.Write(change).Bind(_ => Reopened());
        WidgetDefinition<ArchState> drawing = ArchWidget.Review;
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
            from length in IO.lift(() => ArchParameters.Span.Domain(seed).Admitted(baseline.Line.Length * stage.Metres, RhinoQuantities.Of(run.Document)))
            from span in IO.lift(() => seed.Spanned(0d, (draft, _) => ArchSpan.Validated(baseline.Line.From, baseline.Line.To, draft.Normal)))
            from next in Spanned(run, placed, ground, span)
            select next).Bracket();

    private static Prompt<StageStep<Placing, PlacedArch>> Held(
        string prompt, Property<ArchState> value, ArchState start, Func<ArchState, IO<StageStep<Placing, PlacedArch>>> then)
        => Prompt.Of(prompt, new WidgetRequest<ArchState>(ArchWidget.Prompted, start) { Holding = Some(value) }, then);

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
