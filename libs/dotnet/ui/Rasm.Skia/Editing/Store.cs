using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Traversals;

namespace Rasm.Skia.Editing;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store<T> : IDisposable where T : notnull {

    // --- [STATE]

    private readonly StateSource<T> _source;
    private readonly QuantityFormat _format;
    private readonly SerialGate _edits = new(typeof(T));
    private readonly Broadcast<Snapshot<T>> _changes = new(replay: true);
    private readonly AsyncLocal<Atom<(bool Open, Seq<(Property<T> Property, Edit<T> Edit)> Rows)>?> _batch = new();
    private Held _held;
    private IO<Unit>? _cancelFollowing;

    private Store(StateSource<T> source, QuantityFormat format, SourceState held) => (_source, _format, _held) = (source, format, new Held(held));

    private IO<Held> Current => IO.lift(() => Volatile.Read(ref _held));

    public IO<Snapshot<T>> Now => Current.Bind(held => held.Closed ? IO.pure(Shown(held)) : _source.Locked.Map(locked => Shown(held with { Locked = locked })));

    public Source<Snapshot<T>> Changed => _changes.Source;

    public IO<Unit> Refresh() => IO.lift(() => _edits.IsEntered).Bind(entered => entered ? unitIO
        : _edits.Run(Current.Bind(held => held.Closed ? unitIO
            : from source in Read(_source)
              from locked in _source.Locked
              from posted in Posted(held.Updated(source).WithLocks(locked))
              select unit)));

    private IO<Unit> Posted(Held held)
        => IO.lift(() => Volatile.Write(ref _held, held)) >> _changes.Publish(Shown(held));

    private Snapshot<T> Shown(Held held)
        => new(held.Draft.Map(static draft => draft.Shown).IfNone(held.Source.Values),
            (property, edit) => Edited(property, edit with { Selection = held.Source.Selection })) {
            Committed = held.Draft.Map(_ => held.Source.Values),
            Selection = held.Source.Selection,
            Staging = held.Closed ? None : Some<Func<Property<T>, Edit<T>, StagedEdit>>((property, edit) => new Staged(this, held.Source, property, edit)),
            Refused = held.Refused,
            Held = held.Draft.Map(static draft => draft.Property.Key),
            Locked = held.Locked,
            Format = _format,
        };

    private static IO<SourceState> Read(StateSource<T> source)
        => source.Boundary.Read.Map(targets => new SourceState(
            targets.Map(static target => target.Value).Strict(), source.Keyed.Map(_ => toHashSet(targets.Map(static target => target.Identity)))));

    // --- [LIFETIME]

    internal static IO<Store<T>> Opened(StateSource<T> source, QuantityFormat format)
        => Read(source).Map(targets => new Store<T>(source, format, targets)).Transferring(
            store =>
                from seeded in store.Now.Bind(store._changes.Publish)
                from started in source.Changed.ReduceIO(unit, (_, _) => (store.Refresh()
                        | @catch(static error => !error.Is(Errors.Cancelled), static _ => unitIO)).Map(static done => Reduced.Continue(done)))
                    .Fork()
                    .Bind(following => IO.lift(() => Volatile.Write(ref store._cancelFollowing, following.Cancel)).Uninterrupted)
                select store,
            static store => store.Close());

    public IO<Unit> Flush() => _edits.Run(Drain(closing: false));

    public IO<Unit> Close() => IO.lift(() => _edits.IsEntered).Bind(entered => entered ? IO.lift(Dispose) : Closing);

    public void Dispose() => _ = Closing.RunSafeAsync().AsTask();

    private IO<Unit> Closing => IO.lift(() => Interlocked.Exchange(ref _cancelFollowing, value: null) ?? unitIO).Flatten()
        .Ensuring(_edits.Queued(Drain(closing: true))).Uninterrupted;

