using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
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
using Rasm.UI.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct WidgetAddress(int Twig, int Item);

internal sealed record Instance<TState>(object Source, WidgetAddress At, TState State, Option<MetaData> Meta) where TState : notnull {
    public Option<Color> Tint { get; init; }
    public WidgetPresence Presence { get; init; } = WidgetPresence.Shown;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DisplayWatch {
    public static HostEvent<Unit> Of(Document document)
        => MainLoop.Idle.Choose(_ => Some(Read(document))).Distinct(static _ => unit, static settings => settings).Signal;

    private static (bool Enabled, bool OnlySelected, bool DrawWires, bool DrawMeshes, Guises? Guises, Guises User) Read(Document document)
        => (document.Display.Enabled, document.Display.OnlySelected, document.Display.DrawWires, document.Display.DrawMeshes, document.Display.Guises, Defaults.UserDefault);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class WidgetInstances {
    public abstract BoundingBox Bounds { get; }

    public abstract bool Animates { get; }

    public abstract IO<Seq<Knob>> Knobs { get; }

    public abstract IO<Unit> Attached { get; }

    public abstract Unit Published(SolutionData result, Option<DisplayRules> rules);

    public abstract IO<Unit> Posed(HashMap<KnobAt, (double Start, double End)> values, double fraction);
}

internal sealed class WidgetInstances<TState>(IDocumentObject owner, int display, ViewportWidget<TState> widget, Seq<(WidgetLink<TState> Link, AbstractParameter Parameter)> links)
    : WidgetInstances where TState : notnull {

    // --- [STATE]

    private sealed record Gesture(Guid Id, Ref<Instance<TState>> Cell, TState Pressed, Seq<(AbstractParameter Parameter, ITree Data)> Prior);

    private readonly Ref<HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>> _shown = Ref(HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>());
    private readonly Ref<Option<Gesture>> _gesture = Ref(Option<Gesture>.None);
    private readonly Ref<Option<EnvIO>> _scope = Ref(Option<EnvIO>.None);
    private readonly Atom<uint> _version = Atom(0u);
    private readonly Seq<string> _captions = links.Map(static link => link.Link.Port.Nomen.Name).Strict();

    private Seq<Ref<Instance<TState>>> Cells
        => toSeq(_shown.Value.AsIterable().OrderBy(static slot => (slot.Key.Twig, slot.Key.Item)).Select(static slot => slot.Value.Value.Cell)).Strict();

    private HashMap<WidgetAddress, TState> States => _shown.Value.Map(static slot => slot.Value.Cell.Value.State);

    private static bool Driven(AbstractParameter parameter) => parameter.Inputs.Count > 0 || !parameter.Modifiers.IsEmpty || parameter.ExpressionEnabled;

    private IO<Unit> Bumped => IO.lift(() => _version.Swap(static version => unchecked(version + 1u))).Map(static _ => unit);

    // --- [DISPLAY]

    public override BoundingBox Bounds
        => toSeq(_shown.Value.Values).Fold(BoundingBox.Empty, static (box, slot) => BoundingBox.Union(box, Session.Run(slot.Value.Widget.Bounds).IfFail(BoundingBox.Empty)));

    public override bool Animates => !_shown.Value.IsEmpty && links.Exists(static link => !Driven(link.Parameter));

    public StateSource<TState> State
        => new(IO.lift(() => Cells.Map(static cell => cell.Value.State)), HostEvent.Of(_version).Signal.Source, commit => Committed(Cells, commit));

    // --- [SOLUTION]

    public Fin<TState> Read(IDataAccess access, TState state) {
        WidgetAddress at = access.CountOut > 0 && access.AccessOut(0) is Access.Item && access.CoverageOut(0) is var coverage
            ? new WidgetAddress(coverage.TwigIndex, coverage.ItemIndex)
            : new WidgetAddress(0, access.Index);
        return links.FoldM(state, (current, link) => link.Link.Read(access, Indexed(link.Parameter), at, current)).As().Map(read => {
            access.CustomData.Add(new Instance<TState>(this, at, read,
                access.CountIn > 0 && access.AccessIn(0) is Access.Item && access.GetIPear(0, out IPear pear) ? Optional(pear?.Meta) : None));
            return read;
        });
    }

    private int Indexed(AbstractParameter parameter) => Optional(owner as Component).Map(component => component.Parameters.IndexOfInput(parameter)).IfNone(-1);

    // --- [PUBLICATION]

    public override Unit Published(SolutionData result, Option<DisplayRules> rules) => ignore(Session.Start(Reconciled(result, rules).OnMainThread));

    private IO<Unit> Reconciled(SolutionData result, Option<DisplayRules> rules)
        => from open in IO.lift(() => _scope.Value.Filter(_ => owner.State.CurrentId == result.Id))
           from placed in open.Traverse(entered => Rows(result, rules).Bind(Placed).Bind(_ => IO.lift(() => {
               owner.Attributes?.InvalidateLayout();
               owner.OnLayoutChanged();
           })).Scoped(Some(entered))).As()
           select unit;

    private IO<Seq<Instance<TState>>> Rows(SolutionData result, Option<DisplayRules> rules)
        => Presented.Map(present => toSeq(result.CustomData.BagContents.OfType<Instance<TState>>())
            .Filter(row => ReferenceEquals(row.Source, this) && !rules.Exists(set => row.Meta.Exists(set.DoesHide)))
            .Map(row => present(row with { Tint = rules.Bind(set => row.Meta.Bind(meta => Conversions.Present(set.DoesTint(meta, out Color tint), tint))) }))
            .Strict());

    private IO<Unit> Placed(Seq<Instance<TState>> rows)
        => from shown in IO.lift(() => _shown.Value)
           let addresses = toHashSet(rows.Map(static row => row.At))
           from cleared in toSeq(shown.Keys).Filter(at => !addresses.Contains(at)).MapM(at => Products.Clear(_shown, at))
           from placed in rows.MapM(row => _shown.Value.Find(row.At).Match(
               Some: slot => when(slot.Value.Cell.Value != row, IO.lift(() => atomic(() => slot.Value.Cell.Value = row)).Map(static _ => unit)).As(),
               None: () => Products.Replace(_shown, row.At, Shown(row)).Map(static _ => unit)))
           from bumped in Bumped
           select unit;

    private IO<(Ref<Instance<TState>> Cell, ShownWidget Widget)> Shown(Instance<TState> row)
        => from cell in IO.lift(() => Ref(row))
           from shown in widget.Widget.Show(new WidgetSource<TState>.State(
               new StateSource<TState>(IO.lift(() => Seq(cell.Value.State)), HostEvent.Of(cell).Signal.Source, commit => Committed(Seq(cell), commit)),
               new Residence.Overlay { Owner = Some(owner.InstanceId) }) {
               Presence = IO.lift(() => cell.Value.Presence),
               Locked = IO.lift(() => toHashSet(links.Filter(static link => Driven(link.Parameter)).Map(static link => link.Link.Key))),
               Follows = true,
               Drafted = Some<Func<Option<TState>, IO<Unit>>>(draft => Drafted(cell, draft)),
           })
           select (cell, shown);

    // --- [PRESENCE]

    private IO<Func<Instance<TState>, Instance<TState>>> Presented
        => IO.lift(() => {
            Guises guises = owner.Document?.Display.Guises ?? Defaults.UserDefault;
            Color standard = links.Choose(static link => Optional(link.Parameter.ColourOverride)).Head.Map(static colour => colour.ToEto()).IfNone(guises.Standard.Curves.Colour);
            WidgetStyleSheet selected = owner.Selected && owner.Document?.Display.OnlySelected is false && guises.Selected.Curves.HasColour ? Tinted(guises.Selected.Curves.Colour) : WidgetStyleSheet.Empty;
            bool visible = owner is { Activity: ObjectActivity.Enabled, Document: { State: DocumentState.Active, Display: { Enabled: true } shown } }
                && (shown.DrawWires || shown.DrawMeshes)
                && (shown.OnlySelected ? owner.Selected : owner.Display is ObjectDisplay.Visible);
            return fun((Instance<TState> row) => {
                WidgetPresence stated = widget.Presence(row.State);
                return row with {
                    Presence = stated with {
                        Visible = stated.Visible && visible,
                        StyleSheet = Tinted(row.Tint.IfNone(standard)).Combine(stated.StyleSheet).Combine(selected),
                    },
                };
            });
        });

    private static WidgetStyleSheet Tinted(Color colour) => WidgetStyleSheet.Empty.Tinted(new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, colour.R, colour.G, colour.B, colour.A)));

