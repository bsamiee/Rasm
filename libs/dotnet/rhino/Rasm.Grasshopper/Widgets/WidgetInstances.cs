using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct WidgetBinding(AbstractParameter Parameter, Option<Site> Site, ITree Persistent, bool Driven, Option<MetaData> Meta) {
    internal Option<ITree> SourceTree { get; } = Optional(Parameter.State.Data?.Tree());
    internal bool Local => Site.IsSome && !Driven;

    internal bool Same(WidgetBinding other) => ReferenceEquals(Parameter, other.Parameter) && ReferenceEquals(Persistent, other.Persistent)
        && Site == other.Site && Driven == other.Driven && Meta == other.Meta;
}

internal sealed record Instance<TState>(WidgetItem<TState> Item, TState Linked, Document Graph, SolutionId Revision) where TState : notnull {
    internal Key Identity { get; } = Item.Target;
    internal Key Selection { get; } = Item.Target.Under(new Key.Named(Guid.NewGuid().ToString("D")));
    internal Coverage Ordinal { get; } = Item.Outputs.Head.Filter(static at => at.Access is Access.Item)
        .IfNone(() => Coverage.CreateItemCoverage(0, Item.Iteration));
    internal required IParameter Origin { get; init; }
    internal required ITree OriginData { get; init; }
    internal Option<ITree> SourceTree { get; init; }
    internal HashMap<Key, WidgetBinding> Bindings { get; init; }
    internal Option<TState> Pose { get; init; }
    internal Option<NodaTime.Duration> Playback { get; init; }
    internal TState State => Pose.IfNone(Linked);

