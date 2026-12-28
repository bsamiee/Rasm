using System.ComponentModel;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Placement;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchPlacement {

    // --- [OPTIONS]

    [Description("A setting of the arch as it is offered while one is placed. What is typed waits until the arch stands far enough to take it")]
    private sealed record Dimension(PropertyHandle<ArchState> Handle) : IShapeReader<Property<PlacementSession>> {
        public bool Offered(PlacementSession placing) => Handle.Offered(placing.Settled) && (Handle.Value.Key != ArchParameters.Depth.Key || placing.Cut.IsNone);

        public Property<PlacementSession> Read<T>() where T : notnull {
            Property<ArchState, T> member = (Property<ArchState, T>)Handle.Value;
            return new Property<PlacementSession, T>(member.Key, member.Name,
                placing => placing.Edits.Find(member.Key).Bind(static edit => edit.Target is T typed ? Some(typed) : None) || placing.Shown.Bind(member.Read)) {
                Help = member.Help,
                Domain = placing => member.Domain(placing.Settled),
                Write = Some<Func<PlacementSession, T, Fin<PlacementSession>>>((placing, value) => placing.Shown.Traverse(state => member.Written(state, value)).As()
                    .Map(_ => placing with { Edits = placing.Edits.AddOrUpdate(member.Key, PlacementEdit.Of(member, value, Handle.Offered)) })),
            };
        }
    }

    public static Property<PlacementSession, ArchType> Type { get; } = Property.Of(static (PlacementSession placing) => placing.Type, static (placing, type) => placing.Taking(type)) with {
        Domain = static _ => ArchParameters.Types,
    };

    private static Property<PlacementSession, T> Shaped<T>(Property<ArchState, T> member, Func<PlacementSession, ArchShape, PlacementSession> taking) where T : notnull
        => member.Under<PlacementSession>(static placing => new ArchState(new Arch(placing.Shape, ArchSpan.Unit), [], 1d), (placing, state) => taking(placing, state.Arch.Shape));

    private static readonly Property<PlacementSession, ArchCrown> s_crown = Shaped(ArchParameters.Crown, static (placing, crowned) => placing with { Shape = crowned });
    private static readonly Property<PlacementSession, int> s_lobes = Shaped(ArchParameters.Lobes, static (placing, lobed) => placing with { Shape = lobed });

    private static readonly Property<PlacementSession, ArchFamily> s_family = new(ArchParameters.Family.Key, ArchParameters.Family.Name, static placing => placing.Type.Family) {
        Write = Some<Func<PlacementSession, ArchFamily, Fin<PlacementSession>>>(static (placing, family) => placing.Taking(family.Types[0]) with { Named = false }),
    };

    private static readonly Property<PlacementSession, double> s_rise = new(ArchParameters.Rise.Key, ArchParameters.Rise.Name, static placing => placing.Height) {
        Help = "Height of the crown over the feet",
        Domain = static _ => new Domain<double>.Measured(Scale.Length with { Signed = true }),
        Write = Some<Func<PlacementSession, double, Fin<PlacementSession>>>(static (placing, rise) => placing with { Height = Some(rise) }),
    };

    public static Property<PlacementSession, bool> BothSides { get; } = Property.Of(static (PlacementSession placing) => placing.BothSides);

    private static readonly Property<PlacementSession, bool> s_stones = Property.Of(static (PlacementSession placing) => placing.Stones);
    private static readonly Property<PlacementSession, ArchPlane> s_plane = Property.Of(static (PlacementSession placing) => placing.Plane);
    private static readonly Property<PlacementSession, bool> s_opening = Property.Of(static (PlacementSession placing) => placing.Opening);

    private static readonly HashSet<Key> s_picked = HashSet(ArchParameters.Rise.Key, ArchParameters.Span.Key, ArchParameters.Heading.Key, ArchParameters.Pier.Key, ArchParameters.Thrust.Key,
        ArchParameters.Type.Key, ArchParameters.Name.Key, ArchParameters.Crown.Key, ArchParameters.Lobes.Key);

    private static readonly Seq<Dimension> s_dimensions = toSeq(ArchParts.All.Filter(static handle => !s_picked.Contains(handle.Value.Key)).Map(static handle => new Dimension(handle))
        .OrderBy(static setting => setting.Handle.Value switch {
            Property<ArchState, bool> value when value.Key == ArchParameters.OneSpringer.Key || value.Key == ArchParameters.JambsFollow.Key => 2,
            Property<ArchState, bool> => 0,
            _ => 1,
        })).Strict();

    private static readonly Seq<(Property<PlacementSession> Value, Func<PlacementSession, bool> Offered)> s_options = [
        (s_family, static _ => true),
        (Type, static _ => true),
        (Shaped(ArchParameters.Name, static (placing, named) => placing.Taking(named.Type, Some(named.Rise))), static _ => true),
        (s_rise, static placing => placing.AtSpan.IsNone && placing.Type.Reach.IsSome),
        (s_crown, static placing => placing.Type.Crowns.Count > 1),
        (s_lobes, static placing => placing.Type.Lobes.IsSome),
        (BothSides, static placing => placing.Site.IsNone),
        (s_plane, static placing => placing.AtSpan.IsNone),
        (Property.Of(static (PlacementSession placing) => placing.Flip), static placing => placing.Site.IsSome),
        (s_stones, static _ => true),
        .. s_dimensions.Map<(Property<PlacementSession>, Func<PlacementSession, bool>)>(static setting => (setting.Handle.Value.Open(setting), setting.Offered)),
        (s_opening, static placing => placing.Site.IsNone || placing.Wall.IsSome),
    ];

    internal static Seq<Key> DimensionOrder { get; } = s_dimensions.Map(static setting => setting.Handle.Value.Key).Strict();

    private static readonly Property<PlacementSession, ArchRing> s_ring = Property.Of(static (PlacementSession placing) => placing.Ring.Share);
    private static readonly HashSet<Key> s_derivedDimensions = HashSet(
        Property.Of(static (ArchRing ring) => ring.Foot).Key, Property.Of(static (ArchRing ring) => ring.KeyProjection).Key, Property.Of(static (ArchRing ring) => ring.KeyDrop).Key);

    // --- [PROMPTS]

    private static Prompt<PlacementSession> Asked(CommandRun run, PlacementSession stage)
        => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review => Reviewing(run.Document, stage, review),
                PlacementSite.Span span => Held(run.Document, stage, "Crown of arch or rise", ArchParameters.Rise, stage.Risen(span.Draft), Some(stage.Risen(span.Draft)), span.Ground,
                    state => Prepare(run, stage, span.Ground, state)),
                PlacementSite.Springing or PlacementSite.Placed => stage.Begun.Match(
                    Succ: begun => Held(run.Document, stage, "End of span", stage.BothSides ? ArchParameters.BothFeet : ArchParameters.Span, begun, stage.Repeated, site.Ground,
                        state => Spanned(run, stage, site.Ground, state)),
                    Fail: _ => Started(run, stage)),
            },
            None: () => Started(run, stage));

    private static Next<PlacementSession, PlacementSession> Step(PlacementSession next)
        => next.Editing || next.Site.Exists(static site => site is PlacementSite.Placed)
            ? Next.Done<PlacementSession, PlacementSession>(next) : Next.Loop<PlacementSession, PlacementSession>(next);

    private static Request<ArchState> Cutting(PlacementSession stage, WidgetRequest<ArchState> request)
        => stage.Cut.Match<Request<ArchState>>(
            Some: wall => Prompt.Opened<ArchState>(doc => WallAt(doc, wall.Revision).Bind(found => WallOpening.Preview(doc, found)).Map<Request<ArchState>>(cut =>
                request with { Definition = request.Definition with { Of = state => request.Definition.Of(state) + cut(state.Value.Arch) } })),
            None: () => request);

    private static Prompt<PlacementSession> Held(RhinoDoc doc, PlacementSession stage, string text, Property<ArchState, double> value,
        ArchState start, Option<ArchState> repeated, ArchGround ground, Func<ArchState, IO<PlacementSession>> then) {
        Prompt<PlacementSession> asked = Prompt.Of(text, Cutting(stage, new WidgetRequest<ArchState>(ArchWidget.Prompted, start) {
            Holding = Some<Property<ArchState>>(value), Viewport = Some<ViewportTarget>(ground.View.Viewport),
        }), then);
        return repeated.Bind(state => value.Read(state).Map(length => asked.OnEnter(then(state), RhinoQuantities.Of(doc).Write(Scale.Length.Notation, length)))).IfNone(asked);
    }

    private static IO<PlacementSession> Prepare(CommandRun run, PlacementSession stage, ArchGround ground, ArchState state) {
        (ArchState final, Seq<PlacementRefusal> refusals) = stage.Proportioned(state.Arch);
        bool review = run.Mode is RunMode.Interactive && (stage.Stones || stage.Cut.IsSome);
        QuantityFormat format = RhinoQuantities.Of(run.Document);
        return (review, refusals.ForAll(static refusal => refusal.Adjusted)) switch {
            (_, false) => IO.fail<PlacementSession>(Error.New(string.Join(System.Environment.NewLine, refusals.Map(refusal => refusal.Written(format))))),
            (false, true) => Finished(run.Document, stage, ground, final.Arch, refusals),
            (true, true) => from valid in IO.lift(() => final.Arch.Accepted(run.Document.ModelAbsoluteTolerance))
                            let shown = final.With(valid)
                            let uncut = stage.Cut.IsSome && stage.Stones ? (stage with { Opening = false }).Proportioned(state.Arch).State.Arch : valid
                            select stage with {
                                Site = new PlacementSite.Review(ground, shown, StateSource.Held(shown), refusals) { FreeDepth = uncut.Ring.Map(ring => (ring.Depth, uncut.OutwardDepth)) },
                            },
        };
    }

    private static IO<PlacementSession> Finished(RhinoDoc doc, PlacementSession stage, ArchGround ground, Arch candidate, Seq<PlacementRefusal> notes)
        => stage.Cut.Match(
            Some: wall => WallAt(doc, wall.Revision).Bind(found => WallOpening.Check(doc, found, candidate)),
            None: () => IO.lift(() => (candidate with { Wall = None }).Accepted(doc.ModelAbsoluteTolerance)))
            .Map(arch => stage with { Site = new PlacementSite.Placed(ground, arch, notes) });

    private static IO<ArchState> Current(PlacementSite.Review review)
        => review.Source.Read.Bind(static snapshot => IO.lift(snapshot.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(PlacementSite.Review)))));

    private static IO<PlacementSession> Changed(CommandRun run, PlacementSession stage, Commit<PlacementSession> change)
        => IO.lift(change.Change(stage)).Bind(next => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review when stage.Opening != next.Opening => OpeningChanged(next, review),
                PlacementSite.Span span when stage.Type != next.Type && next.Type.Own.IsNone => Prepare(run, next, span.Ground, next.Risen(span.Draft)),
                PlacementSite.Springing or PlacementSite.Span or PlacementSite.Review or PlacementSite.Placed => IO.pure(next),
            },
            None: () => IO.pure(next)));

    private static IO<PlacementSession> OpeningChanged(PlacementSession stage, PlacementSite.Review review)
        => from current in Current(review)
           let uncut = stage.Opening ? current.Arch.Ring.Map(ring => (Distance: ring.Depth, Outward: current.Arch.OutwardDepth)) : review.FreeDepth
           let depth = stage.Opening ? review.Ground.Wall.Map(static wall => (Distance: wall.Depth, Outward: false)) : uncut
           from changed in review.Source.Write(new Commit<ArchState>(s_opening.Name, state => depth.Match(
               Some: held => state.Fitted(state.Arch with { Ring = state.Arch.Ring.Map(ring => ring with { Depth = held.Distance }), OutwardDepth = held.Outward }),
               None: () => state)))
           from shown in Current(review)
           select stage with { Site = review with { FreeDepth = uncut, Refusals = [], Snapshot = shown } };

    private static Prompt<PlacementSession> Reviewing(RhinoDoc doc, PlacementSession stage, PlacementSite.Review review) {
        bool opening = stage.Cut.IsSome;
        Seq<Property<ArchState>> properties = toSeq(ArchParts.All.Filter(handle => handle.Offered(review.Snapshot)).Map(static handle => handle.Value)
            .Filter(property => !opening || property.Key != ArchParameters.Depth.Key)
            .DistinctBy(static property => property.Key)).Strict();
        IO<PlacementSession> Reopened() => Current(review).Map(state => stage with { Site = review with { Refusals = [], Snapshot = state } });
        IO<PlacementSession> Edited(Commit<ArchState> change) => review.Source.Write(change).Bind(_ => Reopened());
        Seq<Command<ArchState>> rows = opening ? [] : ArchEditing.RowOptions(doc, review.Source, review.Source.Write);
        return Prompt.Of("Change the arch, or press Enter to place it", Cutting(stage, new WidgetRequest<ArchState>(opening ? ArchWidget.Opening : ArchWidget.Review, review.Source)),
            state => Finished(doc, stage, review.Ground, state.Arch, state.Arch == review.Snapshot.Arch ? review.Refusals : []))
            .Offering(properties, review.Snapshot, Edited, [.. rows], Some(Reopened));
    }

    private static IO<PlacementSession> Spanned(CommandRun run, PlacementSession stage, ArchGround ground, ArchState state)
        => stage.Height.Match(
            Some: rise => from reached in IO.lift(stage.Reached(state))
                          from risen in IO.lift(reached.AtSpan.ToFin(Fault.Of(RhinoReason.Missing, nameof(PlacementSite.Span)))
                              .Bind(span => ArchParameters.Rise.Written(reached.Risen(span.Draft), rise)))
                          from prepared in Prepare(run, reached, ground, risen)
                          select prepared,
            None: () => state.Type.Own.IsSome ? IO.lift(stage.Reached(state)) : Prepare(run, stage, ground, state));

    private static Prompt<PlacementSession> Started(CommandRun run, PlacementSession stage)
        => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest().OnFaces(ArchGround.Surface)
            .Previewed(pick => pick.View.Filter(static view => view.Space == Space.Model)
                .Map(view => GuideDrawing.Aimed(pick, ArchGround.Resolved(pick.Resolved, view, pick.Face), stage.Plane)).IfNone(Widget.Empty)),
            pick => Ground(run.Document, stage, pick).Bind(ground => IO.lift(stage.At(ground))))
            .Offering(
                (nameof(ArchEditing.Edit), _ => IO.pure(stage with { Editing = true })),
                ("FromLine", _ => FromLine(run, stage)),
                ("Wall", doc => WallOpening.AskWall(doc).Map(wall => stage with { Into = Some(wall), Plane = ArchPlane.Facing })));

    private static IO<ArchGround> Ground(RhinoDoc doc, PlacementSession stage, PointPick pick)
        => from faced in stage.Into.Traverse(wall => WallAt(doc, wall).Map(found => ArchWall.Facing(found, pick.Resolved))).As()
           let placed = pick with { Face = faced.Flatten() || pick.Face }
           from ground in placed.View.Match(
               Some: _ => IO.lift(() => ArchGround.Of(placed)),
               None: () => Frame(doc, ViewportTarget.Active).Bind(frame => IO.lift(() => ArchGround.Of(placed, frame))))
           select ground;

    private static IO<ViewFrame> Frame(RhinoDoc doc, ViewportTarget target)
        => doc.IsHeadless ? IO.pure(ArchGround.Coordinates)
            : Viewports.With(doc, target, static row => IO.lift(() => ViewFrame.Of(row.Viewport)));

    private static ViewportTarget SelectionViewport(RhinoDoc doc, ObjRef picked)
        => Optional(picked.SelectionView()).Match<ViewportTarget>(
            Some: view => picked.SelectionViewDetailSerialNumber() is > 0u and var serial
                && RhinoObject.FromRuntimeSerialNumber(serial) is DetailViewObject detail && detail.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                ? detail.Id : view.MainViewport.Id,
            None: static () => ViewportTarget.Active);

    private static IO<PlacementSession> FromLine(CommandRun run, PlacementSession stage)
        => from tolerance in IO.lift(() => run.Document.ModelAbsoluteTolerance)
           from baseline in Prompt.Of("Line from foot to foot", new ObjectRequest(ObjectType.Curve) {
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

    private static IO<RhinoObject> WallAt(RhinoDoc doc, ObjectRevision wall)
        => IO.lift(() => doc.Objects.FindId(wall.Id) is { IsDeleted: false } live && live.RuntimeSerialNumber == wall.RuntimeSerialNumber
            ? Fin.Succ(live) : Fault.Of(RhinoReason.Mismatched, wall));

    // --- [COMMAND]

    public static CommandDefinition Definition { get; } = CommandDefinition.Of(nameof(Arch), PlacementSession.First(ArchType.Semicircular), Run,
        s_options.Map(static option => option.Value) + ArchEditing.Values.Filter(static value => !s_options.Exists(option => option.Value.Key == value.Key))
            .Map(static value => value.Under<PlacementSession>(static placing => placing.Shown, static (placing, _) => placing)),
        remembered: Some(Seq<Property<PlacementSession>>(Type, s_crown, s_lobes, s_plane, s_stones,
            Property.Of(static (PlacementSession placing) => placing.Row.Bays), Property.Of(static (PlacementSession placing) => placing.Row.Piers),
            Property.Of(static (PlacementSession placing) => placing.Row.SharesSpringers),
            Property.Of(static (PlacementSession placing) => placing.Shape.Slope), Property.Of(static (PlacementSession placing) => placing.StiltRatio), Property.Of(static (PlacementSession placing) => placing.Reach),
            Property.Of(static (PlacementSession placing) => placing.Ring.Deepest))
            + Property.Derived<ArchRing>().Filter(static property => !s_derivedDimensions.Contains(property.Key))
                .Map(static property => property.Under(s_ring.Read, s_ring.Written) with { Key = property.Key.Under(s_ring.Key) }))) with {
        Presentation = new(nameof(Arch)) { Help = "Draw an arch by its traditional construction, in a wall or free, or edit arches already drawn", Icon = ArchesPlugIn.Icon(nameof(ArchType.Semicircular)) },
    };

    private static IO<Unit> Run(CommandRun run, Preference<PlacementSession> memory)
        => from read in ArchState.Read(run.Document, includeSelected: true)
           from start in memory.Read.Map(held => run.Mode is RunMode.Scripted ? held with { Plane = ArchPlane.CPlane } : held)
           from placed in new Stages<PlacementSession, PlacementSession>(start with { Named = false, Metres = read.Metres, Beside = read.All },
               stage => Asked(run, stage).Bind(static next => IO.pure(Step(next)))) {
               Properties = stage => stage.Site.Exists(static site => site is PlacementSite.Review)
                   ? Conversions.Present<Property<PlacementSession>>(stage.Wall.IsSome, s_opening).ToSeq()
                   : s_options.Filter(option => option.Offered(stage)).Map(static option => option.Value),
               Rewind = static (current, previous) => current with { Site = previous.Site },
               Undoable = Some<Func<PlacementSession, PlacementSession, bool>>(static (prior, next) => prior.Site.Map(static site => site.GetType()) != next.Site.Map(static site => site.GetType())),
               Changed = (stage, change) => Changed(run, stage, change).Map(Step),
           }.Ask(run.Document)
           from done in placed.Site.Bind(static site => site is PlacementSite.Placed held ? Some(held) : None).Match(
               Some: site => Added(run, placed, site) >> memory.Write(placed.Remembered(site.Arch)),
               None: () => ArchEditing.Edit(run))
           select done;

    private static IO<Unit> Added(CommandRun run, PlacementSession stage, PlacementSite.Placed placed)
        => from added in run.Commit(LocalText.Of("{0} arch", LocalText.Of(placed.Arch.Shape.Type.Title).Local).Local,
               from wall in stage.Cut.Traverse(held => WallAt(run.Document, held.Revision)).As()
               from id in ArchObjects.Definition.Add(run.Document, placed.Arch with { Wall = None })
               from opened in wall.Map(found => WallOpening.Open(run.Document, found.Id, [id])).IfNone(unitIO)
               from selected in ArchEditing.Selected(run.Document, [id])
               select unit)
           let format = RhinoQuantities.Of(run.Document)
           let final = new ArchState(placed.Arch, [], stage.Metres)
           from said in Notice.Tell(LocalText.Of("{0} · Span {1} · Rise {2}", final.Title,
               format.Write(Scale.Length.Notation, final.Span * stage.Metres), format.Write(Scale.Length.Notation, double.Abs(final.Rise) * stage.Metres)).Local)
           from told in placed.Refusals.IterM(refusal => Notice.Tell(refusal.Written(format)))
           select unit;
}
