using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Undo;
using NodaTime;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rhino;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct WidgetAddress(Site Site) {
    internal string Branch => Site.Path.ToString();
    internal int Item => Site.Item;
}

internal readonly record struct WidgetBinding(AbstractParameter Parameter, Option<Site> Site, ITree Persistent, bool Driven, Option<MetaData> Meta);

internal sealed record Instance<TState>(WidgetInstances<TState> Source, WidgetAddress At, TState State, Option<MetaData> Meta) where TState : notnull {
    internal required Site SourceSite { get; init; }
    internal required IParameter Origin { get; init; }
    internal required ITree OriginData { get; init; }
    internal required Coverage Ordinal { get; init; }
    internal required SolutionId Revision { get; init; }
    internal HashMap<Key, WidgetBinding> Bindings { get; init; }
    public Option<Duration> Playback { get; init; }
    public Option<(WidgetPreview Preview, WidgetMarks Default, HashMap<Key, WidgetMarks> Links)> Drawing { get; init; }
    public WidgetPresence Presence { get; init; } = WidgetPresence.Shown;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class WidgetInstances {
    public abstract BoundingBox Bounds { get; }

    public abstract IO<BoundingBox> BoundsIn(RhinoDoc model, Guid viewport);

    public abstract bool Animates { get; }

    public abstract bool Held { get; }

    public abstract Fin<Seq<Knob>> Knobs(Option<PoseFrame> frame);

    public abstract bool IsPresented(SolutionData? result, uint model, WidgetPreview preview);

    public abstract IO<Unit> Published(SolutionData? result, WidgetPreview preview);

    public abstract IO<Unit> Detached { get; }

    public abstract IO<Unit> Closing(uint model);
}

internal sealed class WidgetInstances<TState>(
    Component owner, Port port, int display, Atom<Option<PoseFrame>> frame, ViewportWidget<TState> widget)
    : WidgetInstances where TState : notnull {

    // --- [STATE]

    private sealed record Gesture(Ref<Instance<TState>> Cell, Instance<TState> Pressed);

    private readonly WidgetDefinition<TState> _definition = widget.Widget with { Clock = widget.Clock };
    private readonly Ref<HashMap<WidgetAddress, Ref<Instance<TState>>>> _cells = Ref(HashMap<WidgetAddress, Ref<Instance<TState>>>());
    private readonly Ref<HashMap<WidgetAddress, Owned<ShownWidget>>> _shown = Ref(HashMap<WidgetAddress, Owned<ShownWidget>>());
    private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);
    private readonly Ref<Option<uint>> _model = Ref(Option<uint>.None);
    private readonly Atom<(SolutionData? Result, WidgetPreview? Preview, BoundingBox Bounds)> _presented =
        Atom<(SolutionData?, WidgetPreview?, BoundingBox)>((null, null, BoundingBox.Empty));
    private readonly Atom<uint> _version = Atom(0u);
    private readonly string _portKey = port.Key.ToString();
    private readonly Seq<(WidgetLink<TState> Link, Port Port, int Position)> _links =
        widget.Links.Map((link, index) => (Link: link, Port: link.Port(port), Position: index)).Strict();

    private Seq<Ref<Instance<TState>>> Cells
        => toSeq(_cells.Value.AsIterable().OrderBy(static slot => slot.Key.Site).Select(static slot => slot.Value)).Strict();

    private IO<Unit> Bumped => _version.SwapIO(static version => unchecked(version + 1u)).Map(unit);

    // --- [DISPLAY]

    public override BoundingBox Bounds => _presented.Value.Bounds;

    public override IO<BoundingBox> BoundsIn(RhinoDoc model, Guid viewport)
        => _model.Value != Some(model.RuntimeSerialNumber) ? IO.pure(BoundingBox.Empty)
            : widget.View switch {
                ViewScope.Every => IO.pure(Bounds),
                ViewScope.Active => IO.pure(model.Views.ActiveView?.ActiveViewportID == viewport ? Bounds : BoundingBox.Empty),
                ViewScope.One { Target: var target } => Viewports.With(model, target,
                    held => IO.pure(held.Viewport.Id == viewport ? Bounds : BoundingBox.Empty)).IfFail(static _ => IO.pure(BoundingBox.Empty)),
            };