    internal bool Same(Instance<TState> other)
        => ReferenceEquals(Graph, other.Graph) && ReferenceEquals(Origin, other.Origin) && ReferenceEquals(OriginData, other.OriginData)
            && Item.Source == other.Item.Source && Item.Address == other.Item.Address && Equals(Item.State, other.Item.State)
            && Item.Metadata == other.Item.Metadata && Equals(Linked, other.Linked) && Pose == other.Pose && Playback == other.Playback
            && Bindings.Count == other.Bindings.Count && Bindings.AsIterable().All(entry => other.Bindings.Find(entry.Key).Exists(entry.Value.Same));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class WidgetInstances {
    public abstract BoundingBox Bounds { get; }

    public abstract IO<BoundingBox> BoundsIn(RhinoDoc model, Guid viewport);

    internal abstract Unit Drawn(SolutionData result, DisplayBag bag, CancellationToken token);

    public abstract bool Animates { get; }

    public abstract bool Held { get; }

    internal abstract Option<HashMap<Key, WidgetPresentation>> Receipts { get; }

    public abstract Fin<Seq<Knob>> Knobs(Option<PoseFrame> frame);

    public abstract IO<bool> IsPresented(ObjectSolutionState state, uint model, Guid viewport, WidgetPreview preview);

    public abstract IO<Unit> Published(ObjectSolutionState state, WidgetPreview preview);

    public abstract IO<Unit> Detached { get; }

    public abstract IO<Unit> Closing(uint model);
}

internal sealed class WidgetInstances<TState>(
    Component owner, Port port, int display, Atom<Option<PoseFrame>> frame, ViewportWidget<TState> widget)
    : WidgetInstances where TState : notnull {

    // --- [STATE]

    private sealed record Row(Instance<TState> Solve, WidgetPreview Preview, WidgetPresence Presence, WidgetMarks Default, HashMap<Key, WidgetMarks> Marks) {
        internal bool Interactive => Preview.Wires && Presence is { Visible: true, Enabled: true };

        internal WidgetMarks MarksFor(WidgetPart part) => LinkOf(part).Bind(key => Marks.Find(key)
            || toSeq(Marks.AsIterable().Where(entry => key.Within(entry.Key))
                .OrderByDescending(static entry => entry.Key is Key.Path path ? path.Segments.Count : 1)).Head.Map(static entry => entry.Value)).IfNone(Default);
    }

    private sealed record Presentation(Document Graph, ObjectSolutionState State, WidgetPreview Preview, Option<uint> Model, bool Playing, HashMap<Key, Row> Rows) {
        internal Option<(BoundingBox Bounds, HashMap<Key, WidgetPresentation> Receipts)> Accepted { get; init; }
        internal HashMap<Key, Row> Visible { get; init; } = Model.IsSome ? Rows.Filter(static row => row.Presence.Visible) : [];
    }

    private sealed record Mount(Instance<TState> Solve, ShownWidget Widget, object Ticket);

    private readonly ConditionalWeakTable<SolutionData, Lazy<Seq<Instance<TState>>>> _solved = [];
    private readonly Ref<Option<Presentation>> _presented = Ref(Option<Presentation>.None);
    private readonly Ref<HashMap<Key, Owned<Mount>>> _shown = Ref(HashMap<Key, Owned<Mount>>());
    private readonly string _portKey = port.Key.ToString();
    private readonly Seq<(WidgetLink<TState> Link, Port Port, int Position)> _links =
        widget.Links.Map((link, index) => (Link: link, Port: link.Port(port), Position: index)).Strict();

    public StateSource<TState> State => Across(owner, [this]);

    internal static StateSource<TState> Across(Component owner, Seq<WidgetInstances<TState>> widgets)
        => Edits(owner, toSeq(widgets.OrderBy(static held => held._portKey, StringComparer.Ordinal)).Map(static held => new EditScope(held)).Strict(),
            Source.merge(widgets.Map(static held => HostEvent.Of(held._presented)
                .Choose(static view => Conversions.Present(view.ForAll(static current => current.Accepted.IsSome), unit)).Feed)));

    internal override Option<HashMap<Key, WidgetPresentation>> Receipts
        => _presented.Value.Bind(static view => view.Accepted).Map(static accepted => accepted.Receipts);

    public override bool Held => Receipts.Exists(static current => current.Values.Any(static receipt => receipt.IsHeld));

    private bool Playing => frame.Value.Exists(sample => sample.Holds(owner.Document));

    // --- [SOLUTION]

    public Fin<TState> Read(Solving solving, Pear<TState> state)
        => from index in solving.Layout.Located(port, Side.Input)
           let access = solving.Access
           let origin = solving.Layout.Inputs[index]
           let originState = origin.State
           from available in originState.RelevantId > access.Solution.Id ? Fin.Fail<Unit>(Errors.Cancelled) : unit
           let persistent = origin.PersistentDataWeak
           let tree = Optional(originState.Data?.Tree())
           let coverage = access.CoverageIn(index)
           let actual = coverage.Access is Access.Item && access.GetIPear(index, out IPear pear) ? pear : null
           let covered = tree.Filter(held => coverage is { Access: Access.Item, TwigIndex: >= 0, ItemIndex: >= 0 } && held.IsCoincidentWith(coverage))
           from coincident in Fault.Unless(covered.ForAll(held => (actual, held.GetCoverage(coverage)) switch {
               (null, null) => true,
               (IPear captured, IPear observed) => Equals(captured.Item, observed.Item) && Equals(captured.Meta, observed.Meta),
               _ => false,
           }), RhinoReason.Mismatched, port.Key)
           let source = covered.Map(held => new Site(held.Paths[coverage.TwigIndex], coverage.ItemIndex))
           let originItem = new WidgetItem<TState>(state.Item, Optional(state.Meta), source, source.IfNone(static () => new Site(Paths.Zero[0], 0))) {
               Input = coverage, Iteration = access.Index,
               Outputs = toSeq(Enumerable.Range(0, access.CountOut).Select(access.CoverageOut)).Strict(),
           }
           from address in Conversions.Required(widget.Address(originItem), subject: port.Key)
           let addressed = originItem with { Address = address }
           let item = addressed with { Identity = widget.Identify(addressed) }
           from linked in _links.FoldM((State: state.Item, Bindings: HashMap<Key, WidgetBinding>()), (current, link) =>
               from input in solving.Layout.Located(link.Port, Side.Input)
               from parameter in Conversions.Cast<AbstractParameter>(solving.Layout.Inputs[input], link.Link.Key)
               from read in link.Link.Read(access, input, parameter, item, current.State)
               select (read.State, Bindings: current.Bindings.Add(link.Link.Key, read.Binding))).As()
           let row = new Instance<TState>(item, linked.State, access.Solution.Document, access.Solution.Id) {
               Origin = origin, OriginData = persistent, SourceTree = tree, Playback = solving.Playback, Bindings = linked.Bindings,
           }
           from pose in solving.Frame.Traverse(sample => Moved(row, sample, widget.Eased(sample.Progress))).As()
           let posed = row with { Pose = pose.Filter(value => !Equals(value, row.Linked)) }
           select solving.Publish(this, posed).Return(posed.State);

    private Seq<Instance<TState>> SolvedRows(SolutionData? result)
        => result is null ? [] : _solved.GetValue(result, held => new Lazy<Seq<Instance<TState>>>(() => Rows(held))).Value;

    private Seq<Instance<TState>> Rows(SolutionData result)
        => result.CustomData.Get(nameof(WidgetInstances), out HashMap<WidgetInstances, Seq<object>> index)
            ? toSeq(index.Find(this).IfNone([])
                .Choose(held => held is Instance<TState> row && row.Revision == result.Id
                    && Captured(row.SourceTree, result.Tree(row.Origin.InstanceId))
                    && row.Bindings.Values.All(binding => Captured(binding.SourceTree, result.Tree(binding.Parameter.InstanceId))) ? Some(row) : None)
                .GroupBy(static row => row.Identity))
                .Choose(static rows => Optional(rows.MinBy(static row => (row.Ordinal.TwigIndex, row.Ordinal.ItemIndex, row.Item.Iteration)))
                    .Filter(first => rows.All(first.Same)))
                .Strict()
            : [];

    private static bool Captured(Option<ITree> source, ITree? tree)
        => source.Match(Some: held => ReferenceEquals(held, tree), None: () => tree is null or { PathCount: 0 });

    private static Seq<Instance<TState>> Ordered(Seq<Instance<TState>> rows)
        => toSeq(rows.OrderBy(static row => row.Item.Address).ThenBy(static row => row.Identity.Identifier, StringComparer.Ordinal)).Strict();

    internal override Unit Drawn(SolutionData result, DisplayBag bag, CancellationToken token)
        => widget.Meshes.Iter(meshes => {
            Guises guises = owner.Document?.Display.Guises ?? Defaults.UserDefault;
            HashMap<Guid, Color> overrides = WidgetPreview.ColoursOf(owner);
            Seq<(Pear<Mesh> Mesh, bool DrawEdges)> surfaces = (from row in SolvedRows(result).TakeWhile(_ => !token.IsCancellationRequested)
                                                               where ReferenceEquals(row.Graph, owner.Document)
                                                               let metadata = row.Item.Metadata.IfNone(MetaData.Empty)
                                                               let colour = overrides.Find(row.Origin.InstanceId).Map(value => WidgetPreview.StandardOf(guises, Some(value)).CurvedNatural.Colour)
                                                               from surface in meshes(row.Item, row.State)
                                                               let merged = metadata.Merge(surface.Mesh.Meta ?? MetaData.Empty, MergeBehaviour.Overwrite)
                                                               select (surface.Mesh.WithMeta(Shaded(merged, colour)), surface.DrawEdges)).Strict();
            _ = Conversions.Present(!token.IsCancellationRequested && ReferenceEquals(owner.State.Data, result), surfaces)
                .Iter(held => held.Iter(surface => bag.AddMesh(surface.Mesh, surface.DrawEdges)));
        });

    private static MetaData Shaded(MetaData metadata, Option<Color> parameter)
        => parameter.Filter(_ => !metadata.ContainsName(StandardNames.Display.Diffuse)
                && !metadata.ContainsName(StandardNames.Display.Colour) && !metadata.ContainsName(StandardNames.Display.Color))
            .Map(colour => metadata.Add(StandardNames.Display.Diffuse, colour)).IfNone(metadata);

    // --- [PRESENTATION]

    public override BoundingBox Bounds => _presented.Value.Bind(static view => view.Accepted).Map(static view => view.Bounds).IfNone(BoundingBox.Empty);

    public override IO<BoundingBox> BoundsIn(RhinoDoc model, Guid viewport)
        => from current in _presented.ValueIO
           from boxes in (from view in current
                          where view.Model == Some(model.RuntimeSerialNumber) && Live(view.Graph, view.State)
                          from accepted in view.Accepted
                          select Calls.Each(toSeq(accepted.Receipts.Keys).Choose(key => _shown.Value.Find(key)
                              .Map(mount => mount.Value.Widget.BoundsIn(viewport))))).IfNone(() => IO.pure(Seq<Option<BoundingBox>>()))
           select current.Exists(Active) ? boxes.Somes().Fold(BoundingBox.Empty, BoundingBox.Union) : BoundingBox.Empty;

    public override IO<bool> IsPresented(ObjectSolutionState state, uint model, Guid viewport, WidgetPreview preview)
        => _presented.ValueIO.Bind(current =>
           (from held in current
            where ReferenceEquals(held.State, state) && held.Preview == preview && Active(held)
                && (held.Model == Some(model) || held.Visible.IsEmpty)
            from accepted in held.Accepted
            where held.Visible.Count == accepted.Receipts.Count
            select toSeq(held.Visible.AsIterable()).ForAllM(pair => accepted.Receipts.Find(pair.Key).Match(
                Some: receipt => receipt.PresentationIn(viewport).Bind(observed => observed.Match(IO.pure,
                    () => Outside(pair.Value.Solve.Item, model, viewport))),
                None: static () => IO.pure(value: false)))
                .Map(shown => shown && Active(held) && (!owner.DisplayCapable || !state.CurrentId.IsValid
                    || preview.Cache.Exists(cache => ReferenceEquals(owner.DisplayCache, cache)
                        && ReferenceEquals(owner, cache.Object) && cache.Solution == state.CurrentId))))
               .IfNone(static () => IO.pure(value: false)));

    private IO<bool> Outside(WidgetItem<TState> item, uint model, Guid viewport)
        => (widget.View is not ViewScope.Every || widget.Viewport.IsSome) && RhinoDoc.FromRuntimeSerialNumber(model) is { IsClosing: false } document
            ? Viewports.With(document, widget.View switch {
                ViewScope.Every => new ViewportTarget.Id(viewport),
                ViewScope.Active => new ViewportTarget.Active(),
                ViewScope.One { Target: var target } => target,
            }, view => IO.pure(view.Id != viewport || !widget.Viewport.ForAll(shows => shows(item, view))))
                | @catch(static error => error.Only(RhinoReason.Missing), _ => IO.pure(widget.View is not ViewScope.Every))
            : IO.pure(value: false);

    private bool Active(Presentation view)
        => _presented.Value.Exists(current => ReferenceEquals(current, view)) && Live(view.Graph, view.State) && view.Playing == Playing;

    public override IO<Unit> Published(ObjectSolutionState state, WidgetPreview preview)
        => IO.lift(() => Optional(owner.Document).Filter(Open)).Bind(document => document.Match(
            Some: graph => when(IO.lift(() => Live(graph, state)), Reconciled(graph, state, preview)).As(),
            None: () => Detached));

    private IO<Unit> Reconciled(Document graph, ObjectSolutionState state, WidgetPreview preview)
        => from prior in _presented.ValueIO
           from next in IO.lift(() => new Presentation(graph, state, preview, Model(state.Data).Filter(serial =>
               RhinoDoc.FromRuntimeSerialNumber(serial) is { IsClosing: false, IsHeadless: false }), Playing,
               toHashMap(SolvedRows(state.Data).Filter(row => ReferenceEquals(row.Graph, graph)).Map(row => (row.Identity, Presented(row, preview))))))
           from updated in when(IO.lift(() => Live(graph, state) && !prior.Exists(held => held.Accepted.IsSome
               && ReferenceEquals(held.State, state) && held == (next with { Accepted = held.Accepted }))), Adopted(next)).As()
           select unit;

    private IO<Unit> Adopted(Presentation next)
        => from prior in _presented.Exchange(_ => Some(next))
           let retained = prior.Filter(view => view.Model == next.Model && ReferenceEquals(view.Graph, next.Graph))
           from interrupted in Interrupted(prior)
           from receipts in Positioned(retained, next)
           from bounds in Calls.Each(toSeq(_shown.Value.Values).Map(static mount => mount.Value.Widget.Bounds))
           let accepted = next with { Accepted = Some((bounds.Fold(BoundingBox.Empty, BoundingBox.Union), receipts)) }
           from published in atomicIO(() => _presented.Swap(current => current.Map(view =>
               ReferenceEquals(view, next) && Live(next.Graph, next.State) && next.Playing == Playing && receipts.Count == next.Visible.Count
                   ? accepted : view)))
           from layout in when(published.Exists(view => ReferenceEquals(view, accepted)) && prior.ForAll(view => !view.Rows.Equals(next.Rows)), IO.lift(() => {
               owner.Attributes?.InvalidateLayout();
               owner.OnLayoutChanged();
           })).As()
           select unit;

    private IO<Unit> Interrupted(Option<Presentation> prior)
        => (from view in prior
            from accepted in view.Accepted
            select Calls.Each(toSeq(accepted.Receipts.AsIterable())
                .Filter(pair => !view.Rows.Find(pair.Key).Exists(row => view.Model.Exists(model => Interactive(row.Solve, model))))
                .Map(pair => pair.Value.Interrupt().Bind(ended => when(!ended && pair.Value.IsHeld, Scopes.Clear(_shown, pair.Key)).As()))).Map(unit))
            .IfNone(unitIO);

    private IO<HashMap<Key, WidgetPresentation>> Positioned(Option<Presentation> prior, Presentation next)
        => from model in IO.lift(() => next.Model.Bind(serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
               .Filter(static doc => !doc.IsClosing)))
           let rows = model.IsSome ? next.Visible : HashMap<Key, Row>()
           from removed in Calls.Each(toSeq(_shown.Value.AsIterable()).Filter(pair => prior.IsNone
                   || !rows.Find(pair.Key).Exists(row => ReferenceEquals(row.Solve, pair.Value.Value.Solve)))
               .Map(pair => Scopes.Clear(_shown, pair.Key)))
           from receipts in Calls.Each(model.ToSeq().Bind(doc => Ordered(toSeq(rows.Values).Map(static row => row.Solve)).Map(solve =>
               IO.lift(() => Active(next)).Bind(current => current
                   ? PositionedIn(prior.Filter(view => ReferenceEquals(view.State, next.State) && view.Playing == next.Playing), rows, doc, solve)
                       .Map(receipt => Some((solve.Identity, receipt)))
                   : IO.pure(Option<(Key, WidgetPresentation)>.None)))))
           select toHashMap(receipts.Somes());

    private IO<WidgetPresentation> PositionedIn(Option<Presentation> prior, HashMap<Key, Row> rows, RhinoDoc model, Instance<TState> solve)
        => _shown.Value.Find(solve.Identity).Match(
            Some: mount => prior.Filter(view => view.Rows.Find(solve.Identity) == rows.Find(solve.Identity)).Bind(static view => view.Accepted)
                .Bind(accepted => accepted.Receipts.Find(solve.Identity)).Match(IO.pure, mount.Value.Widget.Refresh),
            None: () => Scopes.Replace(_shown, solve.Identity, Shown(solve, model)).Bind(static mount => mount.Widget.Presentation));

    private IO<Mount> Shown(Instance<TState> solve, RhinoDoc model)
        => from ticket in IO.lift(static () => new object())
           let serial = model.RuntimeSerialNumber
           let source = Edits(owner, [new EditScope(this, Some((solve, serial, ticket)))], HostEvent.Empty<Unit>().Feed)
           let mount = new WidgetSource<TState>.State(source,
               new WidgetHost.Overlay {
                   Document = Some(model), Owner = Some(owner.InstanceId), View = widget.View,
                   Viewport = widget.Viewport.Map<Func<ViewportRef, bool>>(filter => view => filter(solve.Item, view)),
                   UseManaged = widget.UseManaged
               }) {
               Presence = IO.lift(() => At(solve).Map(row => row.Presence with {
                   Enabled = row.Preview.Wires ? Interactive(row.Solve, serial) : row.Presence.Enabled,
                   Project = drawing => row.Preview.Project(row.Presence.Project(drawing), row.Presence.StyleSheet, row.MarksFor),
               }).IfNone(WidgetPresence.Shown with { Visible = false, Enabled = false })),
               Playback = IO.pure(solve.Playback),
               Follows = true,
           }
           let definition = widget.Draw.Map(draw => widget.Widget with {
               Of = static _ => Widget.Empty,
               InViewport = Some<Func<WidgetState<TState>, ViewportRef, Widget>>((state, view) => draw(solve.Item, state, Some(view))),
           }).IfNone(widget.Widget) with { Clock = widget.Clock }
           from shown in definition.Show(mount with {
               AcceptsShortcuts = viewport => IO.lift(() => !Held && Owns(solve.Identity, ticket) && Interactive(solve, serial)
                   && (mount.IsHoveredIn(viewport) || mount.Focus.Value.Exists(focused => focused.Viewport == viewport)
                       || (owner.Selected && _shown.Value.Count is 1 && owner is IDeclaredHost declared && declared.Host.Widgets.Count is 1))),
           })
           select new Mount(solve, shown, ticket);

    private Row Presented(Instance<TState> row, WidgetPreview preview) {
        MetaData metadata = row.Item.Metadata.IfNone(MetaData.Empty);
        WidgetMarks marks = preview.Marks(metadata, preview.Overrides.Find(row.Origin.InstanceId));
        WidgetPresence baseline = WidgetPresence.Shown with { Visible = preview.Visible && !marks.Hidden, Enabled = !marks.Hidden };
        WidgetPresentation<TState> context = new(row.Item, row.State, baseline) {
            Selected = preview.Selected, DrawWires = preview.Wires, DrawMeshes = preview.Meshes, DisplayStyle = preview.Style,
        };
        WidgetPresence authored = widget.Present(context);
        (bool wires, bool faces) = widget.Layers(context);
        WidgetPreview layers = preview with { Wires = preview.Wires && wires, Meshes = preview.Meshes && faces };
        return new(row, layers, authored with {
            Visible = authored.Visible && baseline.Visible && (layers.Wires || layers.Meshes),
            Enabled = authored.Enabled && baseline.Enabled,
        }, marks, row.Bindings.Map(binding => preview.Marks(binding.Meta.IfNone(metadata), preview.Overrides.Find(binding.Parameter.InstanceId))));
    }

    private Option<Row> At(Instance<TState> solve)
        => _presented.Value.Bind(view => view.Rows.Find(solve.Identity)).Filter(row => ReferenceEquals(row.Solve, solve));

    private static Option<Key> LinkOf(WidgetPart part)
        => (part.Input switch {
            PartInput.Choose choose => Some(choose.Of.Key),
            PartInput.Hold { Drag.Motions: [.., var motion] } => Some(motion.By.Key),
            PartInput.Press { Key: var key } => key,
            PartInput.Passive or PartInput.Hold or PartInput.Enclose or PartInput.Carry => None,
        })
            || part.Step.Map(static held => held.Key) || part.Scroll.Map(static held => held.Key)
            || (part.Readout.ToSeq() + part.Primitives.Choose(static held => held is Primitive.Label label ? Some(label.Readout) : None))
                .Bind(static readout => readout.Runs.Choose(static run => run is ReadoutRun.Field field ? Some(field.Of.Key) : None)).Head
            || part.Group.Bind(LinkOf);

    // --- [ANIMATION]

    private Seq<Instance<TState>> MotionRows {
        get {
            ObjectSolutionState state = owner.State;
            return SolvedRows(state.Data).Filter(row => Current(row, state) && At(row)
                .Map(static held => held.Presence.Enabled)
                .IfNone(() => widget.Present(new WidgetPresentation<TState>(row.Item, row.State, WidgetPresence.Shown)).Enabled));
        }
    }

    public override bool Animates => MotionRows.Exists(row => _links.Exists(link =>
        row.Bindings.Find(link.Link.Key).Exists(Writable) && !link.Link.Split(row.State).IsEmpty));

    public override Fin<Seq<Knob>> Knobs(Option<PoseFrame> frame)
        => Ordered(MotionRows).TraverseM(row => frame.Map(sample => Moved(row, sample, widget.Eased(sample.Progress)))
                .IfNone(() => row.State).Map(state => Channels(row, state)))
            .As().Map(static values => values.Flatten().Strict());

    private Seq<Knob> Channels(Instance<TState> row, TState state)
        => from link in _links
           where row.Bindings.Find(link.Link.Key).Exists(Writable)
           let values = link.Link.Split(state)
           let basis = Equals(state, row.Linked) ? values : link.Link.Split(row.Linked)
           from channel in toSeq(values.Index())
           select new Knob(Keyed(row, link.Link, channel.Index), Indexed(row.Ordinal, link.Position, channel.Index), link.Link.Caption,
               channel.Item.Value, channel.Item.Scale) {
               Basis = basis.At(channel.Index).Map(static part => part.Value).IfNone(channel.Item.Value),
               Format = (format, value) => link.Link.Formatted(state, channel.Index, value, format),
           };

    private Fin<TState> Moved(Instance<TState> row, PoseFrame sample, double progress)
        => _links.Filter(link => row.Bindings.Find(link.Link.Key).Exists(static binding => binding.Local)).FoldM(row.Linked, (current, link) =>
            link.Link.Posed(row.Linked, current, progress, component => sample.Values(Keyed(row, link.Link, component),
                Indexed(row.Ordinal, link.Position, component)))).As();

    private KnobAt Keyed(Instance<TState> row, WidgetLink<TState> link, int component)
        => row.Item.Identity.Match(
            Some: _ => new KnobAt(_portKey, link.Key.Identifier, row.Identity.Identifier, 0, component),
            None: () => new KnobAt(_portKey, link.Key.Identifier, row.Item.Address.Path.ToString(), row.Item.Address.Item, component));

    private KnobOrdinal Indexed(Coverage at, int position, int component) => new(display, position, at.TwigIndex, at.ItemIndex, component);

    // --- [EDITS]

    private sealed record EditScope(WidgetInstances<TState> Widget, Option<(Instance<TState> Solve, uint Model, object Ticket)> Local = default) {
        internal Seq<Instance<TState>> Rows => Local.Match(static mount => Seq(mount.Solve),
            () => Widget._presented.Value.Map(view => Ordered(toSeq(view.Rows.Values).Map(static row => row.Solve))).IfNone([]));
        internal bool Ready(Instance<TState> row) => Local.Match(mount => Widget.Interactive(row, mount.Model), () => Widget.Ready(row));
        internal bool Owns(Instance<TState> row) => Ready(row) && Local.ForAll(mount => Widget.Owns(row.Identity, mount.Ticket))
            && Widget._presented.Value.Exists(static view => view.Accepted.IsSome);

        internal Seq<Key> Locked {
            get {
                Seq<Instance<TState>> current = Rows;
                bool available = !current.IsEmpty && current.ForAll(Ready);
                return Widget._links.Choose(link => Conversions.Present(!available
                    || current.Exists(row => !row.Bindings.Find(link.Link.Key).Exists(Widget.Writable)), link.Link.Key)).Strict();
            }
        }
    }

    private static StateSource<TState> Edits(Component owner, Seq<EditScope> scopes, Source<Unit> changed)
        => StateSource.Keyed(IO.lift(() => scopes.Bind(static scope => scope.Rows.Map(static row => new Target<TState>(row.Selection, row.State))).Strict()).OnMainThread,
            changed, commit => Committed(owner, scopes, commit), atomic: true) with {
            Locked = IO.lift(() => toHashSet(scopes.Bind(static scope => scope.Locked))).OnMainThread,
        };

    private static IO<Unit> Committed(Component owner, Seq<EditScope> scopes, KeyedCommit<TState> commit) {
        HashSet<Key> requested = commit.Selection.IfNone(() => toHashSet(scopes.Bind(static scope => scope.Rows.Map(static row => row.Selection))));
        return (from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.InstanceId))
                from applied in DocumentEdit.Apply(document, new VerbNoun(commit.Name, owner.Nomen.Name), () => {
                    Seq<(EditScope Scope, Seq<Instance<TState>> Rows)> current = scopes.Map(scope =>
                        (Scope: scope, Rows: scope.Rows.Filter(row => requested.Contains(row.Selection)).Strict())).Strict();
                    Guid gesture = Guid.NewGuid();
                    return from selected in Fault.Unless(requested.IsSubsetOf(toHashSet(current.Bind(static held =>
                               held.Rows.Map(static row => row.Selection)))), RhinoReason.Declined, owner.InstanceId)
                           from edits in current.Traverse(held => held.Scope.Widget.Planned(held.Rows, commit, held.Scope.Owns, gesture)).As()
                           select edits.Flatten().Strict();
                })
                select unit).OnMainThread;
    }

    private static bool Open(Document document) => document.State is not (DocumentState.Closing or DocumentState.Closed);

    private bool Live(Document graph, ObjectSolutionState state)
        => ReferenceEquals(graph, owner.Document) && Open(graph) && ReferenceEquals(owner.State, state);

    private bool Current(Instance<TState> row, ObjectSolutionState state)
        => Live(row.Graph, state) && owner.Activity is ObjectActivity.Enabled && state.Phase is Grasshopper2.Doc.Phase.Completed && state.CurrentId == row.Revision
            && owner.Parameters.IndexOfInput(row.Origin) >= 0 && ReferenceEquals(row.Origin.PersistentDataWeak, row.OriginData)
            && Captured(row.SourceTree, row.Origin.State.Data?.Tree())
            && row.Bindings.Values.All(Attached);

    private bool Ready(Instance<TState> row)
        => !Playing && row.Pose.IsNone && row.Playback.IsNone && _presented.Value.Exists(view => Current(row, view.State)
            && view.Rows.Find(row.Identity).Exists(held => ReferenceEquals(held.Solve, row)));

    private bool Interactive(Instance<TState> row, uint model)
        => Ready(row) && _presented.Value.Exists(view => view.Model == Some(model)
            && view.Rows.Find(row.Identity).Exists(static held => held.Interactive))
            && RhinoDoc.FromRuntimeSerialNumber(model) is { IsClosing: false }
            && row.Graph.Display is { DrawWires: true } display && DocumentVisibility.IsDrawn(owner, display);

    private bool Owns(Key key, object ticket)
        => _shown.Value.Find(key).Exists(mount => ReferenceEquals(mount.Value.Ticket, ticket))
            && Receipts.Exists(current => current.ContainsKey(key));

    private bool Attached(WidgetBinding binding)
        => owner.Parameters.IndexOfInput(binding.Parameter) >= 0
            && ReferenceEquals(binding.Parameter.PersistentDataWeak, binding.Persistent)
            && Captured(binding.SourceTree, binding.Parameter.State.Data?.Tree());

    private bool Writable(WidgetBinding binding) => binding.Local && !binding.Parameter.IsDriven() && Attached(binding);

    private Fin<Seq<DocumentEdit>> Planned(
        Seq<Instance<TState>> rows, KeyedCommit<TState> commit, Func<Instance<TState>, bool> owns, Guid gesture)
        => from admitted in Fault.Unless(rows.ForAll(owns), RhinoReason.Declined, owner.InstanceId)
           from states in rows.Traverse(row => commit.Change(row.Selection, row.State).Map(after => (Before: row, After: after))).As()
           let changes = states.Filter(static row => !Equals(row.Before.State, row.After)).Strict()
           let moved = _links.Map(link => (link.Link, Rows: changes.Filter(row => !link.Link.Same(row.Before.State, row.After)).Strict()))
               .Filter(static link => !link.Rows.IsEmpty).Strict()
           from linked in Fault.Unless(changes.IsEmpty || !moved.IsEmpty, RhinoReason.Unwritable, port.Key)
           from edits in moved.Traverse(link =>
               from bindings in link.Rows.Traverse(row =>
                   from binding in row.Before.Bindings.Find(link.Link.Key).Filter(Writable)
                       .ToFin(Fault.Of(RhinoReason.Unwritable, (link.Link.Key, row.Before.Identity)))
                   from site in binding.Site.ToFin(Fault.Of(RhinoReason.Missing, (link.Link.Key, row.Before.Identity)))
                   select (Binding: binding, Site: site, row.After)).As()
               let first = bindings[0].Binding
               from shared in Fault.Unless(bindings.ForAll(row => ReferenceEquals(first.Parameter, row.Binding.Parameter)
                   && ReferenceEquals(first.Persistent, row.Binding.Persistent)), RhinoReason.Mismatched, link.Link.Key)
               from assignments in link.Link.Stored(first, bindings.Map(static row => (row.Site, row.After)), gesture)
               select assignments).As()
           from valid in Fault.Unless(rows.ForAll(owns), RhinoReason.Declined, owner.InstanceId)
           select edits.Flatten().Strict();

    // --- [LIFECYCLE]

    private static Option<uint> Model(SolutionData? result)
        => result is not null && result.CustomData.Get(nameof(ComponentRun), out uint serial) ? Some(serial) : None;

    private IO<Unit> Released(Option<Presentation> prior)
        => Interrupted(prior).Ensuring(_shown.Exchange(static _ => HashMap<Key, Owned<Mount>>())
            .Bind(static shown => Calls.Each(toSeq(shown.Values).Map(static slot => slot.Release))).Map(unit)).Uninterrupted;

    public override IO<Unit> Closing(uint model)
        => _presented.Exchange(current => current.Map(held => held.Model == Some(model)
                ? held with { Model = None, Visible = [], Accepted = Some((BoundingBox.Empty, HashMap<Key, WidgetPresentation>())) } : held))
            .Bind(prior => when(prior.Exists(held => held.Model == Some(model)), Released(prior)).As());

    public override IO<Unit> Detached
        => _presented.Exchange(static _ => None).Bind(Released);
}
