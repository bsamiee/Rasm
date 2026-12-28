using Arches.Modeling;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Commands;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum SnapSize { Units, Span }

internal sealed record ArchSnap(bool Enabled = true, SnapSize SnapSize = SnapSize.Units) {
    private static readonly Atom<ArchSnap> s_current = Atom(new ArchSnap());
    private static readonly Preference<ArchSnap> s_stored = Preference.Current(new ArchSnap());
    private static readonly int s_binaryPrecision = double.ILogB(1d / (double.BitIncrement(1d) - 1d));

    private static readonly Property<ArchSnap, SnapSize> s_size = Property.Of(static (ArchSnap snap) => snap.SnapSize, static (snap, size) => snap with { Enabled = true, SnapSize = size });

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_current).Signal();

    internal static CommandDefinition Definition { get; } = new(nameof(ArchSnap), static run =>
        from current in s_stored.Read
        from next in Prompt.Choose("Arch snap", IO.pure(current with { Enabled = !current.Enabled }),
            PromptOptions.Of([s_size], current, change => IO.lift(() => change.Change(current)), [
                Row.Change<ArchSnap>("On", static snap => snap with { Enabled = true }),
                Row.Change<ArchSnap>("Off", static snap => snap with { Enabled = false }),
                Row.Change<ArchSnap>("Toggle", static snap => snap with { Enabled = !snap.Enabled }),
            ])).Ask(run.Document)
        from saved in s_stored.Write(next)
        from changed in Applied(next)
        from told in Notice.Tell((next.Enabled, next.SnapSize) switch {
            (true, SnapSize.Span) => "Arch snap on, in parts of the span",
            (true, _) => "Arch snap on, in document units",
            (false, _) => "Arch snap off",
        })
        select unit, CommandProperties.Of(Some(new ArchSnap()), [s_size])) {
        Presentation = new(nameof(ArchSnap)) {
            Caption = "Snap", Help = "Snap the parts of an arch to steps of a length or of its span while grid snap is off", Icon = ArchesPlugIn.Icon("Grid"),
        },
    };

    internal static ArchSnap Current => s_current.Value;

    internal static IO<Unit> Load => s_stored.Read.Bind(Applied);

    internal static CommandItem<Macro>.Run Item => Definition.Item with {
        Action = Macro.Of(Definition, ScriptWord.Create("Toggle")),
        Marked = new Condition<Option<RhinoDoc>>(static _ => IO.lift(static () => Current.Enabled)) {
            Menus = true,
            Changed = static _ => Changed,
        },
        Alternate = new CommandItem<Macro>.Run(Definition.Presentation with { Caption = "Snap to units or span" }, Macro.Of(Definition, ScriptWord.Create(nameof(SnapSize)))),
    };

    private static IO<Unit> Applied(ArchSnap next) => s_current.SwapMaybeIO(prior => prior == next ? None : Some(next)).Map(unit);

    internal Seq<Graduation> Lengths(DocumentUnits units, double span)
        => SnapSize is SnapSize.Span
            ? Dyadic(span, -int.Clamp(double.ILogB(span / units.Tolerances.Absolute), 0, s_binaryPrecision), 0)
            : Graduation.Linear(units);

    internal static Seq<Graduation> Dyadic(double start, int from, int to)
        => toSeq(Range(from, int.Max(0, to - from + 1))).Map(power => new Graduation(double.ScaleB(start, power), Scale.Length.Notation));
}

internal static class ArchPlacement {

    // --- [OPTIONS]

