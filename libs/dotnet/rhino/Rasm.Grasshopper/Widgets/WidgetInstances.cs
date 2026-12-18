using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto.Styling;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct WidgetAddress(int Twig, int Item);

internal sealed record Instance<TState>(WidgetInstances<TState> Source, WidgetAddress At, TState State, Option<MetaData> Meta) where TState : notnull {
    public Option<DisplayRules> Rules { get; init; }
    public WidgetPresence Presence { get; init; } = WidgetPresence.Shown;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class WidgetInstances {
    internal static bool Driven(AbstractParameter parameter) => parameter.Inputs.Count > 0 || !parameter.Modifiers.IsEmpty || parameter.ExpressionEnabled;

    public abstract BoundingBox Bounds { get; }

    public abstract bool Animates { get; }

    public abstract IO<Seq<Knob>> Knobs { get; }

    public abstract IO<Unit> Attached { get; }

    public abstract Unit Published(SolutionData result, Option<DisplayRules> rules);

    public abstract IO<Unit> Posed(HashMap<KnobAt, (double Start, double End)> values, double fraction);
}

internal sealed class WidgetInstances<TState>(
    Component owner, int display, ViewportWidget<TState> widget, Seq<(WidgetLink<TState> Link, AbstractParameter Parameter, int Position)> links)
    : WidgetInstances where TState : notnull {

    // --- [STATE]

    private sealed record Gesture(Guid Id, Ref<Instance<TState>> Cell, TState Pressed) {
        public HashMap<Guid, (AbstractParameter Parameter, ITree Data)> Prior { get; init; }
    }

    private readonly Ref<HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>> _shown =
        Ref(HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>());
    private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);
    private readonly Ref<Option<EnvIO>> _scope = Ref(Option<EnvIO>.None);
    private readonly Atom<uint> _version = Atom(0u);

    private Seq<Ref<Instance<TState>>> Cells => toSeq(_shown.Value.AsIterable().OrderBy(static slot => (slot.Key.Twig, slot.Key.Item)).Select(static slot => slot.Value.Value.Cell)).Strict();

    private Seq<(WidgetLink<TState> Link, AbstractParameter Parameter, int Position)> Editable => links.Filter(static link => !Driven(link.Parameter)).Strict();

    private IO<Unit> Bumped => _version.SwapIO(static version => unchecked(version + 1u)).Map(unit);

    // --- [DISPLAY]

    public override BoundingBox Bounds
        => toSeq(_shown.Value.Values).Fold(BoundingBox.Empty, static (box, slot) => BoundingBox.Union(box, Session.Run(slot.Value.Widget.Bounds).IfFail(BoundingBox.Empty)));

    public override bool Animates {
        get {
            Seq<(WidgetLink<TState> Link, AbstractParameter Parameter, int Position)> editable = Editable;
            return toSeq(_shown.Value.Values).Exists(slot => slot.Value.Cell.Value is { Presence.Enabled: true } row &&
                editable.Exists(link => !link.Link.Split(row.State).IsEmpty));
        }
    }

    public StateSource<TState> State
        => new(IO.lift(() => Cells.Map(static cell => cell.Value.State).Strict()), HostEvent.Of(_version).Signal().Feed, commit => Committed(Cells, commit)) { Locked = Locked };

    private IO<HashSet<Key>> Locked => IO.lift(() => toHashSet(links.Filter(static link => Driven(link.Parameter)).Map(static link => link.Link.Key)));

    // --- [SOLUTION]

    public Fin<TState> Read(IDataAccess access, Pear<TState> state) {
        WidgetAddress at = access.CountOut > 0 && access.AccessOut(0) is Access.Item && access.CoverageOut(0) is var coverage
            ? new WidgetAddress(coverage.TwigIndex, coverage.ItemIndex)
            : new WidgetAddress(0, access.Index);
        return links.FoldM(state.Item, (current, link) => link.Link.Read(access, owner.Parameters.IndexOfInput(link.Parameter), at, current)).As().Map(read => {
            access.CustomData.Add(new Instance<TState>(this, at, read, Optional(state.Meta)));
            return read;
        });
    }

    // --- [PUBLICATION]

    public override Unit Published(SolutionData result, Option<DisplayRules> rules) => ignore(Session.StartAsync(Reconciled(result, rules).OnMainThread));