    private IO<Unit> Dressed
        => Presented.Bind(present => IO.lift(() => Cells
                .Map(cell => (Cell: cell, Next: present(cell.Value)))
                .Filter(static held => held.Next.Presence != held.Cell.Value.Presence)
                .Iter(static held => atomic(() => held.Cell.Value = held.Next))))
            .Bind(_ => Bumped);

    // --- [KNOBS]

    public override IO<Seq<Knob>> Knobs
        => IO.lift(() => Cells.Map(static cell => cell.Value).Filter(static row => row.Presence.Enabled).Bind(row => links
            .Map((link, position) => (Link: link, Position: position))
            .Filter(static held => !Driven(held.Link.Parameter))
            .Bind(held => held.Link.Link.Split(row.State).Map((part, component) =>
                new Knob(new KnobAt(display, row.At, held.Position, component), _captions[held.Position], part.Value, part.Scale)))).Strict());

    public override IO<Unit> Posed(HashMap<KnobAt, (double Start, double End)> values, double fraction)
        => from eased in IO.lift(() => widget.Easing.At(Fraction.Clamped((float)fraction)).Map(static at => at.Progress).IfNone(fraction))
           from moves in IO.lift(() => Cells.Map(cell => (Cell: cell, Before: cell.Value.State, After: Interpolated(cell.Value, values, eased))).Strict())
           from swapped in IO.lift(() => atomic(() => moves.Iter(move => move.Cell.Value = move.Cell.Value with { State = move.After })))
           let moved = links.Filter(link => !Driven(link.Parameter) && moves.Exists(move => !link.Link.Same(move.Before, move.After))).Strict()
           from stored in IO.lift(() => moved.Iter(link => {
               link.Parameter.PersistentDataWeak = link.Link.Stored(link.Parameter, States);
               link.Parameter.Expire();
           }))
           from bumped in Bumped
           select unit;

