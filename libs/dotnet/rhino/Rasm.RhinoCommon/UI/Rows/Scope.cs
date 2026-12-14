using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Rows;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record CommitMode {
    public bool Drafts => Map(immediate: false, revertible: false, deferred: true, targets: false, contents: false);

    public sealed record Immediate : CommitMode;

    public sealed record Revertible(ValueSet Opening) : CommitMode;

    public sealed record Deferred(ValueSet Edits) : CommitMode;

    public sealed record Targets : CommitMode {
        internal Targets(ObjectPropertiesPage page) => Page = page;

        internal ObjectPropertiesPage Page { get; }
    }

    public sealed record Contents : CommitMode {
        internal Contents(EtoContentUISection3 section) => Section = section;

        internal EtoContentUISection3 Section { get; }
    }
}

public sealed record RowRule(Func<RowScope, IO<bool>> Holds) {
    public Func<RowScope, Seq<HostEvent<Unit>>> Changes { get; init; } = static _ => [];

    public static RowRule Over<T>(Func<RowScope, Preference<T>> store, Func<T, bool> holds)
        => new(scope => store(scope).Read.Map(holds)) { Changes = scope => [store(scope).Signal] };

    public static RowRule operator &(RowRule left, RowRule right)
        => new(scope => left.Holds(scope).Bind(held => held ? right.Holds(scope) : IO.pure(value: false))) { Changes = scope => left.Changes(scope) + right.Changes(scope) };

    public static RowRule operator |(RowRule left, RowRule right)
        => new(scope => left.Holds(scope).Bind(held => held ? IO.pure(value: true) : right.Holds(scope))) { Changes = scope => left.Changes(scope) + right.Changes(scope) };

    public static RowRule operator !(RowRule rule) => rule with { Holds = scope => rule.Holds(scope).Map(static held => !held) };
}

public sealed record ControlRows(Func<RowScope, IO<Seq<Row>>> Read) {
    public Func<RowScope, IO<Seq<HostEvent<Unit>>>> Signals { get; init; } = static _ => IO.pure(Seq<HostEvent<Unit>>());
    public bool Fill { get; init; }
    public Option<Func<RowScope, ValueBinding>> Bound { get; init; }

    public static ControlRows Fixed(Seq<Row> rows) => new(_ => IO.pure(rows)) { Fill = rows.Exists(static row => row.Shape.Fills) };