    private IO<Unit> Reconciled(SolutionData result, Option<DisplayRules> rules)
        => from open in IO.lift(() => _scope.Value.Filter(_ => owner.State.CurrentId == result.Id))
           from placed in open.Traverse(entered => Presented
               .Map(present => toSeq(result.CustomData.BagContents.OfType<Instance<TState>>())
                   .Filter(row => ReferenceEquals(row.Source, this))
                   .Map(row => present(row with { Rules = rules }))
                   .Strict())
               .Bind(Placed)
               .Bind(_ => IO.lift(() => {
                   owner.Attributes?.InvalidateLayout();
                   owner.OnLayoutChanged();
               }))
               .Scoped(Some(entered))).As()
           select unit;

    private IO<Unit> Placed(Seq<Instance<TState>> rows)
        => from shown in IO.lift(() => _shown.Value)
           let addresses = toHashSet(rows.Map(static row => row.At))
           from cleared in toSeq(shown.Keys).Filter(at => !addresses.Contains(at)).MapM(at => Scopes.Clear(_shown, at))
           from placed in rows.MapM(row => shown.Find(row.At).Match(
               Some: slot => when(slot.Value.Cell.Value != row, IO.lift(() => atomic(() => slot.Value.Cell.Value = row)).Map(static _ => unit)).As(),
               None: () => Scopes.Replace(_shown, row.At, Shown(row)).Map(static _ => unit)))
           from bumped in Bumped
           select unit;

    private IO<(Ref<Instance<TState>> Cell, ShownWidget Widget)> Shown(Instance<TState> row)
        => from cell in IO.lift(() => Ref(row))
           from shown in widget.Widget.Show(new WidgetSource<TState>.State(
               new StateSource<TState>(IO.lift(() => Seq(cell.Value.State)), HostEvent.Of(cell).Signal().Feed, commit => Committed(Seq(cell), commit)) { Locked = Locked },
               new WidgetHost.Overlay { Owner = Some(owner.InstanceId) }) {
               Presence = IO.lift(() => cell.Value.Presence),
               Follows = true,
               Drafted = Some<Func<Option<TState>, IO<Unit>>>(draft => Drafted(cell, draft)),
           })
           select (cell, shown);

    // --- [PRESENCE]

    private IO<Func<Instance<TState>, Instance<TState>>> Presented
        => IO.lift(() => {
            Guises guises = owner.Document?.Display.Guises ?? Defaults.UserDefault;
            Color standard = links.Choose(static link => Optional(link.Parameter.ColourOverride)).Head.Map(static colour => colour.ToEto()).IfNone(guises.Standard.Curves.Colour);
            WidgetStyleSheet normal = Tinted(standard);
            WidgetStyleSheet selected = owner.Selected && owner.Document?.Display.OnlySelected is false && guises.Selected.Curves.HasColour
                ? Tinted(guises.Selected.Curves.Colour)
                : WidgetStyleSheet.Empty;
            bool visible = owner is { Activity: ObjectActivity.Enabled, Document: { State: DocumentState.Active, Display: { Enabled: true } shown } }
                && (shown.DrawWires || shown.DrawMeshes)
                && (shown.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);
            return fun((Instance<TState> row) => {
                WidgetPresence stated = widget.Presence(row.State);
                Option<(DisplayRules Rules, MetaData Meta)> declared =
                    from rules in row.Rules
                    from meta in row.Meta
                    select (rules, meta);
                bool hidden = declared.Exists(rule => rule.Rules.DoesHide(rule.Meta));
                WidgetStyleSheet ink = declared.Bind(rule => Conversions.Present(rule.Rules.DoesTint(rule.Meta, out Color tint), tint))
                    .Map(Tinted).IfNone(normal);
                return row with {
                    Presence = stated with {
                        Visible = stated.Visible && visible && !hidden,
                        Enabled = stated.Enabled && !hidden,
                        StyleSheet = ink.Combine(stated.StyleSheet).Combine(selected),
                    },
                };
            });
        });

    private static WidgetStyleSheet Tinted(Color colour) => WidgetStyleSheet.Empty.Tinted(new ColorBinding.Set(EtoAppearance.Tone(colour)));

