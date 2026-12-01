using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Doc;
using Rasm.Rhino;
using Rasm.Rhino.UI.Rows;
using Rasm.Rhino.Widgets;
using WidgetAddress = (int Twig, int Item);

namespace Rasm.Grasshopper.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IWidgetDisplay {
    public BoundingBox Bounds { get; }

    public Unit Published(SolutionData result, Option<DisplayRules> rules);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Instance<TState>(object Source, WidgetAddress At, TState State, Option<MetaData> Meta) {
    public Option<Color> Tint { get; init; }
    public WidgetPresence Presence { get; init; } = WidgetPresence.Shown;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetInstances<TState>(
    IDocumentObject owner, Func<WidgetState<TState>, Widget> definition, Func<TState, WidgetPresence> presence, Seq<Held<TState>> held, Func<IParameter, int> index)
    : IWidgetDisplay where TState : notnull {

    // --- [STATE]

    private sealed record Gesture(Atom<Instance<TState>> Cell, TState Pressed, Seq<(IParameter Parameter, ITree Data)> Prior, IO<Unit> Withdrawn);

    private readonly Ref<HashMap<WidgetAddress, Owned<(Atom<Instance<TState>> Cell, ShownWidget Widget)>>> shown = Ref(HashMap<WidgetAddress, Owned<(Atom<Instance<TState>> Cell, ShownWidget Widget)>>());
    private readonly Ref<Option<Gesture>> gesture = Ref(Option<Gesture>.None);
    private readonly Ref<Option<EnvIO>> scope = Ref(Option<EnvIO>.None);

    public BoundingBox Bounds =>
        toSeq(shown.Value.Values).Fold(BoundingBox.Empty, static (box, slot) => BoundingBox.Union(box, Session.Run(slot.Value.Widget.Bounds, BoundingBox.Empty)));

    // --- [SOLUTION]

    public Fin<TState> Read(IDataAccess access, TState state) =>
        Address(access) switch {
            var at =>
                from read in held.Fold(FinSucc(state), (current, port) => current.Bind(next => port.Read(access, index(port.Parameter), at, next)))
                from added in Added(access, new Instance<TState>(this, at, read, Meta(access)))
                select read,
        };

    private static Fin<Unit> Added(IDataAccess access, Instance<TState> row) {
        access.CustomData.Add(row);
        return unit;
    }

    private static WidgetAddress Address(IDataAccess access) =>
        access.CountOut > 0 && access.AccessOut(0) is Access.Item ? access.CoverageOut(0) switch { var coverage => (coverage.TwigIndex, coverage.ItemIndex) } : (0, access.Index);

    private static Option<MetaData> Meta(IDataAccess access) =>
        access.CountIn > 0 && access.AccessIn(0) is Access.Item && access.GetIPear(0, out IPear pear) ? Optional(pear?.Meta) : None;

    // --- [PUBLICATION]

    public Unit Published(SolutionData result, Option<DisplayRules> rules) =>
        OperatingSystem.IsMacOSVersionAtLeast(27) ? Session.Start(Reconciled(result, rules).OnUiThread()) : unit;

    [SupportedOSPlatform("macos27.0")]
    private IO<Unit> Reconciled(SolutionData result, Option<DisplayRules> rules) =>
        from open in IO.lift(() => scope.Value.Filter(_ => owner.State.CurrentId == result.Id))
        from placed in open.Traverse(entered => Placed(Rows(result, rules)).Scoped(entered)).As()
        select unit;

    private Seq<Instance<TState>> Rows(SolutionData result, Option<DisplayRules> rules) =>
        toSeq(result.CustomData.BagContents.OfType<Instance<TState>>())
            .Filter(row => ReferenceEquals(row.Source, this) && !rules.Exists(set => row.Meta.Exists(set.DoesHide)))
            .Map(row => rules.Bind(set => row.Meta.Bind(meta => Conversions.Present(set.DoesTint(meta, out Color tint), tint))) switch {
                var tint => row with { Tint = tint, Presence = Presences.Of(owner, held, presence(row.State), tint) },
            })
            .Strict();

    [SupportedOSPlatform("macos27.0")]
    private IO<Unit> Placed(Seq<Instance<TState>> rows) =>
        from cleared in Products.Each(toSeq(shown.Value.Keys).Filter(at => !rows.Exists(row => row.At == at)).Map(at => Products.Clear(shown, at)))
        from placed in Products.Each(rows.Map(row => shown.Value.Find(row.At).Match(
            Some: slot => IO.lift(() => ignore(slot.Value.Cell.SwapMaybe(current => current == row ? None : Some(row)))),
            None: () => Products.Replace(shown, row.At, Shown(row)).Map(static _ => unit))))
        select unit;

    [SupportedOSPlatform("macos27.0")]
    private IO<(Atom<Instance<TState>> Cell, ShownWidget Widget)> Shown(Instance<TState> row) =>
        from cell in IO.lift(() => Atom(row))
        from widget in Hosts.Show(
            new WidgetBinding<TState>(IO.lift(() => cell.Value.State), edit => Edited(cell, edit)) {
                Follows = true,
                Changed = Some(Subscriptions.Changed(cell).Choose(static _ => Some(unit))),
                Presence = IO.lift(() => cell.Value.Presence),
            },
            definition,
            new WidgetHost.Overlay { Owner = Some(owner.InstanceId) })
        select (cell, widget);

    // --- [GESTURE]

    private IO<Unit> Edited(Atom<Instance<TState>> cell, Edit<TState> edit) =>
        edit.Switch(
            (Self: this, Cell: cell),
            changed: static (at, changed) => at.Self.Changed(at.Cell, changed.Value, changed.Applies),
            cancel: static (at, _) => at.Self.Restored);

    private IO<Unit> Changed(Atom<Instance<TState>> cell, TState next, bool applies) =>
        from moved in IO.lift(() => held.Filter(port => !port.Driven && !port.Same(cell.Value.State, next)).Strict())
        from written in unless(moved.IsEmpty, Written(cell, next, moved)).As()
        from closed in when(applies, gesture.Exchange(static _ => None).Map(static _ => unit)).As()
        select unit;

    private IO<Unit> Written(Atom<Instance<TState>> cell, TState next, Seq<Held<TState>> moved) =>
        from opened in when(gesture.Value.IsNone, Opened(cell)).As()
        from written in IO.lift(() => {
            cell.Swap(row => row with { State = next });
            HashMap<WidgetAddress, TState> states = shown.Value.Map(static slot => slot.Value.Cell.Value.State);
            moved.Iter(port => port.Write(states));
            Optional(owner.Document).Iter(document => moved.Iter(port => document.Solution.DelayedExpire(port.Parameter)));
        })
        select unit;

    private IO<Unit> Opened(Atom<Instance<TState>> cell) =>
        from prior in IO.lift(() => held.Map(static port => (port.Parameter, Data: port.Parameter.PersistentDataWeak)).Strict())
        from withdrawn in DocumentEdits.Recorded(
            owner, new Record(new VerbNoun("Edit", owner.Nomen.Name), [.. prior.Map(static row => (Grasshopper2.Undo.Action)new PersistentDataAction(row.Parameter, Guid.Empty))]))
        from opened in gesture.Exchange(_ => Some(new Gesture(cell, cell.Value.State, prior, withdrawn)))
        select unit;

    private IO<Unit> Restored =>
        gesture.Exchange(static _ => None).Bind(open => open.Traverse(begun =>
            IO.lift(() => {
                begun.Prior.Iter(static row => row.Parameter.PersistentDataWeak = row.Data);
                begun.Cell.Swap(row => row with { State = begun.Pressed });
                Optional(owner.Document).Iter(document => begun.Prior.Iter(row => document.Solution.DelayedExpire(row.Parameter)));
            }) >> begun.Withdrawn).As().Map(static _ => unit));

    // --- [LIFECYCLE]

    public IO<Unit> Attached =>
        from open in IO.env
        from document in IO.lift(() => Conversions.Required(owner.Document, subject: owner.Nomen.Name))
        from kept in Products.Changed(() => scope.Value, value => atomic(() => scope.Value = value), Some(open))
        from cleared in Products.Released(shown.Exchange(static _ => HashMap<WidgetAddress, Owned<(Atom<Instance<TState>> Cell, ShownWidget Widget)>>()).Map(static _ => unit))
        from dressed in Presences.Changes(owner, document).Attach(_ => IO.lift(Dressed))
        select unit;

    private Unit Dressed() =>
        toSeq(shown.Value.Values).Iter(slot => ignore(slot.Value.Cell.SwapMaybe(row =>
            Presences.Of(owner, held, presence(row.State), row.Tint) switch { var next => next == row.Presence ? None : Some(row with { Presence = next }) })));
}