    public override bool IsPresented(SolutionData? result, uint model, WidgetPreview preview)
        => _presented.Value is var presented && ReferenceEquals(presented.Result, result) && presented.Preview == preview
            && (_model.Value == Some(model) || _cells.Value.Values.All(static row => !row.Value.Presence.Visible))
            && toSeq(_shown.Value.Values).ForAll(static slot => slot.Value.IsPresented);

    public override bool Animates => MotionRows.Exists(row => _links.Exists(link =>
        row.Bindings.Find(link.Link.Key).Exists(Writable) && !link.Link.Split(row.State).IsEmpty));

    public StateSource<TState> State
        => new(IO.lift(() => Cells.Map(static cell => cell.Value.State).Strict()), HostEvent.Of(_version).Signal().Feed,
            commit => Committed(Cells, commit, Ready)) { Locked = Locked };

    public override bool Held => _gesture.Value.IsSome;

    private bool Playing => frame.Value.Exists(sample => sample.Holds(owner.Document));

    private IO<HashSet<Key>> Locked => LockedIn(() => Cells);

    private IO<HashSet<Key>> LockedIn(Func<Seq<Ref<Instance<TState>>>> cells)
        => IO.lift(() => {
            Seq<Ref<Instance<TState>>> current = cells();
            return toHashSet(widget.Links.Filter(link => Playing || current.IsEmpty || current.Exists(cell =>
                !Current(cell.Value) || !cell.Value.Bindings.Find(link.Key).Exists(Writable))).Map(static link => link.Key));
        });

    // --- [SOLUTION]

    public Fin<TState> Read(Solving solving, Pear<TState> state) {
        IDataAccess access = solving.Access;
        Coverage ordinal = access.CountOut > 0 && access.AccessOut(0) is Access.Item
            ? access.CoverageOut(0)
            : Coverage.CreateItemCoverage(0, access.Index);
        return from origin in Located(solving)
               from site in Conversions.Required(widget.Address(state.Item, origin.Site), subject: port.Key)
               from read in _links.FoldM((State: state.Item, Bindings: HashMap<Key, WidgetBinding>()), (current, link) =>
                   from index in solving.Located(link.Port, Side.Input)
                   from parameter in Conversions.Cast<AbstractParameter>(owner.Parameters.Input(index), link.Link.Key)
                   from result in link.Link.Read(access, index, parameter, site, current.State)
                   select (result.State, Bindings: current.Bindings.Add(link.Link.Key, result.Binding))).As()
               let row = new Instance<TState>(this, new WidgetAddress(site), read.State, Optional(state.Meta)) {
                   SourceSite = origin.Site, Origin = origin.Parameter, OriginData = origin.Parameter.PersistentDataWeak,
                   Ordinal = ordinal, Revision = access.Solution.Id, Playback = solving.Playback, Bindings = read.Bindings,
               }
               from positioned in solving.Frame.Map(sample => Moved(row, sample)).IfNone(() => Fin.Succ(row.State))
               select solving.Publish(Equals(positioned, row.State) ? row : row with { State = positioned }).Return(positioned);
    }

    private Fin<(IParameter Parameter, Site Site)> Located(Solving solving)
        => from index in solving.Located(port, Side.Input)
           let coverage = solving.Access.CoverageIn(index)
           let parameter = owner.Parameters.Input(index)
           let tree = parameter.State.Data?.Tree()
           let site = tree is not null && Coverage.IsValidCoverage(coverage, tree)
               ? new Site(tree.Paths[coverage.TwigIndex], coverage.ItemIndex)
               : new Site(Paths.Zero[0], 0)
           select (parameter, site);