    private IO<Unit> Dressed
        => from present in Presented
           let changes = Cells.Map(cell => (Cell: cell, Next: present(cell.Value)))
               .Filter(static held => held.Next.Presence != held.Cell.Value.Presence).Strict()
           from dressed in unless(changes.IsEmpty, IO.lift(() => atomic(() => changes.Iter(static held => held.Cell.Value = held.Next))) >> Bumped).As()
           select unit;

    // --- [ANIMATION]

    public override IO<Seq<Knob>> Knobs
        => IO.lift(() => {
            Seq<(WidgetLink<TState> Link, AbstractParameter Parameter, int Position)> editable = Editable;
            return Cells.Map(static cell => cell.Value).Filter(static row => row.Presence.Enabled).Bind(row => editable
                .Bind(link => link.Link.Split(row.State).Map((part, component) =>
                    new Knob(new KnobAt(display, row.At, link.Position, component), link.Link.Caption, part.Value, part.Scale)))).Strict();
        });

    public override IO<Unit> Posed(HashMap<KnobAt, (double Start, double End)> values, double fraction)
        => from available in IO.lift(() => Fault.Unless(_gesture.Value.IsNone, RhinoReason.Taken, owner.InstanceId))
           from moved in IO.lift(() => {
               double eased = widget.Easing.At(Fraction.Clamped((float)fraction)).Map(static at => at.Progress).IfNone(fraction);
               Seq<(WidgetLink<TState> Link, AbstractParameter Parameter, int Position)> editable = Editable;
               Fin<TState> Pose(Instance<TState> row)
                   => editable.FoldM(row.State, (state, link) => {
                       Seq<(double Value, Option<Scale> Scale)> parts = link.Link.Split(state);
                       Seq<double> next = parts.Map((part, component) => values.Find(new KnobAt(display, row.At, link.Position, component))
                           .Map(ends => double.Lerp(ends.Start, ends.End, eased)).IfNone(part.Value)).Strict();
                       return next == parts.Map(static part => part.Value) ? state : link.Link.Joined(state, next);
                   }).As();
               return Cells.Filter(static cell => cell.Value.Presence.Enabled)
                   .TraverseM(cell => Pose(cell.Value).Map(next => (Cell: cell, Next: next))).As();
           })
           from stored in Assigned(moved, None)
           select unit;

    // --- [GESTURES]

    private IO<Unit> Committed(Seq<Ref<Instance<TState>>> cells, Commit<TState> commit)
        => from open in IO.lift(() => _gesture.Value)
           from available in IO.lift(Fault.Unless(open.ForAll(gesture => cells.Count is 1 && ReferenceEquals(cells[0], gesture.Cell)), RhinoReason.Taken, owner.InstanceId))
           from moves in IO.lift(() => cells.Traverse(cell => commit.Change(open.Map(static gesture => gesture.Pressed).IfNone(cell.Value.State))
               .Map(next => (Cell: cell, Next: next))).As())
           from written in Assigned(moves, Some((new VerbNoun(commit.Name, owner.Nomen.Name), open.Map(static gesture => gesture.Id).IfNone(Guid.NewGuid))))
           from closed in _gesture.Exchange(static _ => None)
           select unit;

    private IO<Unit> Drafted(Ref<Instance<TState>> cell, Option<TState> draft) {
        IO<Unit> Restored(VerbNoun name, Gesture gesture) {
            IO<Unit> reset = atomicIO(() => {
                cell.Value = cell.Value with { State = gesture.Pressed };
                _gesture.Value = None;
            });
            return Applied(name, gesture.Id, toSeq(gesture.Prior.Values)) >> reset >> Bumped;
        }

        return from open in IO.lift(() => _gesture.Value)
               from available in IO.lift(Fault.Unless(open.ForAll(gesture => ReferenceEquals(gesture.Cell, cell)), RhinoReason.Taken, owner.InstanceId))
               let name = new VerbNoun("Edit", owner.Nomen.Name)
               from changed in draft.Match(
                   Some: state => {
                       Gesture gesture = open.IfNone(() => new Gesture(Guid.NewGuid(), cell, cell.Value.State));
                       return from prior in Assigned(Seq((Cell: cell, Next: state)), Some((name, gesture.Id)))
                              from kept in _gesture.Exchange(_ => Some(gesture with { Prior = gesture.Prior.TryAddRange(prior) }))
                              select unit;
                   },
                   None: () => open.Map(gesture => Restored(name, gesture)).IfNone(unitIO))
               select unit;
    }