    private IO<Unit> Drain(bool closing) {
        static Held Closed(Held held) => held with { Closed = true, Draft = None, Locked = [] };

        IO<Unit> drain = Current.Bind(held => held.Closed ? unitIO
            : held.Draft.Exists(static draft => !draft.Steps.IsEmpty)
                ? (from live in Read(_source)
                   from locked in _source.Locked
                   from posted in Ended(held.Updated(live).WithLocks(locked))
                       .Bind(ended => Posted(closing ? Closed(ended.State) : ended.State)).Uninterrupted
                   select unit)
                  | @catch(_ => closing, error => Posted(Closed(held.Draft.Fold(held, (state, draft) => state.Rejected(draft.Fields, error)))))
                : closing || held.Draft.IsSome ? Posted(closing ? Closed(held) : held with { Draft = None }) : unitIO);
        return closing ? drain.Ensuring(IO.lift(_changes.Complete)) : drain;
    }

    // --- [EDITS]

    public IO<Unit> Together(IO<Unit> edits) => IO.liftVAsync(env => CollectedAsync(edits, env)).Bind(Together);

    public IO<Unit> Together(Seq<(Property<T> Property, Edit<T> Edit)> edits)
        => IO.lift(() => Combined(edits)).Bind(combined => combined.Match(Some: row => Edited(row.Property, row.Edit), None: () => unitIO));

    private async ValueTask<Seq<(Property<T> Property, Edit<T> Edit)>> CollectedAsync(IO<Unit> edits, EnvIO env) {
        Atom<(bool Open, Seq<(Property<T> Property, Edit<T> Edit)> Rows)>? outer = _batch.Value;
        Atom<(bool Open, Seq<(Property<T> Property, Edit<T> Edit)> Rows)> inner = Atom((Open: true, Rows: Seq<(Property<T> Property, Edit<T> Edit)>()));
        _batch.Value = inner;
        Seq<(Property<T> Property, Edit<T> Edit)> rows;
        try {
            await edits.RunAsync(env).ConfigureAwait(false);
        } finally {
            rows = inner.Swap(static held => (false, held.Rows)).Rows;
            _batch.Value = outer;
        }

        return rows;
    }

    private IO<Unit> Edited(Property<T> property, Edit<T> edit) {
        HashSet<Key> fields = edit.Fields.TryAdd(property.Key);
        IO<Unit> Apply(Held held) {
            bool cancel = edit.Phase == EditPhase.Cancel;
            bool reads = edit.Phase == EditPhase.Begin || edit.Phase == EditPhase.Commit
                || (!cancel && held.Draft.Exists(draft => !draft.Steps.IsEmpty && !Intersects(fields, draft.Fields)));
            IO<Held> observed = from source in reads ? Read(_source) : IO.pure(held.Source)
                                from locked in cancel ? IO.pure(held.Locked) : _source.Locked
                                select held.Updated(source).WithLocks(locked);
            return held.Closed ? unitIO : observed.Bind(state => Applied(state, property, edit, fields).Bind(Posted).Uninterrupted);
        }

        return IO.lift(() => _batch.Value).Bind(batch => batch is null
            ? _edits.Run(Current.Bind(Apply))
            : batch.SwapIO(held => held.Open ? (true, held.Rows.Add((property, edit))) : held)
                .Bind(held => IO.lift(Fault.Unless(held.Open, SkiaReason.Order, property.Key))));
    }

