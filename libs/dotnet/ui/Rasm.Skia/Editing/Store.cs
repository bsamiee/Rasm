using System.Threading.Channels;
using Rasm.Traversals;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Skia.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Store {
    public static IO<Store<T>> Open<T>(StateSource<T> source, QuantityFormat format) where T : notnull => Store<T>.Opened(source, format);

    public static IO<Store<T>> Scoped<T>(StateSource<T> source, QuantityFormat format) where T : notnull
        => use(Store<T>.Opened(source, format), static store => store.Close());
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private readonly StateSource<T> _source;
    private readonly QuantityFormat _format;
    private readonly Atom<Held> _held;
    private IO<Unit>? _cancelFollowing;
    private readonly AsyncLocal<Atom<Seq<(Property<T> Property, Edit<T> Edit)>>?> _batch = new();
    private readonly Channel<object> _edits = StateSource.Gate();
    private readonly Lock _changeGate = new();
    private Option<(Option<Snapshot<T>> Latest, HashSet<Channel<Snapshot<T>>> Subscribers)> _changes =
        Some((Option<Snapshot<T>>.None, HashSet<Channel<Snapshot<T>>>()));

    private Store(StateSource<T> source, QuantityFormat format, Held held) => (_source, _format, _held) = (source, format, Atom(held));

    public IO<Snapshot<T>> Now => _held.ValueIO.Bind(Shown);

    public IO<Unit> Refresh() => StateSource.Serial(_edits, Followed);

    public Source<Snapshot<T>> Changed
        => new(SourceT.liftIO<IO, Channel<Snapshot<T>>>(use(Subscribed, Unsubscribed))
            .Bind(static channel => SourceT.lift<IO, Snapshot<T>>(channel)));

    // --- [LIFETIME]

    internal static IO<Store<T>> Opened(StateSource<T> source, QuantityFormat format)
        => from targets in Read(source)
           let store = new Store<T>(source, format, new Held(targets.Values, targets.Selection))
           from seeded in store.Now.Bind(store.Published)
           from following in source.Changed.ReduceIO(unit, (_, _) => store.Refresh().Map(static done => Reduced.Continue(done))).Fork()
           from registered in IO.lift(() => Volatile.Write(ref store._cancelFollowing, following.Cancel))
           select store;

    public IO<Unit> Flush() => StateSource.Serial(_edits,
        from held in _held.SwapIO(Ended)
        from flushed in (held.Writes.IterM(Written) >> when(!held.Writes.IsEmpty, Followed).As()).Uninterrupted
        select unit);

    public IO<Unit> Close()
        => (StopFollowing >> StateSource.Serial(_edits, CloseWrites)).Ensuring(IO.lift(Completed)).Uninterrupted;

    public void Dispose()
        => ignore((_source.SyncRelease && _edits.Reader.TryRead(out object? token)
            ? (StopFollowing >> CloseWrites).Ensuring(IO.lift(() => ignore(_edits.Writer.TryWrite(token))))
            : _held.SwapIO(static held => held with { Closed = true, Draft = None, Writes = [] }).Bind(_ => StopFollowing))
            .Ensuring(IO.lift(Completed)).RunSafe());

    private IO<Unit> StopFollowing
        => IO.lift(() => Interlocked.Exchange(ref _cancelFollowing, value: null) ?? unitIO).Flatten();

    private IO<Unit> CloseWrites
        => _held.SwapIO(held => held.Closed ? held with { Writes = [] } : Ended(held) with { Closed = true })
            .Bind(held => held.Writes.IterM(Written));

    private Channel<Snapshot<T>> Subscribed() {
        Channel<Snapshot<T>> channel = Channel.CreateBounded<Snapshot<T>>(new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropOldest });
        lock (_changeGate) {
            _ = _changes.Match(held => held.Latest.Iter(latest => ignore(channel.Writer.TryWrite(latest))), () => ignore(channel.Writer.TryComplete()));
            _changes = _changes.Map(held => (held.Latest, held.Subscribers.Add(channel)));
        }

        return channel;
    }

    private void Unsubscribed(Channel<Snapshot<T>> channel) {
        lock (_changeGate) _changes = _changes.Map(held => (held.Latest, held.Subscribers.Remove(channel)));
        _ = channel.Writer.TryComplete();
    }

    private IO<Unit> Published(Snapshot<T> snapshot)
        => IO.lift(() => {
            lock (_changeGate) {
                _changes.Iter(held => held.Subscribers.Iter(channel => ignore(channel.Writer.TryWrite(snapshot))));
                _changes = _changes.Map(held => (Some(snapshot), held.Subscribers));
            }
        });

    private void Completed() {
        lock (_changeGate) {
            _changes.Iter(static held => held.Subscribers.Iter(static channel => ignore(channel.Writer.TryComplete())));
            _changes = None;
        }
    }

    // --- [EDITS]

    public IO<Unit> Together(IO<Unit> edits)
        => IO.liftVAsync(env => CollectedAsync(edits, env)).Bind(Together);

    public IO<Unit> Together(Seq<(Property<T> Property, Edit<T> Edit)> edits)
        => edits.Last.Map(last =>
            from samePhase in IO.lift(Fault.Unless(edits.ForAll(row => row.Edit.Phase == last.Edit.Phase), SkiaReason.Order, last.Property.Key))
            from sameTargets in IO.lift(Fault.Unless(edits.ForAll(row => row.Edit.Selection == last.Edit.Selection), SkiaReason.Order, last.Property.Key))
            from edited in Edited(last.Property, new Edit<T>(last.Edit.Phase,
                value => edits.FoldM(value, static (held, row) => row.Edit.Change(held)).As()) {
                Border = edits.Exists(static row => row.Edit.Border.IsSome)
                    ? Some<Func<T, Fin<T>>>(value => edits.FoldM(value, static (held, row) => row.Edit.Border.IfNone(row.Edit.Change)(held)).As())
                    : None,
                Selection = last.Edit.Selection,
                Fields = edits.Fold(LanguageExt.HashSet<Key>.Empty, static (fields, row) => fields.Union(row.Edit.Fields).TryAdd(row.Property.Key)),
            })
            select unit).IfNone(unitIO);

    private async ValueTask<Seq<(Property<T> Property, Edit<T> Edit)>> CollectedAsync(IO<Unit> edits, EnvIO env) {
        Atom<Seq<(Property<T> Property, Edit<T> Edit)>>? outer = _batch.Value;
        Atom<Seq<(Property<T> Property, Edit<T> Edit)>> inner = Atom(Seq<(Property<T> Property, Edit<T> Edit)>());
        _batch.Value = inner;
        try {
            await edits.RunAsync(env).ConfigureAwait(false);
            return inner.Value;
        } finally {
            _batch.Value = outer;
        }
    }

    private IO<Unit> Edited(Property<T> property, Edit<T> edit)
        => IO.lift(() => Optional(_batch.Value)).Bind(batch => batch.Match(
            Some: collected => collected.SwapIO(rows => rows.Add((property, edit))).Map(static _ => unit),
            None: () => StateSource.Serial(_edits, Kept(property, edit))));

    private IO<Unit> Kept(Property<T> property, Edit<T> edit)
        => from scope in Observed(Some(edit.Phase))
           let fields = edit.Fields.TryAdd(property.Key)
           from held in _held.SwapIO(current => current.Closed ? current with { Writes = [] }
               : Apply(scope.Targets.Map(targets => current.Updated(targets.Values, targets.Selection)).IfNone(current), scope.Locked, fields, property, edit))
           from done in held.Closed
               ? unitIO
               : held.Writes.IsEmpty
                   ? Shown(held).Bind(Published)
                   : (held.Writes.IterM(Written) >> Followed).Uninterrupted
           select unit;

    private Held Apply(Held held, HashSet<Key> locked, HashSet<Key> fields, Property<T> property, Edit<T> edit)
        => (edit.Selection.IsSome && edit.Selection != held.Selection, fields.Exists(key => locked.Exists(key.Within))) switch {
            (true, _) => held.Rejected(fields, Fault.Of(SkiaReason.Order, property.Key)),
            (false, true) => held.Rejected(fields, Fault.Of(SkiaReason.Derived, property.Key)),
            (false, false) => Next(held, property, edit, fields),
        };

    private IO<(Option<(Seq<T> Values, Option<HashSet<Key>> Selection)> Targets, HashSet<Key> Locked)> Observed(Option<EditPhase> phase)
        => from open in _held.ValueIO.Map(static held => !held.Closed)
           from targets in open && phase.ForAll(static step => step == EditPhase.Begin || step == EditPhase.Commit)
               ? Read(_source).Map(Some)
               : IO.pure(Option<(Seq<T>, Option<HashSet<Key>>)>.None)
           from locked in open && phase.Exists(static step => step != EditPhase.Cancel) ? _source.Locked : IO.pure(LanguageExt.HashSet<Key>.Empty)
           select (targets, locked);

    private IO<Unit> Written((HashSet<Key> Fields, Option<HashSet<Key>> Selection, Commit<T> Commit) write)
        => _source.Keyed.Match(
            Some: boundary => boundary.Write(new KeyedCommit<T>(write.Commit.Name, (key, value) => write.Selection.ForAll(selected => selected.Contains(key))
                ? write.Commit.Change(value)
                : value)),
            None: () => _source.Write(write.Commit))
            .IfFail(error => _held.SwapIO(held => held.Rejected(write.Fields, error)).Map(static _ => unit));

    private static IO<(Seq<T> Values, Option<HashSet<Key>> Selection)> Read(StateSource<T> source)
        => source.Keyed.Match(
            Some: boundary => boundary.Read.Map(static targets => (
                targets.Map(static target => target.Value).Strict(),
                Some(toHashSet(targets.Map(static target => target.Identity))))),
            None: () => source.Read.Map(static values => (values.Strict(), Option<HashSet<Key>>.None)));

    private IO<Unit> Followed
        => Observed(None).Bind(scope => scope.Targets.Map(targets =>
            from held in _held.SwapIO(current => current.Closed ? current : current.Updated(targets.Values, targets.Selection))
            from published in held.Closed ? unitIO : Shown(held).Bind(Published)
            select unit).IfNone(unitIO));

    private IO<Snapshot<T>> Shown(Held held)
        => (held.Closed ? IO.pure(LanguageExt.HashSet<Key>.Empty) : _source.Locked).Map(locked => new Snapshot<T>(held.Draft.Map(static draft => draft.Shown).IfNone(held.Source),
            (property, edit) => Edited(property, edit with { Selection = held.Selection })) {
            Committed = held.Draft.Map(_ => held.Source),
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Property.Key),
            Locked = locked,
            Format = _format,
        });

    // --- [TRANSITIONS]

    private Held Ended(Held held) => held with { Draft = None, Writes = held.Draft.ToSeq().Bind(draft => Pending(held.Selection, draft)) };

    private Seq<(HashSet<Key> Fields, Option<HashSet<Key>> Selection, Commit<T> Commit)> Pending(Option<HashSet<Key>> selection, Draft draft)
        => draft.Steps.IsEmpty ? [] : [(draft.Fields, selection, Named(draft.Property, draft.Stepped.Head, draft.Accumulated))];

    private Commit<T> Named(Property<T> property, Option<T> first, Func<T, Fin<T>> change)
        => new(first.Map(next => property.Said(next, _format)).IfNone(property.Name), change);

    private Held Next(Held held, Property<T> property, Edit<T> edit, HashSet<Key> fields)
        => (edit.Phase == EditPhase.Cancel, held.Draft.Exists(draft => draft.Fields.Overlaps(fields))) switch {
            (true, true) => held with { Draft = None, Refused = fields.Fold(held.Refused, static (all, key) => all.Remove(key)), Writes = [] },
            (true, false) => held with { Refused = fields.Fold(held.Refused, static (all, key) => all.Remove(key)), Writes = [] },
            (false, true) when edit.Phase != EditPhase.Begin => Applied(held with { Writes = [] }, property, edit, fields),
            (false, _) => Applied(Ended(held), property, edit, fields),
        };

    private Held Applied(Held open, Property<T> property, Edit<T> edit, HashSet<Key> fields) {
        Draft draft = open.Draft.Map(held => held with { Fields = held.Fields.Union(fields) })
            .IfNone(() => new Draft(property, fields, open.Source, open.Source));
        Fin<Seq<T>> moved = draft.Stepped.TraverseM(edit.Change).As().Map(static targets => targets.Strict());
        Held settled = open with {
            Refused = moved.Match(
                Succ: _ => fields.Fold(open.Refused, static (all, key) => all.Remove(key)),
                Fail: error => fields.Fold(open.Refused, (all, key) => all.AddOrUpdate(key, error))),
        };
        return edit.Phase.Switch(
            (Store: this, Property: property, Edit: edit, Held: settled, Draft: draft, Moved: moved.ToOption()),
            begin: static state => state.Held with { Draft = state.Draft.Previewed(state.Edit, state.Moved) },
            preview: static state => state.Held with { Draft = state.Draft.Previewed(state.Edit, state.Moved) },
            step: static state => state.Held with {
                Draft = state.Moved.Map(targets => state.Draft with {
                    Steps = state.Draft.Steps.Add(state.Edit.Change),
                    Preview = None,
                    Shown = targets,
                    Stepped = targets,
                }).IfNone(state.Draft),
            },
            commit: static state => state.Moved.Match(
                Some: targets => state.Held with {
                    Draft = None,
                    Writes = targets == state.Held.Source ? state.Held.Writes : state.Held.Writes.Add((
                        state.Draft.Fields, state.Held.Selection, state.Store.Named(
                            state.Property, targets.Head, value => state.Draft.Accumulated(value).Bind(state.Edit.Change)))),
                },
                None: () => state.Held with { Draft = state.Draft }),
            cancel: static state => state.Held);
    }

    private sealed record Draft(Property<T> Property, HashSet<Key> Fields, Seq<T> Shown, Seq<T> Stepped) {
        internal Seq<Func<T, Fin<T>>> Steps { get; init; }
        internal Option<Func<T, Fin<T>>> Preview { get; init; }

        internal Fin<T> Accumulated(T value) => Steps.FoldM(value, static (held, change) => change(held)).As();

        internal Draft Previewed(Edit<T> edit, Option<Seq<T>> moved)
            => moved.Map(targets => this with { Preview = edit.Change, Shown = targets })
                .IfNone(() => edit.Border.Bind(border => Stepped.TraverseM(border).As().ToOption()
                    .Map(targets => this with { Preview = border, Shown = targets.Strict() })).IfNone(this));

        internal Fin<Draft> Rebased(Seq<T> targets)
            => from stepped in targets.TraverseM(Accumulated).As()
               from shown in Preview.Map(change => stepped.TraverseM(change).As()).IfNone(() => stepped)
               select this with { Stepped = stepped.Strict(), Shown = shown.Strict() };
    }

    private sealed record Held(Seq<T> Source, Option<HashSet<Key>> Selection) {
        internal bool Closed { get; init; }
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal Seq<(HashSet<Key> Fields, Option<HashSet<Key>> Selection, Commit<T> Commit)> Writes { get; init; }

        internal Held Rejected(HashSet<Key> fields, Error error)
            => this with { Refused = fields.Fold(Refused, (all, key) => all.AddOrUpdate(key, error)), Writes = [] };

        internal Held Updated(Seq<T> targets, Option<HashSet<Key>> selection) {
            Held current = this with { Source = targets, Selection = selection, Writes = [] };
            return Draft.Map(draft => (Selection == selection, targets == Source) switch {
                (false, _) => (current with { Draft = None }).Rejected(draft.Fields, Fault.Of(SkiaReason.Order, draft.Property.Key)),
                (true, false) => draft.Rebased(targets).Match(
                    Succ: shown => current with { Draft = shown },
                    Fail: error => (current with { Draft = None }).Rejected(draft.Fields, error)),
                (true, true) => current,
            }).IfNone(current);
        }
    }
}