    private TState Interpolated(Instance<TState> row, HashMap<KnobAt, (double Start, double End)> values, double eased)
        => links.Map((link, position) => (Link: link.Link, Driven: Driven(link.Parameter), Position: position))
            .Filter(static held => !held.Driven)
            .Fold(row.State, (state, held) => held.Link.Joined(state, held.Link.Split(state)
                    .Map((part, component) => values.Find(new KnobAt(display, row.At, held.Position, component)).Map(ends => double.Lerp(ends.Start, ends.End, eased)).IfNone(part.Value))
                    .Strict())
                .IfFail(state));

    // --- [EDITS]

    private IO<Unit> Committed(Seq<Ref<Instance<TState>>> cells, Commit<TState> commit)
        => from moves in IO.lift(() => cells.Traverse(cell => commit.Change(cell.Value.State).Map(next => (Cell: cell, Next: next))).As())
           from gesture in _gesture.Exchange(static _ => None)
           from written in Assigned(moves, new VerbNoun(commit.Name, owner.Nomen.Name), gesture.Map(static open => open.Id).IfNone(Guid.NewGuid))
           select unit;

    private IO<Unit> Drafted(Ref<Instance<TState>> cell, Option<TState> draft)
        => draft.Match(
            Some: state =>
                from open in IO.lift(() => atomic(() => _gesture.Swap(held => held | Some(new Gesture(Guid.NewGuid(), cell, cell.Value.State, links.Map(static link => (link.Parameter, link.Parameter.PersistentDataWeak)).Strict())))))
                from written in open.Traverse(gesture => Assigned(Seq((Cell: cell, Next: state)), new VerbNoun("Edit", owner.Nomen.Name), gesture.Id)).As()
                select unit,
            None: () =>
                from closed in _gesture.Exchange(static _ => None)
                from restored in closed.Traverse(gesture =>
                    from reverted in IO.lift(() => atomic(() => gesture.Cell.Value = gesture.Cell.Value with { State = gesture.Pressed }))
                    from applied in Applied(new VerbNoun("Edit", owner.Nomen.Name), gesture.Prior.Map(prior => (DocumentEdit)new DocumentEdit.Assign(prior.Parameter, prior.Data) { Gesture = gesture.Id }))
                    select unit).As()
                from bumped in Bumped
                select unit);

    private IO<Unit> Assigned(Seq<(Ref<Instance<TState>> Cell, TState Next)> moves, VerbNoun name, Guid gesture)
        => from before in IO.lift(() => moves.Map(static move => (move.Cell, Before: move.Cell.Value.State, move.Next)).Strict())
           from swapped in IO.lift(() => atomic(() => moves.Iter(move => move.Cell.Value = move.Cell.Value with { State = move.Next })))
           let moved = links.Filter(link => !Driven(link.Parameter) && before.Exists(move => !link.Link.Same(move.Before, move.Next))).Strict()
           from applied in when(!moved.IsEmpty, Applied(name, moved.Map(link => (DocumentEdit)new DocumentEdit.Assign(link.Parameter, link.Link.Stored(link.Parameter, States)) { Gesture = gesture }))).As()
           from bumped in Bumped
           select unit;

    private IO<Unit> Applied(VerbNoun name, Seq<DocumentEdit> edits)
        => IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name)).Bind(document => DocumentEdit.Apply(document, name, edits)).Map(static _ => unit);

    // --- [LIFECYCLE]

    public override IO<Unit> Attached
        => from open in IO.env
           from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
           from kept in Products.Changed(() => _scope.Value, value => atomic(() => _scope.Value = value), Some(open))
           from cleared in Products.Released(_shown.Exchange(static _ => HashMap<WidgetAddress, Owned<(Ref<Instance<TState>> Cell, ShownWidget Widget)>>()).Map(static _ => unit))
           from dressed in (HostEvent.Of<ObjectEventArgs>(handler => owner.SelectedChanged += handler, handler => owner.SelectedChanged -= handler).Signal
                   + HostEvent.Of<ObjectEventArgs>(handler => owner.ActivityChanged += handler, handler => owner.ActivityChanged -= handler).Signal
                   + HostEvent.Of<ObjectEventArgs>(handler => owner.DisplayChanged += handler, handler => owner.DisplayChanged -= handler).Signal
                   + HostEvent.Of<DocumentStateEventArgs>(handler => document.StateChanged += handler, handler => document.StateChanged -= handler).Signal
                   + DisplayWatch.Of(document))
               .Within(_ => Dressed)
           select unit;
}