    private IO<Held> Applied(Held held, Property<T> property, Edit<T> edit, HashSet<Key> fields) {
        Option<Draft> overlap = held.Draft.Filter(draft => Intersects(fields, draft.Fields));
        HashSet<Key> affected = overlap.Fold(fields, static (keys, draft) => keys.Union(draft.Fields));
        bool committing = edit.Phase == EditPhase.Commit;

        IO<Held> Advance(Held state) {
            Draft draft = state.Draft.Map(current => current with { Fields = current.Fields.Union(fields) })
                .IfNone(() => new Draft(property, fields, state.Source.Values, state.Source.Values));
            Fin<Seq<T>> moved = Moved(draft.Stepped, edit.Change);
            Held marked = moved.Match(Succ: _ => state.Cleared(fields), Fail: error => state.Rejected(fields, error));
            Option<Seq<T>> targets = moved.ToOption();

            return committing
                ? targets.Match(
                    Some: candidate => Saved(state.Cleared(draft.Fields) with { Draft = None }, property, candidate, value => draft.Accumulated(value).Bind(edit.Change))
                        | @catch(static error => !error.Is(Errors.Cancelled), error => IO.pure(state.Rejected(draft.Fields, error))),
                    None: () => IO.pure(marked))
                : IO.pure(marked with {
                    Draft = edit.Phase == EditPhase.Step
                        ? targets.Map(rows => draft with {
                            Steps = edit.Replaces ? [edit.Change] : draft.Steps.Add(edit.Change),
                            Preview = None,
                            Shown = rows,
                            Stepped = rows,
                        }) || state.Draft
                        : Some(draft.Previewed(edit, targets)),
                });
        }

        IO<Held> Continue((Held State, bool Applied) prior)
            => !prior.Applied ? IO.pure(prior.State)
                : ReferenceEquals(held.Source, prior.State.Source) ? Advance(prior.State)
                : Posted(prior.State).Bind(_ =>
                    Fault.Unless(held.Source.Selection == prior.State.Source.Selection, SkiaReason.Order, property.Key)
                        .Bind(_ => Unlocked(fields, prior.State.Locked, property.Key))
                        .Match(Succ: _ => Advance(prior.State), Fail: error => IO.pure(prior.State.Rejected(fields, error))));

        return Fault.Unless(edit.Selection.IsNone || edit.Selection == held.Source.Selection, SkiaReason.Order, property.Key)
            .Bind(_ => edit.Phase == EditPhase.Cancel ? unit : Unlocked(committing ? affected : fields, held.Locked, property.Key)).Match(
                Succ: _ => edit.Phase == EditPhase.Cancel
                    ? IO.pure(held.Cleared(affected) with { Draft = overlap.IsSome ? None : held.Draft })
                    : overlap.IsSome && edit.Phase != EditPhase.Begin ? Advance(held)
                        : Ended(held).Bind(Continue),
                Fail: error => IO.pure(held.Rejected(fields, error)));
    }

    private IO<(Held State, bool Applied)> Ended(Held held)
        => held.Draft.Match(
            Some: draft => draft.Steps.IsEmpty ? IO.pure((State: held with { Draft = None }, Applied: true))
                : (from writable in IO.lift(Unlocked(draft.Fields, held.Locked, draft.Property.Key))
                   from written in Saved(held.Cleared(draft.Fields) with { Draft = None }, draft.Property, draft.Stepped, draft.Accumulated)
                   select (State: written, Applied: true))
                  | @catch(static error => !error.Is(Errors.Cancelled), error => IO.pure((State: held.Rejected(draft.Fields, error), Applied: false))),
            None: () => IO.pure((State: held, Applied: true)));

    private IO<Held> Saved(Held settled, Property<T> property, Seq<T> candidate, Func<T, Fin<T>> change, bool exact = false)
        => candidate == settled.Source.Values ? IO.pure(settled) :
            from name in IO.lift(() => candidate.Head.Map(next => property.Said(next, _format)).IfNone(property.Name))
            from written in _source.Apply(new Commit<T>(name, change), settled.Source.Selection, exact)
            from refreshed in Read(_source) | @catch(static _ => true, _ => IO.pure(settled.Source with { Values = candidate }))
            from locked in _source.Locked | @catch(static _ => true, _ => IO.pure(settled.Locked))
            select settled.Updated(refreshed, written: true).WithLocks(locked);

    // --- [PREPARATION]

    public IO<(T Candidate, IO<Unit> Publish)> Prepare(Seq<StagedEdit> edits)
        => Prepared(source => edits.TraverseM(edit =>
            edit is Staged held && ReferenceEquals(held.Owner, this) && ReferenceEquals(held.Source, source)
                ? Fin.Succ((held.Property, held.Edit))
                : Fault.Of(SkiaReason.Order, edit.Field)).As().Bind(Combined));

    public IO<(T Candidate, IO<Unit> Publish)> Prepare(Seq<(Property<T> Property, Edit<T> Edit)> edits) => Prepared(_ => Combined(edits));