    // --- [PUBLICATION]

    public override IO<Unit> Published(SolutionData? result, WidgetPreview preview)
        => from model in IO.lift(() => result is not null && result.CustomData.Get(nameof(ComponentRun), out uint serial)
               && RhinoDoc.FromRuntimeSerialNumber(serial) is { IsHeadless: false } ? Some(serial) : None)
           let rows = Presented(result, preview)
           from active in IO.lift(() => _gesture.Value)
           let retired = active.Filter(gesture => !Current(gesture.Pressed) || !rows.Find(gesture.Cell.Value.At).Exists(row =>
               gesture.Pressed.Revision == row.Revision && CanInteract(row)) || model != _model.Value)
           from cancelled in retired.Traverse(gesture => Drafted(gesture.Cell, None).Ensuring(
               _cells.Exchange(cells => cells.Remove(gesture.Cell.Value.At)).Map(unit)
               >> Scopes.Clear(_shown, gesture.Cell.Value.At))).As()
           from modelChange in when(model != _model.Value, Cleared >> _model.Exchange(_ => model).Map(unit)).As()
           from adopted in Adopted(rows)
           from positioned in Positioned(adopted)
           from bounds in toSeq(_shown.Value.Values).FoldM(BoundingBox.Empty, static (box, slot) =>
               slot.Value.Bounds.Map(bounds => BoundingBox.Union(box, bounds))).As()
           from held in _presented.SwapIO(_ => (result, preview, bounds))
           from notified in when(!adopted.IsEmpty, Bumped >> IO.lift(() => {
               owner.Attributes?.InvalidateLayout();
               owner.OnLayoutChanged();
           })).As()
           select unit;

    private IO<HashSet<WidgetAddress>> Adopted(HashMap<WidgetAddress, Instance<TState>> rows)
        => IO.lift(() => atomic(() => {
            HashMap<WidgetAddress, Ref<Instance<TState>>> prior = _cells.Value;
            HashSet<WidgetAddress> changed = toHashSet(rows.AsIterable()
                .Where(slot => !prior.Find(slot.Key).Exists(cell => Equals(cell.Value, slot.Value))).Select(static slot => slot.Key)
                .Concat(prior.Keys.Where(key => !rows.ContainsKey(key))));
            _cells.Value = rows.Map(row => prior.Find(row.At).Match(
                Some: cell => changed.Contains(row.At) ? ignore(cell.Value = row).Return(cell) : cell,
                None: () => Ref(row)));
            return changed;
        }));