    // --- [WRITES]

    private IO<Seq<(Guid, (AbstractParameter Parameter, ITree Data))>> Assigned(
        Seq<(Ref<Instance<TState>> Cell, TState Next)> moves, Option<(VerbNoun Name, Guid Gesture)> record)
        => from changed in IO.lift(() => moves.Map(static move => (move.Cell, Before: move.Cell.Value, move.Next))
               .Filter(static move => !Equals(move.Before.State, move.Next)).Strict())
           let moved = links.Filter(link => changed.Exists(move => !link.Link.Same(move.Before.State, move.Next))).Strict()
           let states = moved.IsEmpty ? HashMap<WidgetAddress, TState>() : _shown.Value.Map(static slot => slot.Value.Cell.Value.State)
               .SetItems(changed.Map(static move => (move.Before.At, move.Next)))
           from edits in IO.lift(moved.TraverseM(link =>
               from writable in Fault.Unless(!Driven(link.Parameter), RhinoReason.Unwritable, link.Link.Key)
               let prior = link.Parameter.PersistentDataWeak
               from next in link.Link.Stored(prior, states)
               select (link.Parameter, Prior: prior, Next: next)).As())
           let prior = edits.Map(static edit => (edit.Parameter.InstanceId, (edit.Parameter, Data: edit.Prior))).Strict()
           let writes = edits.Map(static edit => (edit.Parameter, Data: edit.Next)).Strict()
           from applied in record.Match(
               Some: edit => Applied(edit.Name, edit.Gesture, writes),
               None: () => Persisted(writes, prior.Map(static row => row.Item2)))
           from swapped in unless(changed.IsEmpty, IO.lift(() => atomic(() => changed.Iter(static move => move.Cell.Value = move.Cell.Value with { State = move.Next }))) >> Bumped).As()
           select prior;

    private static IO<Unit> Persisted(Seq<(AbstractParameter Parameter, ITree Data)> writes, Seq<(AbstractParameter Parameter, ITree Data)> prior) {
        static IO<Unit> Write(Seq<(AbstractParameter Parameter, ITree Data)> rows)
            => IO.lift(() => rows.Iter(static write => {
                write.Parameter.PersistentDataWeak = write.Data;
                write.Parameter.Expire();
            }));

        return Write(writes) | @catch(error => Write(prior).MapFail(failed => Error.Many(error, failed)) >> IO.fail<Unit>(error));
    }

    private IO<Unit> Applied(VerbNoun name, Guid gesture, Seq<(AbstractParameter Parameter, ITree Data)> writes)
        => when(!writes.IsEmpty, IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
            .Bind(document => DocumentEdit.Apply(document, name,
                writes.Map(write => (DocumentEdit)new DocumentEdit.Assign(write.Parameter, write.Data) { Gesture = gesture }))).Map(unit)).As();

    // --- [LIFECYCLE]

    public override IO<Unit> Attached
        => from open in IO.env
           from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
           from kept in Scopes.Changed(() => _scope.Value, value => atomic(() => _scope.Value = value), Some(open))
           from cleared in Scopes.Released(_shown.Exchange(static _ => HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>()).Map(static _ => unit))
           from reset in Scopes.Released(_gesture.Exchange(static _ => None).Map(unit))
           let display = document.Display
           let changes = MainLoop.Idle.Choose(_ => Some((display.Enabled, display.OnlySelected, display.DrawWires, display.DrawMeshes, display.Guises, Defaults.UserDefault)))
               .Distinct(static _ => unit, static settings => settings).Signal()
           from dressed in (HostEvent.Of<ObjectEventArgs>(handler => owner.SelectedChanged += handler, handler => owner.SelectedChanged -= handler).Signal()
                   + HostEvent.Of<ObjectEventArgs>(handler => owner.ActivityChanged += handler, handler => owner.ActivityChanged -= handler).Signal()
                   + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal()
                   + HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Signal()
                   + changes)
               .Within(_ => Dressed)
           select unit;
}