    private IO<(T Candidate, IO<Unit> Publish)> Prepared(Func<SourceState, Fin<Option<(Property<T> Property, Edit<T> Edit)>>> edits)
        => _edits.Run(
            from baseline in Current
            from open in IO.lift(Fault.Unless(!baseline.Closed, SkiaReason.Order, typeof(T)))
            from source in Read(_source)
            from locked in _source.Locked
            let held = baseline.Updated(source).WithLocks(locked)
            from combined in IO.lift(edits(held.Source))
            from plan in IO.lift(Plan(baseline, held, combined))
            select plan);

    private Fin<(T Candidate, IO<Unit> Publish)> Plan(Held baseline, Held held, Option<(Property<T> Property, Edit<T> Edit)> combined) {
        HashSet<Key> fields = combined.Map(static row => row.Edit.Fields.TryAdd(row.Property.Key)).IfNone([]);
        Option<Draft> draft = held.Draft.Filter(prior => combined.IsSome ? Intersects(fields, prior.Fields) : !prior.Steps.IsEmpty);
        Option<Property<T>> property = combined.Map(static row => row.Property) || draft.Map(static prior => prior.Property);
        object subject = property.Map<object>(static row => row.Key).IfNone(typeof(T));
        HashSet<Key> changed = draft.Fold(fields, static (keys, prior) => keys.Union(prior.Fields));
        Held accepted = held.Cleared(changed) with { Draft = draft.IsSome ? None : held.Draft };

        IO<Unit> Published(T original, T candidate)
            => _edits.Run(
                from current in Current
                from unchanged in IO.lift(Fault.Unless(ReferenceEquals(current, baseline), SkiaReason.Order, subject))
                from source in Read(_source)
                from locked in _source.Locked
                from valid in IO.lift(Unlocked(changed, locked, subject).Bind(_ => Fault.Unless(source == accepted.Source, SkiaReason.Order, subject)))
                let next = accepted.WithLocks(locked)
                from settled in (property.Match(
                        Some: row => Saved(next, row, [candidate], value => StateSource.Replaced(subject, value, original, candidate), exact: true),
                        None: () => IO.pure(next))
                    | @catch(static error => !error.Is(Errors.Cancelled), error => Posted(baseline.Rejected(changed, error).WithLocks(locked)) >> IO.fail<Held>(error)))
                    .Bind(Posted).Uninterrupted
                select unit);

        return from ordered in Fault.Unless(combined.ForAll(row => row.Edit.Phase == EditPhase.Commit
                       && (row.Edit.Selection.IsNone || row.Edit.Selection == held.Source.Selection))
                   && (draft.IsSome || held.Draft.ForAll(static prior => prior.Steps.IsEmpty)), SkiaReason.Order, subject)
               from writable in Unlocked(changed, held.Locked, subject)
               from original in held.Source.Values switch {
                   [var only] => Fin.Succ(only),
                   [] => Fault.Of(SkiaReason.Missing, typeof(T)),
                   var many => Fault.Of(SkiaReason.Unfit, many),
               }
               let stepped = draft.Bind(static prior => prior.Stepped.Head).IfNone(original)
               from candidate in combined.Map(row => row.Edit.Change(stepped)).IfNone(() => stepped)
               select (candidate, Published(original, candidate));
    }

    private static Fin<Option<(Property<T> Property, Edit<T> Edit)>> Combined(Seq<(Property<T> Property, Edit<T> Edit)> edits)
        => edits switch {
            [] => Option<(Property<T>, Edit<T>)>.None,
            [var only] => Some(only),
            [.., var last] =>
                from shared in Fault.Unless(edits.ForAll(row => row.Edit.Phase == last.Edit.Phase && row.Edit.Selection == last.Edit.Selection), SkiaReason.Order,
                    last.Property.Key)
                select Some((last.Property, new Edit<T>(last.Edit.Phase,
                    value => edits.FoldM(value, static (held, row) => row.Edit.Change(held)).As()) {
                    Border = edits.Exists(static row => row.Edit.Border.IsSome)
                        ? Some<Func<T, Fin<T>>>(value => edits.FoldM(value, static (held, row) => row.Edit.Border.IfNone(row.Edit.Change)(held)).As())
                        : None,
                    Selection = last.Edit.Selection,
                    Fields = edits.Fold(LanguageExt.HashSet<Key>.Empty, static (fields, row) => fields.Union(row.Edit.Fields).TryAdd(row.Property.Key)),
                })),
        };