    private static (Property<PlacementSession> Value, Func<PlacementSession, bool> Offered) Dimension<T>(
        Property<ArchState, T> member, Domain<T> beforeSpan, Func<ArchShape, bool>? shape = null, bool masonry = true, Func<PlacementSession, bool>? when = null) where T : notnull {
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
            placing => (!masonry || placing.Stones) && Offered(placing.Shape) && when?.Invoke(placing) is not false
                && (member.Key != ArchParameters.Depth.Key || placing.CuttingWall.IsNone));
    }

    private static readonly Domain<ArchType>.Offered s_types = new(toSeq(ArchType.Items));

    public static Property<PlacementSession, ArchType> Type { get; } = Property.Of(
        static (PlacementSession placing) => placing.Type,
        static (placing, type) => placing.Taking(type)) with {
        Domain = static _ => s_types,
    };

    private static readonly Property<PlacementSession, ArchFamily> s_family = new(ArchParameters.Family.Key, ArchParameters.Family.Name, static placing => placing.Type.Family) {
        Write = Some<Func<PlacementSession, ArchFamily, Fin<PlacementSession>>>(static (placing, family) => placing.Taking(family.Types[0]) with { Named = false }),
    };

    private static readonly Property<PlacementSession, double> s_rise = new(ArchParameters.Rise.Key, ArchParameters.Rise.Name, static placing => placing.Height) {
        Help = "Height of the crown over the springing line",
        Domain = static _ => new Domain<double>.Measured(Scale.Length with { Signed = true }),
        Write = Some<Func<PlacementSession, double, Fin<PlacementSession>>>(static (placing, rise) => placing with { Height = Some(rise) }),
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
        Dimension(ArchParameters.Foot, s_length, static shape => !shape.Type.HasSkewback),
        Dimension(ArchParameters.Depth, s_length),
        Dimension(ArchParameters.Keystone, new Domain<bool>.Any()),
        Dimension(ArchParameters.StoneCount, s_count),
        Dimension(ArchParameters.Joint, s_length),
        Dimension(ArchParameters.Rings, s_count),
        Dimension(ArchParameters.RingStep, s_length, when: static placing => placing.Rings > 1),
        Dimension(ArchParameters.WholeBricks, new Domain<bool>.Any()),
        Dimension(ArchParameters.KeyProjection, s_length),
        Dimension(ArchParameters.KeyWidth, new Domain<double>.Measured(Scale.Free)),
        Dimension(ArchParts.Left.Member, s_angle),
        Dimension(ArchParts.Right.Member, s_angle),
        Dimension(ArchParameters.Slope, ArchParameters.Skewback, static shape => shape.Type.HasSkewback),
        Dimension(ArchParameters.Corner, ArchParameters.Corners, static shape => !shape.Type.HasSkewback && shape.Profile.Pointed),
        Dimension(ArchParameters.Bays, s_count, masonry: false),
        Dimension(ArchParameters.Piers, new Domain<string>.Text(new TextRules()), masonry: false),
    ];

    private static readonly Seq<(Property<PlacementSession> Value, Func<PlacementSession, bool> Offered)> s_options = [
        (s_family, static _ => true),
        (Type, static _ => true),
        (s_rise, static placing => placing.AtSpan.IsNone && placing.Type.Reach.IsSome),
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

    private static readonly Property<PlacementSession, ArchRing> s_ring = Property.Of(static (PlacementSession placing) => placing.Ring.Share);
    private static readonly HashSet<Key> s_derivedDimensions = HashSet(
        Property.Of(static (ArchRing ring) => ring.Foot).Key, Property.Of(static (ArchRing ring) => ring.KeyProjection).Key);

    private static readonly Seq<Property<PlacementSession>> s_remembered =
        Seq<Property<PlacementSession>>(Type, s_crown, s_lobes, s_plane, s_stones,
            Property.Of(static (PlacementSession placing) => placing.Row.Bays), Property.Of(static (PlacementSession placing) => placing.Row.Piers),
            Property.Of(static (PlacementSession placing) => placing.StiltRatio), Property.Of(static (PlacementSession placing) => placing.Reach),
            Property.Of(static (PlacementSession placing) => placing.Ring.Deepest))
        + Property.Derived<ArchRing>().Filter(static property => !s_derivedDimensions.Contains(property.Key))
            .Map(static property => property.Under(s_ring.Read, s_ring.Written) with { Key = property.Key.Under(s_ring.Key) });

    // --- [PROMPTS]

    private static Prompt<StageStep<PlacementSession, Option<PlacedArch>>> Next(CommandRun run, PlacementSession stage)
        => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review => Reviewing(run.Document, stage, review),
                PlacementSite.Span span => Held(run.Document, stage, "Crown of arch or rise", ArchParameters.Rise, stage.Risen(span), Some(stage.Risen(span)), span.Ground.View.Viewport,
                    state => Prepare(run, stage, span.Ground, state)),
                PlacementSite.Springing springing => stage.Begun.Match(
                    Succ: begun => Held(run.Document, stage, "End of span", stage.BothSides ? ArchParameters.BothFeet : ArchParameters.Span, begun, stage.Repeated,
                        springing.Ground.View.Viewport, state => Spanned(run, stage, springing.Ground, state)),
                    Fail: _ => Started(run, stage)),
            },
            None: () => Started(run, stage));

    private static Request<ArchState> Cutting(PlacementSession stage, WidgetRequest<ArchState> request)
        => stage.CuttingWall.Match<Request<ArchState>>(
            Some: wall => Request.Opened<ArchState>(doc => WallAt(doc, wall).Bind(found => WallOpening.Preview(doc, found)).Map<Request<ArchState>>(cut =>
                request with { Definition = request.Definition with { Of = state => request.Definition.Of(state) + cut(state.Value.Arch) } })),
            None: () => request);

    private static Prompt<StageStep<PlacementSession, Option<PlacedArch>>> Held(RhinoDoc doc, PlacementSession stage, string text, Property<ArchState, double> value,
        ArchState start, Option<ArchState> repeated, ViewportTarget viewport, Func<ArchState, IO<StageStep<PlacementSession, Option<PlacedArch>>>> then)
        => Prompt.Of(text, Cutting(stage, new WidgetRequest<ArchState>(ArchWidget.Prompted, start) {
            Holding = Some<Property<ArchState>>(value), Viewport = Some(viewport),
        }), then) with {
            Accepts = new() {
                Nothing = repeated.Bind(state => value.Read(state).Map(length => new NothingEntry<StageStep<PlacementSession, Option<PlacedArch>>>(
                    Some(RhinoQuantities.Of(doc).Write(Scale.Length.Notation, length)), then(state)))),
            },
        };

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> Prepare(CommandRun run, PlacementSession stage, ArchGround ground, ArchState state) {
        (ArchState final, Seq<PlacementRefusal> refusals) = stage.Proportioned(state.Arch);
        bool review = run.Mode is RunMode.Interactive && (stage.Stones || stage.CuttingWall.IsSome);
        QuantityFormat format = RhinoQuantities.Of(run.Document);
        return (review, refusals.ForAll(static refusal => refusal.Adjustment.IsSome)) switch {
            (_, false) => IO.fail<StageStep<PlacementSession, Option<PlacedArch>>>(Error.New(string.Join(System.Environment.NewLine, refusals.Map(refusal => refusal.Written(format))))),
            (false, true) => Finished(run.Document, stage, final.Arch, refusals),
            (true, true) => from valid in IO.lift(() => final.Arch.Accepted(run.Document.ModelAbsoluteTolerance))
                            let shown = final.With(valid)
                            let opening = stage.CuttingWall.IsSome
                            let uncut = opening && stage.Stones ? (stage with { Opening = false }).Proportioned(state.Arch).State.Arch : valid
                            let draft = new PlacementSite.Review(ground, shown, StateSource.Held(shown), refusals) {
                                FreeDepth = uncut.Ring.Map(ring => (ring.Depth, uncut.OutwardDepth)),
                            }
                            select (StageStep<PlacementSession, Option<PlacedArch>>)new StageStep<PlacementSession, Option<PlacedArch>>.Next(stage with { Site = draft }),
        };
    }

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> Finished(RhinoDoc doc, PlacementSession stage, Arch candidate, Seq<PlacementRefusal> notes)
        => stage.CuttingWall.Match(
            Some: wall => WallAt(doc, wall).Bind(found => WallOpening.Check(doc, found, candidate)),
            None: () => IO.lift(() => (candidate with { Wall = None }).Accepted(doc.ModelAbsoluteTolerance)))
            .Map(arch => (StageStep<PlacementSession, Option<PlacedArch>>)new StageStep<PlacementSession, Option<PlacedArch>>.Done(Some(new PlacedArch(stage, arch, notes))));

    private static IO<ArchState> Current(PlacementSite.Review review)
        => review.Source.Read.Bind(static snapshot => IO.lift(snapshot.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(PlacementSite.Review)))));

    private static StageStep<PlacementSession, Option<PlacedArch>> Revised(PlacementSession stage, PlacementSite.Review review, ArchState current)
        => new StageStep<PlacementSession, Option<PlacedArch>>.Next(stage with { Site = review with { Snapshot = current } }) { Undoable = false };

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> Changed(CommandRun run, PlacementSession stage, Commit<PlacementSession> change)
        => IO.lift(change.Change(stage)).Bind(next => stage.Site.Match(
            Some: site => site switch {
                PlacementSite.Review review when stage.Opening != next.Opening => OpeningChanged(next, review),
                PlacementSite.Span span when stage.Type != next.Type && next.Type.Own.IsNone
                    => Prepare(run, next, span.Ground, next.Risen(span)),
                PlacementSite.Springing or PlacementSite.Span or PlacementSite.Review => Updated(next),
            },
            None: () => Updated(next)));

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> Updated(PlacementSession stage)
        => IO.pure<StageStep<PlacementSession, Option<PlacedArch>>>(new StageStep<PlacementSession, Option<PlacedArch>>.Next(stage) { Undoable = false });

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> OpeningChanged(PlacementSession stage, PlacementSite.Review review)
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

    private static Prompt<StageStep<PlacementSession, Option<PlacedArch>>> Reviewing(RhinoDoc doc, PlacementSession stage, PlacementSite.Review review) {
        bool opening = stage.CuttingWall.IsSome;
        Seq<Property<ArchState>> properties = toSeq(ArchParts.All.Filter(handle => handle.Offered(review.Snapshot)).Map(static handle => handle.Value)
            .Filter(property => !opening || property.Key != ArchParameters.Depth.Key)
            .DistinctBy(static property => property.Key)).Strict();
        IO<StageStep<PlacementSession, Option<PlacedArch>>> Reopened() => Current(review).Map(state => Revised(stage, review with { Refusals = [] }, state));
        IO<StageStep<PlacementSession, Option<PlacedArch>>> Edited(Commit<ArchState> change) => review.Source.Write(change).Bind(_ => Reopened());
        Seq<Rasm.Editing.Fields.Command<ArchState>> rows = opening ? [] : ArchEditing.RowOptions(doc, review.Source, review.Source.Write);
        return Prompt.Of("Review the arch or press Enter to place it", Cutting(stage, new WidgetRequest<ArchState>(opening ? ArchWidget.Opening : ArchWidget.Review, review.Source)),
            state => Finished(doc, stage, state.Arch, state.Arch == review.Snapshot.Arch ? review.Refusals : [])) with {
            Options = PromptOptions.Of(properties, review.Snapshot, Edited, [.. rows], Some(Reopened)),
        };
    }

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> Spanned(CommandRun run, PlacementSession stage, ArchGround ground, ArchState state)
        => stage.Height.Match(
            Some: rise => from reached in IO.lift(stage.Reached(state))
                          from risen in IO.lift(reached.AtSpan.ToFin(Fault.Of(RhinoReason.Missing, nameof(PlacementSite.Span)))
                              .Bind(span => ArchParameters.Rise.Written(reached.Risen(span), rise)))
                          from prepared in Prepare(run, reached, ground, risen)
                          select prepared,
            None: () => state.Type.Own.IsSome
                ? IO.lift(stage.Reached(state)).Map(static StageStep<PlacementSession, Option<PlacedArch>> (reached) => new StageStep<PlacementSession, Option<PlacedArch>>.Next(reached))
                : Prepare(run, stage, ground, state));

    private static Prompt<StageStep<PlacementSession, Option<PlacedArch>>> Started(CommandRun run, PlacementSession stage)
        => Prompt.Of(stage.BothSides ? "Middle of span" : "Start of span", new PointRequest().OnFaces(ArchGround.Surface)
            .Previewed(move => move.View.Space == Space.Model
                ? GuideDrawing.Aimed(move, ArchGround.Resolved(move.Resolved, move.View, move.Face), stage.Plane) : Widget.Empty),
            pick => Ground(run.Document, stage, pick).Bind(ground => IO.lift(stage.At(ground)))
            .Map(static StageStep<PlacementSession, Option<PlacedArch>> (grounded) => new StageStep<PlacementSession, Option<PlacedArch>>.Next(grounded))) with {
            Options = PromptOptions.Choose([
                ("Edit", static _ => IO.pure<StageStep<PlacementSession, Option<PlacedArch>>>(new StageStep<PlacementSession, Option<PlacedArch>>.Done(None))),
                ("FromLine", _ => FromLine(run, stage)),
                ("Wall", doc => WallOpening.AskWall(doc).Map<StageStep<PlacementSession, Option<PlacedArch>>>(wall =>
                    new StageStep<PlacementSession, Option<PlacedArch>>.Next(stage with { Into = Some(wall), Plane = ArchPlane.Facing }) { Undoable = false })),
            ]),
        };

    private static IO<ArchGround> Ground(RhinoDoc doc, PlacementSession stage, PointPick pick)
        => from faced in stage.Into.Traverse(wall => WallAt(doc, wall).Map(found => WallFit.Facing(found, pick.Resolved))).As()
           let placed = pick with { Face = faced.Flatten() || pick.Face }
           from ground in placed.View.Match(
               Some: _ => IO.lift(() => ArchGround.Of(placed)),
               None: () => Frame(doc, new ViewportTarget.Active()).Bind(frame => IO.lift(() => ArchGround.Of(placed, frame))))
           select ground;

    private static IO<ViewFrame> Frame(RhinoDoc doc, ViewportTarget target)
        => doc.IsHeadless ? IO.pure(ArchGround.Coordinates)
            : Viewports.With(doc, target, static row => IO.lift(() => ViewFrame.Of(row.Viewport)));

    private static ViewportTarget SelectionViewport(RhinoDoc doc, ObjRef picked)
        => Optional(picked.SelectionView()).Match<ViewportTarget>(
            Some: view => picked.SelectionViewDetailSerialNumber() is > 0u and var serial
                && RhinoObject.FromRuntimeSerialNumber(serial) is DetailViewObject detail && detail.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                ? new ViewportTarget.Detail(detail.Id) : new ViewportTarget.Serial(view.RuntimeSerialNumber),
            None: static () => new ViewportTarget.Active());

    private static IO<StageStep<PlacementSession, Option<PlacedArch>>> FromLine(CommandRun run, PlacementSession stage)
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

    private static IO<RhinoObject> WallAt(RhinoDoc doc, ObjectRevision wall)
        => IO.lift(() => doc.Objects.FindId(wall.Id) is { IsDeleted: false } live && live.RuntimeSerialNumber == wall.RuntimeSerialNumber
            ? Fin.Succ(live) : Fault.Of(RhinoReason.Mismatched, wall));

    // --- [COMMAND]

    private static readonly PlacementSession s_first = PlacementSession.First(ArchType.Semicircular);

    public static CommandDefinition Definition { get; } = new(nameof(Arch), Run, CommandProperties.Of(Some(s_first),
        s_options.Map(static option => option.Value) + ArchEditing.Values.Filter(static value => !s_options.Exists(option => option.Value.Key == value.Key))
            .Map(static value => value.Under<PlacementSession>(static placing => placing.Shown, static (placing, _) => placing)))) {
        Presentation = new(nameof(Arch)) { Help = "Draw an arch by its traditional construction, in a wall or free, or edit arches already drawn", Icon = ArchesPlugIn.Icon(nameof(ArchType.Semicircular)) },
    };

    private static IO<Unit> Run(CommandRun run)
        => from read in ArchState.Read(run.Document, includeSelected: true)
           let memory = run.Stored(s_remembered, s_first)
           from start in run.Mode switch {
               RunMode.Scripted => IO.pure(s_first with { Plane = ArchPlane.CPlane }),
               RunMode.Interactive => memory.Read,
           }
           from placed in new Stages<PlacementSession, Option<PlacedArch>>(start with { Named = false, Metres = read.Metres, Beside = read.All }, stage => Next(run, stage)) {
               PropertiesAt = Some<Func<PlacementSession, Seq<Property<PlacementSession>>>>(stage => stage.Site.Exists(static site => site is PlacementSite.Review)
                   ? Conversions.Present<Property<PlacementSession>>(stage.Wall.IsSome, s_opening).ToSeq()
                   : s_options.Filter(option => option.Offered(stage)).Map(static option => option.Value)),
               Rewind = static (current, previous) => current with { Site = previous.Site },
               Changed = (stage, change) => Changed(run, stage, change),
           }.Ask(run.Document)
           from done in placed.Match(
               Some: arch => Added(run, arch, read.Metres) >> when(run.Mode is RunMode.Interactive, memory.Write(arch.Settings.Remembered(arch.Arch))).As(),
               None: () => ArchEditing.Edit(run))
           select done;

    private static IO<Unit> Added(CommandRun run, PlacedArch placed, double metres)
        => from added in run.Commit($"{placed.Arch.Shape.Type.Title} arch",
               from wall in placed.Wall.Traverse(revision => WallAt(run.Document, revision)).As()
               from id in ArchObjects.Definition.Add(run.Document, placed.Arch with { Wall = None })
               from opened in wall.Map(found => WallOpening.Open(run.Document, found.Id, [id])).IfNone(unitIO)
               from selected in ArchEditing.Selected(run.Document, [id])
               select unit)
           let format = RhinoQuantities.Of(run.Document)
           let final = new ArchState(placed.Arch, [], metres)
           from said in Notice.Tell($"{placed.Arch.Shape.Type.Title} · {ArchParameters.Span.Said(final, format)} · {ArchParameters.Rise.Said(final, format)}")
           from told in placed.Refusals.IterM(refusal => Notice.Tell(refusal.Written(format)))
           select unit;
}