    public static ControlRows Stored<TState>(string owner, Func<RowScope, Preference<TState>> store, TState @default, Func<TState, RowValue<TState>, Seq<Row>> rows)
        where TState : notnull {
        ValueBinding Binding(RowScope scope) => ValueBinding.Of(owner, @default, store(scope));
        return new(scope =>
            from bound in IO.lift(() => new BindingGroup([Binding(scope)]))
            let read = scope.Read(bound).Bind(values => IO.lift(values.Recalled(owner, @default)))
            from value in read
            select rows(value, new RowValue<TState>([new RowTarget<TState>(
                read.Map(Some),
                next => scope.Preview(bound, ValueSet.Fields(owner, next)),
                (restore, next) => restore >> scope.Commit(bound, ValueSet.Fields(owner, next)).Map(static _ => unit)) { Shown = IO.pure(Some(value)) }]))) {
            Signals = scope => IO.pure(Seq(store(scope).Signal)),
            Bound = Some(Binding),
        };
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Listeners<T> {
    private readonly Atom<Lst<Func<T, IO<Unit>>>> _listeners = Atom(Lst<Func<T, IO<Unit>>>.Empty);

    public IO<Unit> Listen(Func<T, IO<Unit>> heard)
        => use(() => {
            _ = _listeners.Swap(current => current.Add(heard));
            return heard;
        }, held => _listeners.Swap(current => current.Remove(held))).Map(unit);

    public IO<Unit> Raise(T value)
        => IO.lift(() => toSeq(_listeners.Value).Map(heard => heard(value)).Strict())
            .Bind(static raised => Products.Each(raised)).Map(unit);
}

public sealed record RowScope {

    // --- [STATE]

    private RowScope(Option<RhinoDoc> document, CommitMode mode) => (Document, Moded) = (document, Atom(mode));

    public Option<RhinoDoc> Document { get; }
    public IO<RhinoDoc> DocumentIO => IO.lift(() => Conversions.Required(Document));

    public IO<bool> Holds(Option<RowRule> gate) => gate.Match(Some: rule => rule.Holds(this), None: static () => IO.pure(value: true));
    public Option<SettingsNode> Settings { get; private init; }
    public Option<HistoryBinding> History { get; private init; }
    public Option<Preference<HashSet<EntryKey>>> Locks { get; private init; }

    private Atom<CommitMode> Moded { get; }
    private Listeners<Seq<EntryKey>> Changes { get; } = new();
    private Ref<bool> Visible { get; init; } = Ref(value: true);
    private Listeners<bool> Visibilities { get; init; } = new();

    // --- [OPENING]

    public static IO<RowScope> Open(Option<RhinoDoc> document, CommitMode mode) => IO.lift(() => new RowScope(document, mode));

    internal RowScope Nested(SettingsNode settings, Option<HistoryBinding> history, Option<Preference<HashSet<EntryKey>>> locks)
        => Separated(Visible.Value) with { Settings = Some(settings), History = history, Locks = locks };

    internal RowScope Within(string name, int index) => this with { Settings = Settings.Map(node => node.Child(index is 0 ? name : string.Create(CultureInfo.InvariantCulture, $"{name}-{index}"))) };

    internal RowScope Separated(bool visible) => this with { Visible = Ref(visible), Visibilities = new Listeners<bool>() };

    public IO<CommitMode> Mode => Moded.ValueIO;

    // --- [VISIBILITY]

    internal IO<bool> Visibility => Visible.ValueIO;

    internal IO<Unit> Shown(bool visible) => Visible.Exchange(_ => visible).Bind(prior => unless(prior == visible, Visibilities.Raise(visible)).As());

    internal IO<Unit> OnVisibility(Func<bool, IO<Unit>> heard) => Visibilities.Listen(heard) >> Visibility.Bind(heard);

    // --- [CHANGES]

    public IO<Unit> Changed(Seq<EntryKey> keys) => Changes.Raise(keys);

    public IO<Unit> Listen(Func<Seq<EntryKey>, IO<Unit>> heard) => Changes.Listen(heard);

    internal HostEvent<T> Listened<T>(Func<RowScope, IO<T>> read, [CallerArgumentExpression(nameof(read))] string label = "")
        => new(label, (_, deliver) => Listen(_ => read(this).Bind(value => IO.lift(() => deliver(value)))));

    // --- [STORES]

    public IO<Seq<Preference<T>>> Objects<T>(Func<RhinoObject, Preference<T>> store) where T : notnull
        => Selected(
            static targets => IO.lift(() => Conversions.Rows(new ObjectPropertiesPageEventArgs(targets.Page).Objects)),
            static _ => IO.pure(Seq<RhinoObject>())).Map(found => found.Map(store).Strict());

    public IO<Seq<Preference<T>>> Viewport<T>(Func<RhinoDoc, ViewportTarget, Preference<T>> store) where T : notnull
        => from ports in Selected(
            static targets => IO.lift(() => Optional(new ObjectPropertiesPageEventArgs(targets.Page).Viewport).ToSeq()),
            static contents => Unselected<RhinoViewport>(contents))
           from document in DocumentIO
           select ports.Map(port => store(document, new ViewportTarget.Id(port.Id))).Strict();

    public IO<Seq<Preference<T>>> Contents<T>(Func<RenderContent, Preference<T>> store) where T : notnull
        => Selected(
            static _ => IO.pure(Seq<RenderContent>()),
            static contents => IO.lift(() => toSeq(contents.Section.GetSelection()).Strict())).Map(found => found.Map(store).Strict());

    private IO<Seq<T>> Selected<T>(Func<CommitMode.Targets, IO<Seq<T>>> targets, Func<CommitMode.Contents, IO<Seq<T>>> contents)
        => Mode.Bind(mode => mode.SwitchPartially(
            (Targets: targets, Contents: contents),
            @default: static (_, held) => Unselected<T>(held),
            targets: static (of, held) => of.Targets(held),
            contents: static (of, held) => of.Contents(held)));

    private static IO<Seq<T>> Unselected<T>(CommitMode mode) => IO.fail<Seq<T>>(Fault.Of(RhinoReason.Mismatched, mode.GetType()));

    // --- [LOCKS]

    public IO<HashSet<EntryKey>> Locked
        => Locks.Match(Some: static store => store.Read, None: static () => IO.pure(HashSet<EntryKey>()));

    public IO<Unit> Lock(Func<HashSet<EntryKey>, HashSet<EntryKey>> change)
        => from store in IO.lift(() => Conversions.Required(Locks))
           from held in store.Read
           let next = change(held)
           from written in store.Write(next)
           from changed in Changed(toSeq(held.SymmetricExcept(next)))
           select unit;

    // --- [COMMITS]

    public IO<ValueDiff> Commit(BindingGroup bound, ValueSet incoming)
        => from locks in Locked
           from mode in Mode
           from diff in mode.SwitchPartially(
               (Scope: this, Written: Written(bound, incoming, locks), Drafted: fun((ValueSet edits) => Drafted(bound, incoming, locks, edits))),
               @default: static (state, _) => state.Written,
               deferred: static (state, deferred) => state.Drafted(deferred.Edits),
               targets: static (state, targets) => Products.Captured<ObjectPropertiesPageEventArgs, ValueDiff>(targets.Page.ModifyPage, _ =>
                   from document in state.Scope.DocumentIO
                   from committed in Commits.Commit(document, targets.Page.EnglishPageTitle, new RedrawPolicy.AllViews(Deferred: true), state.Written)
                   select committed.Value),
               contents: static (state, contents) =>
                   from recorded in SectionModels.UndoRecord(contents.Section, contents.Section.Caption.Local, state.Written)
                   from selected in Products.Accepted(() => contents.Section.SetSelection(contents.Section.GetSelection()))
                   select recorded)
           from changed in Changed(toSeq(diff.Changes.Keys))
           select diff;

    internal IO<IO<Unit>> Preview(BindingGroup bound, ValueSet incoming)
        => Mode.Bind(mode => mode.Drafts
            ? IO.pure(unitIO)
            : from locks in Locked
              from before in bound.Capture
              from applied in bound.Apply(incoming, locks)
              select bound.Apply(before, []).Map(unit));

    public IO<ValueSet> Read(BindingGroup bound)
        => from captured in bound.Capture
           from edits in Edits
           select edits.Entries.IsEmpty ? captured : Owned(bound, edits).Over(captured, []);

    private IO<ValueDiff> Written(BindingGroup bound, ValueSet incoming, HashSet<EntryKey> locks)
        => History.Match(Some: history => (history with { Group = bound }).Commit(incoming, locks), None: () => bound.Apply(incoming, locks));

    private IO<ValueDiff> Drafted(BindingGroup bound, ValueSet incoming, HashSet<EntryKey> locks, ValueSet edits)
        => from before in bound.Capture
           from recalled in bound.Prepared(incoming, locks)
           let held = Owned(bound, edits)
           let shown = held.Over(before, [])
           let target = Owned(bound, incoming).Over(shown, locks)
           from drafted in writeIO(Moded, new CommitMode.Deferred(new ValueSet(
               edits.Entries.Except(held.Entries.Keys).Union(target.Entries.Filter((key, text) => before.Entries.Find(key) != Some(text))))))
           select shown.Diff(target);

    private IO<ValueSet> Edits
        => Mode.Map(static mode => mode.SwitchPartially(@default: static _ => ValueSet.Of([]), deferred: static deferred => deferred.Edits));

    private static ValueSet Owned(BindingGroup bound, ValueSet values) {
        HashSet<string> owners = toHashSet(bound.Keys().Map(static key => key.Owner));
        return new(values.Entries.Filter((key, _) => owners.Contains(key.Owner)));
    }

    // --- [PAGES]

    internal IO<bool> Pending => Edits.Map(static edits => !edits.Entries.IsEmpty);

    internal IO<Unit> Opened(BindingGroup bound)
        => from mode in Mode
           from opening in mode.SwitchPartially(
               bound,
               @default: static (_, held) => IO.pure(held),
               revertible: static (values, _) => values.Capture.Map<CommitMode>(static captured => new CommitMode.Revertible(captured)),
               deferred: static (_, _) => IO.pure<CommitMode>(new CommitMode.Deferred(ValueSet.Of([]))))
           from opened in writeIO(Moded, opening)
           select unit;

    internal IO<Unit> Apply(BindingGroup bound)
        => from mode in Mode
           from applied in mode.SwitchPartially(
               (Scope: this, Group: bound),
               @default: static (_, _) => IO.pure(Seq<EntryKey>()),
               deferred: static (state, deferred) => state.Scope.Written(state.Group, deferred.Edits, []).Map(_ => toSeq(deferred.Edits.Entries.Keys)))
           from settled in Settled(bound, applied)
           select unit;

    internal IO<Unit> Revert(BindingGroup bound)
        => from mode in Mode
           from reverted in mode.SwitchPartially(
               (Scope: this, Group: bound),
               @default: static (_, _) => IO.pure(Seq<EntryKey>()),
               revertible: static (state, revertible) => state.Scope.Written(state.Group, revertible.Opening, []).Map(static diff => toSeq(diff.Changes.Keys)),
               deferred: static (_, deferred) => IO.pure(toSeq(deferred.Edits.Entries.Keys)))
           from settled in Settled(bound, reverted)
           select unit;

    private IO<Unit> Settled(BindingGroup bound, Seq<EntryKey> keys) => Opened(bound) >> unless(keys.IsEmpty, Changed(keys)).As();
}