    private static bool Intersects(HashSet<Key> fields, HashSet<Key> other)
        => fields.Exists(field => other.Exists(key => field.Within(key) || key.Within(field)));

    private static Fin<Unit> Unlocked(HashSet<Key> fields, HashSet<Key> locked, object subject)
        => Fault.Unless(!Intersects(fields, locked), SkiaReason.Derived, subject);

    private static Fin<Seq<T>> Moved(Seq<T> targets, Func<T, Fin<T>> apply) => targets.TraverseM(apply).As().Map(static rows => rows.Strict());

    // --- [MODELS]

    private sealed record SourceState(Seq<T> Values, Option<HashSet<Key>> Selection);

    private sealed class Staged(Store<T> owner, SourceState source, Property<T> property, Edit<T> edit) : StagedEdit(property.Key, edit.Phase) {
        internal Store<T> Owner { get; } = owner;
        internal SourceState Source { get; } = source;
        internal Property<T> Property { get; } = property;
        internal Edit<T> Edit { get; } = edit;
    }

    private sealed record Draft(Property<T> Property, HashSet<Key> Fields, Seq<T> Shown, Seq<T> Stepped) {
        internal Seq<Func<T, Fin<T>>> Steps { get; init; }
        internal Option<Func<T, Fin<T>>> Preview { get; init; }

        internal Fin<T> Accumulated(T value) => Steps.FoldM(value, static (held, change) => change(held)).As();

        internal Draft Previewed(Edit<T> edit, Option<Seq<T>> moved)
            => moved.Map(targets => this with { Preview = edit.Change, Shown = targets })
                .IfNone(() => edit.Border.Bind(border => Moved(Stepped, border).ToOption()
                    .Map(targets => this with { Preview = border, Shown = targets })).IfNone(this));

        internal Fin<(Draft State, Option<Error> Refusal)> Rebased(Seq<T> targets)
            => Moved(targets, Accumulated).Map(stepped => Preview.Map(change => Moved(stepped, change)).IfNone(() => stepped)
                .Match(Succ: shown => (this with { Stepped = stepped, Shown = shown }, Option<Error>.None),
                    Fail: error => (this with { Stepped = stepped, Shown = stepped, Preview = None }, Some(error))));
    }

    private sealed record Held(SourceState Source) {
        internal bool Closed { get; init; }
        internal Option<Draft> Draft { get; init; }
        internal HashMap<Key, Error> Refused { get; init; }
        internal HashSet<Key> Locked { get; init; }

        internal Held Cleared(HashSet<Key> fields) => this with { Refused = Refused.RemoveRange(fields) };

        internal Held WithLocks(HashSet<Key> locked) => Locked == locked ? this : this with { Locked = locked };

        internal Held Rejected(HashSet<Key> fields, Error error)
            => this with { Refused = fields.Fold(Refused, (all, key) => all.AddOrUpdate(key, error)) };

        internal Held Updated(SourceState source, bool written = false)
            => Source == source ? written ? this with { Source = source } : this
                : Source.Selection != source.Selection ? this with { Source = source, Draft = None, Refused = [] }
                : Draft.Match(
                    Some: draft => draft.Rebased(source.Values).Match(
                        Succ: next => next.Refusal.Fold(this with { Source = source, Draft = next.State }, (held, error) => held.Rejected(draft.Fields, error)),
                        Fail: error => (this with { Source = source, Draft = None }).Rejected(draft.Fields, error)),
                    None: () => this with { Source = source });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Store {
    public static IO<Store<T>> Open<T>(StateSource<T> source, QuantityFormat format) where T : notnull => Store<T>.Opened(source, format);

    public static IO<Store<T>> Scoped<T>(StateSource<T> source, QuantityFormat format) where T : notnull
        => use(Store<T>.Opened(source, format));
}