    private IO<Unit> Positioned(HashSet<WidgetAddress> changed)
        => from available in IO.lift(() => _model.Value.Bind(serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))))
           from shown in IO.lift(() => _shown.Value)
           let cells = available.IsSome ? _cells.Value.Filter(static cell => cell.Value.Presence.Visible) : HashMap<WidgetAddress, Ref<Instance<TState>>>()
           from cleared in Calls.Each(toSeq(shown.Keys).Filter(at => !cells.ContainsKey(at)).Map(at => Scopes.Clear(_shown, at)))
           from placed in Calls.Each(available.ToSeq().Bind(model => toSeq(cells.AsIterable()).Choose(slot =>
               shown.Find(slot.Key).Match(
                   Some: held => Conversions.Present(changed.Contains(slot.Key), held.Value.Refresh()),
                   None: () => Some(Scopes.Replace(_shown, slot.Key, Shown(slot.Value, model)).Map(unit))))))
           select unit;

    private IO<ShownWidget> Shown(Ref<Instance<TState>> cell, RhinoDoc model)
        => _definition.Show(new WidgetSource<TState>.State(
            new StateSource<TState>(IO.lift(() => Seq(cell.Value.State)), HostEvent.Of(cell).Signal().Feed,
                commit => Committed(Seq(cell), commit, Interactive)) { Locked = LockedIn(() => Seq(cell)) },
            new WidgetHost.Overlay { Document = Some(model), Owner = Some(owner.InstanceId), View = widget.View }) {
            Presence = IO.lift(() => cell.Value.Presence),
            Playback = IO.lift(() => cell.Value.Playback),
            Project = drawing => cell.Value.Drawing.Match(
                Some: view => view.Preview.Project(drawing, part => LinkOf(part).Bind(view.Links.Find).IfNone(view.Default)),
                None: static () => Widget.Empty),
            Follows = true,
            Drafted = Some<Func<Option<TState>, IO<Unit>>>(draft => Drafted(cell, draft)),
        });

    private Fin<Unit> Interactive(Ref<Instance<TState>> cell)
        => Ready(cell).Bind(_ => Fault.Unless(CanInteract(cell.Value)
            && _model.Value.Exists(static serial => RhinoDoc.FromRuntimeSerialNumber(serial) is { IsHeadless: false })
            && owner is { Activity: ObjectActivity.Enabled, Document: { State: DocumentState.Active, Display: { Enabled: true, DrawWires: true } } document }
            && (!document.Display.OnlySelected || owner.Selected), RhinoReason.Declined, cell.Value.At));

    private static bool CanInteract(Instance<TState> row)
        => row.Presence is { Visible: true, Enabled: true } && row.Drawing.Exists(static held => held.Preview.Wires);

    // --- [PRESENCE]

    private HashMap<WidgetAddress, Instance<TState>> Presented(SolutionData? result, WidgetPreview preview)
        => toHashMap(SolvedRows(result).Map(row => (row.At, Presented(row, preview))));

    private Seq<Instance<TState>> SolvedRows(SolutionData? result)
        => toSeq((result?.CustomData.BagContents.OfType<Instance<TState>>() ?? [])
            .Where(row => ReferenceEquals(row.Source, this)).GroupBy(static row => row.At))
            .Choose(static rows => Optional(rows.MinBy(static row => (row.Ordinal.TwigIndex, row.Ordinal.ItemIndex)))
                .Filter(first => rows.All(row => row.SourceSite == first.SourceSite)));

    private Instance<TState> Presented(Instance<TState> row, WidgetPreview preview) {
        MetaData meta = row.Meta.IfNone(MetaData.Empty);
        WidgetMarks marks = preview.Marks(meta, Colour(row.Origin));
        HashMap<Key, WidgetMarks> linked = row.Bindings.Map(binding =>
            preview.Marks(binding.Meta.IfNone(MetaData.Empty), Colour(binding.Parameter)));
        WidgetPresence baseline = WidgetPresence.Shown with { Visible = preview.Visible && !marks.Hidden, Enabled = !marks.Hidden };
        WidgetPresence stated = widget.Present(new WidgetPresentation<TState>(row.State, row.Meta, baseline) {
            Selected = preview.Selected,
            DrawWires = preview.Wires,
            DrawMeshes = preview.Meshes,
            DisplayStyle = preview.Style,
        });
        return row with {
            Drawing = Some((preview, marks, linked)),
            Presence = stated with { Visible = stated.Visible && baseline.Visible, Enabled = stated.Enabled && baseline.Enabled },
        };
    }

    private static Option<Color> Colour(IParameter parameter) => Optional(parameter.ColourOverride).Map(static colour => colour.ToEto());

    private static Option<Key> LinkOf(WidgetPart part)
        => part.Input switch {
            PartInput.Choose { Of.Key: var key } => Some(key),
            PartInput.Hold { Drag.Motions: [var motion] } => Some(motion.By.Key),
            _ => part.Step.Map(static held => held.Key) || part.Scroll.Map(static held => held.Key),
        };

    // --- [ANIMATION]

    private Seq<Instance<TState>> MotionRows {
        get {
            HashMap<WidgetAddress, Ref<Instance<TState>>> cells = _cells.Value;
            return SolvedRows(owner.State.Data).Filter(Current)
                .Filter(row => cells.Find(row.At).Map(static cell => cell.Value.Presence.Enabled)
                    .IfNone(() => widget.Present(new WidgetPresentation<TState>(row.State, row.Meta, WidgetPresence.Shown)).Enabled))
                .OrderBy(static row => row.At.Site).ToSeq();
        }
    }

    public override Fin<Seq<Knob>> Knobs(Option<PoseFrame> frame)
        => MotionRows.TraverseM(row => frame.Map(sample => Moved(row, sample)).IfNone(() => Fin.Succ(row.State))
                .Map(state => _links.Filter(link => row.Bindings.Find(link.Link.Key).Exists(Writable))
                    .Bind(link => link.Link.Split(state).Map((part, component) => new Knob(Keyed(row.At, link.Link, component),
                        Indexed(row.Ordinal, link.Position, component), link.Link.Caption, part.Value, part.Scale)))))
            .As().Map(static values => values.Flatten().Strict());

    private Fin<TState> Moved(Instance<TState> row, PoseFrame sample) {
        double progress = sample.Progress is 0d or 1d || widget.Easing == Rasm.UI.Styling.Easing.Linear ? sample.Progress
            : widget.Easing.At(Fraction.Clamped((float)sample.Progress)).Map(static eased => eased.Progress).Filter(double.IsFinite).IfNone(sample.Progress);
        return _links.Filter(link => row.Bindings.Find(link.Link.Key).Exists(Writable)).FoldM(row.State, (current, link) =>
            link.Link.Posed(current, progress, component => sample.Values(Keyed(row.At, link.Link, component),
                Indexed(row.Ordinal, link.Position, component)))).As();
    }

    private KnobAt Keyed(WidgetAddress at, WidgetLink<TState> link, int component)
        => new(_portKey, link.Key.Identifier, at.Branch, at.Item, component);

    private KnobOrdinal Indexed(Coverage at, int position, int component) => new(display, position, at.TwigIndex, at.ItemIndex, component);

    // --- [GESTURES]

    private IO<Unit> Committed(Seq<Ref<Instance<TState>>> cells, Commit<TState> commit, Func<Ref<Instance<TState>>, Fin<Unit>> ready)
        => IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
            .Bind(document => DocumentEdit.Apply(document, new VerbNoun(commit.Name, owner.Nomen.Name),
                new DocumentEdit.Effect(actions => IO.lift(() => Planned(cells, commit, ready).Bind(edits =>
                    edits.FoldM(unit, (_, edit) => edit.Apply(document, actions)).As())))).Map(unit))
            .Ensuring(_gesture.Exchange(open => open.Filter(gesture => !cells.Contains(gesture.Cell))).Map(unit));

    private IO<Unit> Drafted(Ref<Instance<TState>> cell, Option<TState> draft)
        => draft.IsNone
            ? _gesture.Exchange(open => open.Filter(gesture => !ReferenceEquals(gesture.Cell, cell))).Map(unit)
            : (from allowed in IO.lift(() =>
                       from valid in Interactive(cell)
                       from free in Fault.Unless(!Playing && _gesture.Value.ForAll(gesture => ReferenceEquals(gesture.Cell, cell)
                           && gesture.Pressed.Revision == cell.Value.Revision), RhinoReason.Taken, owner.InstanceId)
                       select unit)
                   from kept in _gesture.Exchange(open => open.IfNone(() => new Gesture(cell, cell.Value)))
                   select unit).OnMainThread;

    // --- [WRITES]

    private bool Current(Instance<TState> row)
        => owner.State is { Phase: Phase.Completed } state && state.CurrentId == row.Revision
            && owner.Parameters.IndexOfInput(row.Origin) >= 0 && ReferenceEquals(row.Origin.PersistentDataWeak, row.OriginData);

    private Fin<Unit> Ready(Ref<Instance<TState>> cell)
        => Fault.Unless(Current(cell.Value) && _cells.Value.Find(cell.Value.At).Exists(current => ReferenceEquals(current, cell)),
            RhinoReason.Declined, cell.Value.At);

    private bool Writable(WidgetBinding binding)
        => binding.Site.IsSome && !binding.Driven && !binding.Parameter.IsDriven() && owner.Parameters.IndexOfInput(binding.Parameter) >= 0
            && ReferenceEquals(binding.Parameter.PersistentDataWeak, binding.Persistent);

    private Fin<Seq<DocumentEdit.Assign>> Planned(Seq<Ref<Instance<TState>>> cells, Commit<TState> commit, Func<Ref<Instance<TState>>, Fin<Unit>> ready) {
        Option<Gesture> open = _gesture.Value;
        Guid id = Guid.NewGuid();
        return from available in Fault.Unless(!Playing && !cells.IsEmpty && open.ForAll(gesture =>
                   cells.Count is 1 && ReferenceEquals(cells[0], gesture.Cell) && gesture.Pressed.Revision == cells[0].Value.Revision),
                   RhinoReason.Taken, owner.InstanceId)
               from states in cells.Traverse(cell =>
                   from valid in ready(cell)
                   let before = open.Map(static gesture => gesture.Pressed).IfNone(cell.Value)
                   from after in commit.Change(before.State)
                   select (Before: before, After: after)).As()
               let changes = states.Filter(static row => !Equals(row.Before.State, row.After)).Strict()
               let moved = _links.Choose(link => {
                   Seq<(Instance<TState> Before, TState After)> changed = changes.Filter(row => !link.Link.Same(row.Before.State, row.After)).Strict();
                   return Conversions.Present(!changed.IsEmpty, (link.Link, Rows: changed));
               }).Strict()
               from linked in Fault.Unless(changes.IsEmpty || !moved.IsEmpty, RhinoReason.Unwritable, port.Key)
               from edits in moved.Traverse(link =>
                   from bindings in link.Rows.Traverse(row =>
                       from binding in row.Before.Bindings.Find(link.Link.Key).Filter(Writable)
                           .ToFin(Fault.Of(RhinoReason.Unwritable, (link.Link.Key, row.Before.At)))
                       from site in binding.Site.ToFin(Fault.Of(RhinoReason.Missing, (link.Link.Key, row.Before.At)))
                       select (Binding: binding, Site: site, row.After)).As()
                   let first = bindings[0].Binding
                   from shared in Fault.Unless(bindings.ForAll(row => ReferenceEquals(first.Parameter, row.Binding.Parameter)
                       && ReferenceEquals(first.Persistent, row.Binding.Persistent)), RhinoReason.Mismatched, link.Link.Key)
                   from after in link.Link.Stored(first.Persistent, bindings.Map(static row => (row.Site, row.After)))
                   select new DocumentEdit.Assign(first.Parameter, after) { Gesture = id }).As()
               select edits;
    }

    // --- [LIFECYCLE]

    private IO<Unit> Cancelled
        => IO.lift(() => _gesture.Value).Bind(active => active.Traverse(gesture => Drafted(gesture.Cell, None)).As()).Map(unit);

    private IO<Unit> Cleared
        => _shown.Exchange(static _ => HashMap<WidgetAddress, Owned<ShownWidget>>())
            .Bind(static shown => Calls.Each(toSeq(shown.Values).Map(static slot => slot.Release))).Map(unit)
            >> _presented.SwapIO(static _ => (null, null, BoundingBox.Empty)).Map(unit);

    public override IO<Unit> Closing(uint model)
        => when(IO.lift(() => _model.Value == Some(model)),
            Cancelled.Ensuring(_model.Exchange(static _ => None).Map(unit) >> Cleared)).As();

    public override IO<Unit> Detached
        => Cancelled.Ensuring(_model.Exchange(static _ => None).Map(unit)
            >> _cells.Exchange(static _ => HashMap<WidgetAddress, Ref<Instance<TState>>>()).Map(unit) >> Cleared);
}
