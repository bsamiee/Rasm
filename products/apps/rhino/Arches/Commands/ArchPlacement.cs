using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static (Property<PlacementSession> Value, Func<PlacementSession, bool> Offered) Dimension<T>(
        Property<ArchState, T> member, Domain<T> beforeSpan, Func<ArchShape, bool>? shape = null, bool masonry = true) where T : notnull {
        bool Offered(ArchShape arch) => shape?.Invoke(arch) ?? true;
        return (new Property<PlacementSession, T>(member.Key, member.Name,
            placing => placing.Edits.Find(member.Key).Bind(static edit => edit is PlacementEdit.Value<T> pending ? Some(pending.Target) : None)
                || placing.Shown.Bind(member.Read)) {
            Help = member.Help,
            Domain = placing => placing.Shown.Map(member.Domain).IfNone(beforeSpan),
            Write = Some<Func<PlacementSession, T, Fin<PlacementSession>>>((placing, value) =>
                placing.Shown.Traverse(state => member.Written(state, value)).As().Map(_ => placing with {
                    Edits = placing.Edits.AddOrUpdate(member.Key, new PlacementEdit.Value<T>(member, value, Offered, masonry)),
                })),
        },
            placing => (!masonry || placing.Stones) && Offered(placing.Shape)
                && (member.Key != ArchParameters.Depth.Key || placing.CuttingWall.IsNone));
    }

    public static Property<PlacementSession, ArchType> Type { get; } = Property.Of(
        static (PlacementSession placing) => placing.Type,
        static (placing, type) => placing.Taking(type)) with {
        Domain = static placing => new Domain<ArchType>.Offered(placing.Type.Family.Types),
    };

    public static Property<PlacementSession, bool> BothSides { get; } = Property.Of(static (PlacementSession placing) => placing.BothSides);

    private static readonly Property<PlacementSession, ArchCrown> s_crown =
        Property.Of(static (PlacementSession placing) => placing.Crown, static (placing, crown) => placing with { Shape = placing.Shape.Crowned(crown) }) with {
            Domain = static placing => new Domain<ArchCrown>.Offered(placing.Type.Crowns),
        };

    private static readonly Property<PlacementSession, int> s_lobes = Property.Of(
        static (PlacementSession placing) => placing.Lobes, static (placing, lobes) => placing with { Shape = placing.Shape.Lobed(lobes) }) with {
        Domain = static _ => ArchParameters.LobeCount,
    };

    private static readonly Property<PlacementSession, bool> s_stones = Property.Of(static (PlacementSession placing) => placing.Stones);

    private static readonly Property<PlacementSession, ArchPlane> s_plane = Property.Of(static (PlacementSession placing) => placing.Plane);
    private static readonly Property<PlacementSession, bool> s_opening = Property.Of(static (PlacementSession placing) => placing.Opening);

    private static readonly Domain<double>.Measured s_length = new(Scale.Length);
    private static readonly Domain<double>.Measured s_angle = new(Scale.Angle);
    private static readonly Domain<int>.Measured s_count = new(Scale.Count);

    private static readonly Seq<(Property<PlacementSession> Value, Func<PlacementSession, bool> Offered)> s_dimensions = [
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

    private static readonly Seq<(Property<PlacementSession> Value, Func<PlacementSession, bool> Offered)> s_options = [
        (Type, static _ => true),
        (s_crown, static placing => placing.Type.Crowns.Count > 1),
        (s_lobes, static placing => placing.Type.Lobes.IsSome),
        (BothSides, static placing => placing.Site.IsNone),
        (s_plane, static placing => placing.AtSpan.IsNone),
        (Property.Of(static (PlacementSession placing) => placing.Flip), static placing => placing.Site.IsSome),
        (s_stones, static _ => true),
        .. s_dimensions,
        (s_opening, static placing => placing.Site.IsNone || placing.Wall.IsSome),
    ];

    internal static Seq<Key> DimensionOrder { get; } = s_dimensions.Map(static option => option.Value.Key).Strict();

    private static readonly Property<PlacementSession, ArchRing> s_ring = Property.Of(static (PlacementSession placing) => placing.Ring);
    private static readonly Key s_deepest = Property.Of(static (ArchRing ring) => ring.Deepest).Key;
    private static readonly HashSet<Key> s_derivedDimensions = HashSet(
        Property.Of(static (ArchRing ring) => ring.Foot).Key, Property.Of(static (ArchRing ring) => ring.KeyProjection).Key);

    private static readonly Seq<Property<PlacementSession>> s_remembered =
        Seq<Property<PlacementSession>>(Type, s_crown, s_lobes, s_plane, s_stones,
            Property.Of(static (PlacementSession placing) => placing.Row.Bays), Property.Of(static (PlacementSession placing) => placing.StiltRatio))
        + toSeq(Property.Derived<ArchRing>().Filter(static property => !s_derivedDimensions.Contains(property.Key)).OrderBy(static property => property.Key == s_deepest)
            .Select(static property => property.Under<PlacementSession>(s_ring.Read, s_ring.Written) with { Key = property.Key.Under(s_ring.Key) }));

    // --- [PROMPTS]

    private static Prompt<StageStep<PlacementSession, PlacedArch>> Next(CommandRun run, PlacementSession stage)
        => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review => Reviewing(run.Document, stage, review),
                PlacementSite.Span span => Held("Crown of arch or rise", ArchParameters.Rise, stage.Risen(span), span.Ground.View.Viewport,
                    state => Prepare(run, stage, span.Ground, state)),
                PlacementSite.Springing springing => stage.Begun.Match(
                    Succ: begun => Held("End of span", stage.BothSides ? ArchParameters.BothFeet : ArchParameters.Span, begun, springing.Ground.View.Viewport,
                        state => Spanned(run, stage, springing.Ground, state)),
                    Fail: _ => Started(run, stage)),
            },
            None: () => Started(run, stage));

    private static IO<StageStep<PlacementSession, PlacedArch>> Prepare(CommandRun run, PlacementSession stage, ArchGround ground, ArchState state) {
        (ArchState final, Seq<PlacementRefusal> refusals) = stage.Proportioned(state.Arch);
        bool review = run.Mode is RunMode.Interactive && (stage.Stones || stage.CuttingWall.IsSome);
        QuantityFormat format = RhinoQuantities.Of(run.Document);
        return (review, refusals.ForAll(static refusal => refusal.Adjustment.IsSome)) switch {
            (_, false) => Retrying(Error.New(string.Join(System.Environment.NewLine, refusals.Map(refusal => refusal.Written(format))))),
            (false, true) => Finished(run.Document, stage, final.Arch, refusals),
            (true, true) => (from valid in IO.lift(() => final.Arch.Accepted(run.Document.ModelAbsoluteTolerance))
                             let shown = final.With(valid)
                             let opening = stage.CuttingWall.IsSome
                             let uncut = opening && stage.Stones ? (stage with { Opening = false }).Proportioned(state.Arch).State.Arch : valid
                             let draft = new PlacementSite.Review(ground, shown, StateSource.Held(shown), refusals) {
                                 FreeDepth = uncut.Ring.Map(ring => (ring.Depth, uncut.OutwardDepth)),
                             }
                             select (StageStep<PlacementSession, PlacedArch>)new StageStep<PlacementSession, PlacedArch>.Next(stage with { Site = draft }))
                | @catch(Refusible, Retrying),
        };
    }

    private static bool Refusible(Error error) => error.IsExpected && !error.IsCancellation && !error.EndsCommand;

    private static IO<StageStep<PlacementSession, PlacedArch>> Retrying(Error error)
        => IO.pure<StageStep<PlacementSession, PlacedArch>>(new StageStep<PlacementSession, PlacedArch>.Retry(error));

    private static IO<StageStep<PlacementSession, PlacedArch>> Finished(RhinoDoc doc, PlacementSession stage, Arch candidate, Seq<PlacementRefusal> notes)
        => stage.CuttingWall.Match(
            Some: wall => WallAt(doc, wall).Bind(found => WallOpening.Check(doc, found, candidate)),
            None: () => IO.lift(() => (candidate with { Wall = None }).Accepted(doc.ModelAbsoluteTolerance)))
            .Map(arch => (StageStep<PlacementSession, PlacedArch>)new StageStep<PlacementSession, PlacedArch>.Done(new PlacedArch(stage, arch, notes)))
            | @catch(Refusible, Retrying);

    private static IO<ArchState> Current(PlacementSite.Review review)
        => review.Source.Read.Bind(static snapshot => IO.lift(snapshot.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(PlacementSite.Review)))));

    private static StageStep<PlacementSession, PlacedArch> Revised(PlacementSession stage, PlacementSite.Review review, ArchState current)
        => new StageStep<PlacementSession, PlacedArch>.Next(stage with { Site = review with { Snapshot = current } }) { Undoable = false };

    private static IO<StageStep<PlacementSession, PlacedArch>> Changed(CommandRun run, PlacementSession stage, Commit<PlacementSession> change)
        => IO.lift(change.Change(stage)).Bind(next => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review when stage.Opening != next.Opening => OpeningChanged(next, review),
                PlacementSite.Span span when stage.Type != next.Type && next.Type.Own.IsNone
                    => Prepare(run, next, span.Ground, next.Risen(span)),
                PlacementSite.Springing or PlacementSite.Span or PlacementSite.Review => Updated(next),
            },
            None: () => Updated(next)));

    private static IO<StageStep<PlacementSession, PlacedArch>> Updated(PlacementSession stage)
        => IO.pure<StageStep<PlacementSession, PlacedArch>>(new StageStep<PlacementSession, PlacedArch>.Next(stage) { Undoable = false });

    private static IO<StageStep<PlacementSession, PlacedArch>> OpeningChanged(PlacementSession stage, PlacementSite.Review review)
        => from current in Current(review)
           let uncut = stage.Opening ? current.Arch.Ring.Map(ring => (Distance: ring.Depth, Outward: current.Arch.OutwardDepth)) : review.FreeDepth
           let depth = stage.Opening ? review.Ground.Wall.Map(static wall => (Distance: wall.Depth, Outward: false)) : uncut
           from changed in review.Source.Write(new Commit<ArchState>(s_opening.Name, state => depth.Match(
               Some: held => state.Fitted(state.Arch with {
                   Ring = state.Arch.Ring.Map(ring => ring with { Depth = held.Distance }),
                   OutwardDepth = held.Outward,
               }),
               None: () => state)))
           from shown in Current(review)
           select Revised(stage, review with { FreeDepth = uncut, Refusals = [] }, shown);

    private static Prompt<StageStep<PlacementSession, PlacedArch>> Reviewing(RhinoDoc doc, PlacementSession stage, PlacementSite.Review review) {
        bool opening = stage.CuttingWall.IsSome;
        Seq<Property<ArchState>> properties = toSeq(ArchParts.All.Filter(handle => handle.Offered(review.Snapshot)).Map(static handle => handle.Value)
            .Filter(property => !opening || property.Key != ArchParameters.Depth.Key)
            .DistinctBy(static property => property.Key)).Strict();
        IO<StageStep<PlacementSession, PlacedArch>> Reopened() => Current(review).Map(state => Revised(stage, review with { Refusals = [] }, state));
        IO<StageStep<PlacementSession, PlacedArch>> Edited(Commit<ArchState> change) => review.Source.Write(change).Bind(_ => Reopened());
        Seq<Rasm.Skia.Interfaces.Command<ArchState>> rows = opening ? [] : ArchEditing.RowOptions(doc, review.Source, review.Source.Apply);
        return Prompt.Of("Review the arch or press Enter to place it", new WidgetRequest<ArchState>(
            opening ? ArchWidget.Opening : ArchWidget.Review, review.Source),
            state => Finished(doc, stage, state.Arch, state.Arch == review.Snapshot.Arch ? review.Refusals : [])) with {
            Options = PromptOptions.Of(properties, review.Snapshot, Edited, rows, Some(Reopened)),
        };
    }

    private static IO<StageStep<PlacementSession, PlacedArch>> Spanned(CommandRun run, PlacementSession stage, ArchGround ground, ArchState state)
        => state.Type.Own.IsSome
            ? IO.lift(stage.Reached(state)).Map(static StageStep<PlacementSession, PlacedArch> (reached) => new StageStep<PlacementSession, PlacedArch>.Next(reached))
            : Prepare(run, stage, ground, state);

    private static Prompt<StageStep<PlacementSession, PlacedArch>> Started(CommandRun run, PlacementSession stage)
        => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest {
            Faces = Some<Func<FaceHit, bool>>(ArchGround.Surface),
            Preview = Some<Func<PointMove, Widget>>(move => move.View.Space == Space.Model
                ? GuideDrawing.Aimed(move, ArchGround.Resolved(move.Resolved, move.View, move.Face), stage.Plane) : Widget.Empty),
        }, pick => Ground(run.Document, pick).Bind(ground => IO.lift(stage.At(ground)))
            .Map(static StageStep<PlacementSession, PlacedArch> (grounded) => new StageStep<PlacementSession, PlacedArch>.Next(grounded))) with {
            Options = PromptOptions.Choose("FromLine", _ => FromLine(run, stage)),
        };

    private static IO<ArchGround> Ground(RhinoDoc doc, PointPick pick)
        => pick.View.Match(
            Some: _ => IO.lift(() => ArchGround.Of(pick)),
            None: () => Frame(doc, new ViewportTarget.Active()).Bind(frame => IO.lift(() => ArchGround.Of(pick, frame))));

    private static IO<ViewFrame> Frame(RhinoDoc doc, ViewportTarget target)
        => doc.IsHeadless ? IO.pure(ArchGround.Coordinates)
            : Viewports.With(doc, target, static row => IO.lift(() => ViewFrame.Of(row.Viewport)));

    private static ViewportTarget SelectionViewport(RhinoDoc doc, ObjRef picked)
        => Optional(picked.SelectionView()).Match<ViewportTarget>(
            Some: view => picked.SelectionViewDetailSerialNumber() is > 0u and var serial
                && RhinoObject.FromRuntimeSerialNumber(serial) is DetailViewObject detail && detail.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                ? new ViewportTarget.Detail(detail.Id) : new ViewportTarget.Serial(view.RuntimeSerialNumber),
            None: static () => new ViewportTarget.Active());

    private static IO<StageStep<PlacementSession, PlacedArch>> FromLine(CommandRun run, PlacementSession stage)
        => from tolerance in IO.lift(() => run.Document.ModelAbsoluteTolerance)
           from baseline in Prompt.Of("Straight curve for the span", new ObjectRequest(ObjectType.Curve) {
               DeselectAllBeforePostSelect = false, UnselectObjectsOnExit = true,
               Filter = Some<GetObjectGeometryFilter>((found, geometry, _) => found.Attributes.Space is ActiveSpace.ModelSpace
                   && geometry is Curve curve && curve.IsLinear(tolerance)),
           }, picks => Scopes.Acquired(Calls.Of(() => picks[0].Curve())).Map(curve =>
               (Line: new Line(curve.PointAtStart, curve.PointAtEnd), View: SelectionViewport(run.Document, picks[0]))).Bracket())
               .Ask(run.Document)
           from view in Frame(run.Document, baseline.View)
           let anchor = stage.BothSides ? baseline.Line.PointAt(0.5d) : baseline.Line.From
           from ground in IO.lift(() => ArchGround.Of(new PointPick(anchor, run.Document.ModelUnits, Some(view))))
           from placed in IO.lift(stage.At(ground))
           from seed in IO.lift(placed.Begun)
           from length in IO.lift(() => ArchParameters.Span.Domain(seed).Admitted(baseline.Line.Length * stage.Metres, RhinoQuantities.Of(run.Document)))
           from span in IO.lift(() => seed.Spanned(0d, (_, _) => ground.Baseline(baseline.Line, stage.Plane)))
           from next in Spanned(run, placed, ground, span)
           select next;

    private static Prompt<StageStep<PlacementSession, PlacedArch>> Held(string prompt, Property<ArchState> value, ArchState start,
        ViewportTarget viewport, Func<ArchState, IO<StageStep<PlacementSession, PlacedArch>>> then)
        => Prompt.Of(prompt, new WidgetRequest<ArchState>(ArchWidget.Prompted, start) { Holding = Some(value), Viewport = Some(viewport) }, then);

    private static IO<RhinoObject> WallAt(RhinoDoc doc, ObjectRevision wall)
        => IO.lift(() => doc.Objects.FindId(wall.Id) is { IsDeleted: false } live && live.RuntimeSerialNumber == wall.RuntimeSerialNumber
            ? Fin.Succ(live) : Fault.Of(RhinoReason.Mismatched, wall));

    // --- [COMMANDS]

    public static FrozenDictionary<ArchFamily, CommandDefinition> Definitions { get; } = ArchFamily.Items.ToFrozenDictionary(static family => family, static family => {
        string name = family.Key + nameof(Arch);
        PlacementSession first = PlacementSession.First(family);
        return new CommandDefinition(name, new CommandInput.Document(run => Placed(run, family, first)) {
            Properties = CommandProperties.Of(Some(first), s_options.Map(static option => option.Value)),
        }) {
            Presentation = new(name) { Caption = family.Title, Help = $"{family.Title} Arch: {family.Forms}", Icon = ArchesPlugIn.Icon(first.Type.Key) },
            History = Some(WallOpening.History),
        };
    });

    private static IO<Unit> Placed(CommandRun run, ArchFamily family, PlacementSession fallback)
        => from read in ArchState.Read(run.Document, includeSelected: true)
           let memory = run.Stored(s_remembered, fallback)
           from start in run.Mode switch {
               RunMode.Scripted => IO.pure(fallback with { Plane = ArchPlane.CPlane }),
               RunMode.Interactive => memory.Read,
           }
           from placed in new Stages<PlacementSession, PlacedArch>(start with { Named = false, Metres = read.Metres, Beside = read.All }, stage => Next(run, stage)) {
               PropertiesAt = Some<Func<PlacementSession, Seq<Property<PlacementSession>>>>(stage => stage.Site.Exists(static site => site is PlacementSite.Review)
                   ? Conversions.Present<Property<PlacementSession>>(stage.Wall.IsSome, s_opening).ToSeq()
                   : s_options.Filter(option => option.Offered(stage)).Map(static option => option.Value)),
               Rewind = static (current, previous) => current with { Site = previous.Site },
               Changed = (stage, change) => Changed(run, stage, change),
           }.Ask(run.Document)
           from added in run.Commit($"{family.Title} arch", EditTransaction.Run(transaction =>
               from wall in placed.Wall.Traverse(revision => WallAt(run.Document, revision)).As()
               from id in ArchObjects.Definition.Add(run.Document, placed.Arch, transaction)
               from opened in wall.Map(found => WallOpening.Open(run, found.Id, [id], transaction)).IfNone(unitIO)
               from selected in ArchEditing.Selected(run.Document, [id])
               select unit))
           let format = RhinoQuantities.Of(run.Document)
           let final = new ArchState(placed.Arch, [], read.Metres)
           from said in CommandRun.Tell($"{placed.Arch.Shape.Type.Title} · {ArchParameters.Span.Said(final, format)} · {ArchParameters.Rise.Said(final, format)}")
           from told in placed.Refusals.IterM(refusal => CommandRun.Tell(refusal.Written(format)))
           from stored in when(run.Mode is RunMode.Interactive, memory.Write(placed.Settings.Remembered(placed.Arch))).As()
           select unit;
}
