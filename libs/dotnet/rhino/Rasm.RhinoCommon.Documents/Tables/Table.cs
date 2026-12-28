using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class Table<T> where T : ModelComponent {
    public virtual IEqualityComparer<string> Names { get; } = ComponentRef.Names<T>();

    // --- [ROWS]

    protected abstract RhinoDocCommonTable<T> Host(RhinoDoc doc);

    protected internal virtual Seq<T> Live(RhinoDoc doc) => Conversions.Rows(Host(doc)).Filter(static row => !row.IsDeleted).Strict();

    public IO<Seq<T>> Rows(RhinoDoc doc) => IO.lift(() => Live(doc)).OnMainThread;

    protected virtual string Key(T row) => row.Name;

    public virtual IO<Option<T>> TryFind(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => address.TryFind(table)).OnMainThread;

    public virtual IO<T> Find(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => address.Find(table)).OnMainThread;

    // --- [WRITES]

    protected abstract T Fresh();

    protected abstract T Copy(T live);

    protected abstract string FreeName(RhinoDoc doc);

    protected abstract int Insert(RhinoDoc doc, T row);

    protected abstract bool Write(RhinoDoc doc, T row, int index);

    protected virtual Option<Func<RhinoDoc, T, int>> Reference => None;

    protected virtual Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort => None;

    protected virtual Option<Func<RhinoDoc, int, bool>> Restore => None;

    protected virtual bool Unchanged(T live, T staged) => ComponentContent.Same(live, staged);

    protected virtual Fin<Seq<RowSpec<T>>> Arranged(Seq<RowSpec<T>> rows)
        => Calls.Each(rows, static (row, index) => Fault.Unless(ModelComponent.IsValidComponentName(row.Key), RhinoReason.Unqualified, row.Key, index).Map(_ => row));

    protected virtual Fin<Seq<Step<T>>> Placed(RhinoDoc doc, Option<T> live, string key)
        => Fault.Unless(ModelComponent.IsValidComponentName(key), RhinoReason.Unqualified, key)
            .Map(_ => Seq(Step.Set<T, string>(static row => row.Name, static (row, name) => row.Name = name, key)));

    public IO<T> Put(RhinoDoc doc, Option<ComponentRef<T>> address, Seq<Step<T>> edits, bool reference = false)
        => IO.lift(() => reference ? Reference.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Reference), typeof(T)))) : Fin.Succ<Func<RhinoDoc, T, int>>(Insert))
            .Bind(insert => address.Match(
                Some: held => held.Put(
                    Find(doc, held),
                    TryFind(doc, held),
                    row => Edited(doc, row, edits).Bind(changed => changed ? Find(doc, new ComponentRef<T>.ById(row.Id)) : IO.pure(row)),
                    name => Added(doc, insert, Some(name), edits)),
                None: () => Added(doc, insert, None, edits))).Bracket().OnMainThread;

    private IO<bool> Edited(RhinoDoc doc, T live, Seq<Step<T>> edits)
        => Scopes.Retained(live, new EditStage<T>(
            Copy: row => IO.lift(() => Copy(row)),
            Unchanged: Unchanged,
            Commit: (row, staged) => {
                (Guid id, int index) = (row.Id, row.Index);
                IO<Unit> Written(T next) => IO.lift(() => Fault.Unless(Write(doc, next, index), RhinoReason.Declined, id));
                return EditTransaction.Recorded(Scopes.Acquired(IO.lift(() => Copy(row))), Written(staged), (prior, _) => Written(prior)).Map(_ => staged);
            })
            .Apply(live, edits)).Map(result => !ReferenceEquals(live, result)).Bracket();

    private IO<T> Added(RhinoDoc doc, Func<RhinoDoc, T, int> insert, Option<string> key, Seq<Step<T>> edits)
        => (from placed in IO.lift(() => Placed(doc, None, key.IfNone(() => FreeName(doc))))
            from fresh in use(Fresh)
            from staged in Scopes.Retained(fresh, EditStage.InPlace<T>().Apply(fresh, placed + edits))
            from added in Inserted(doc, IO.lift(() => Conversions.Present(insert(doc, staged)).ToFin(Fault.Of(RhinoReason.Declined, staged.Name))))
            select added).Bracket();

    protected IO<T> Inserted(RhinoDoc doc, IO<int> insert)
        => EditTransaction.Created(insert, index => Dropped(doc, index)).Bind(index => Find(doc, new ComponentRef<T>.ByIndex(index)));

    private IO<Unit> Dropped(RhinoDoc doc, int index)
        => Find(doc, new ComponentRef<T>.ByIndex(index)).Bind(row => IO.lift(() => Fault.Unless(Delete(doc, row), RhinoReason.Declined, index)));

    // --- [REMOVALS]

    protected virtual Option<Func<RhinoDoc, T, bool>> Purge => None;

    protected virtual Option<Func<RhinoDoc, int>> Unused => None;

    protected virtual Func<T, bool> InUse(RhinoDoc doc) => static _ => false;

    protected virtual Option<Guid> Parent(T row) => None;

    protected virtual bool Delete(RhinoDoc doc, T row) => Host(doc).Delete(row);

    public IO<ComponentIdentity> Remove(RhinoDoc doc, ComponentRef<T> address, Prune prune)
        => (from row in Find(doc, address)
            from free in IO.lift(() => Fault.Unless(!InUse(doc)(row), RhinoReason.Taken, Key(row)))
            from removed in Removed(doc, row, prune)
            select removed).OnMainThread;

    public IO<int> PurgeUnused(RhinoDoc doc) => IO.lift(() => Unused.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(PurgeUnused), typeof(T)))).Map(purge => purge(doc))).OnMainThread;

    private Fin<Func<RhinoDoc, T, bool>> Removal(Prune prune) => prune.Map(delete: Fin.Succ(Delete), purge: Purge.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(T)))));

    private IO<ComponentIdentity> Removed(RhinoDoc doc, T row, Prune prune)
        => from remove in IO.lift(() => Removal(prune))
           let identity = ComponentIdentity.Of(row)
           let key = Key(row)
           let index = row.Index
           from gone in EditTransaction.Recorded(
               Scopes.Acquired(IO.lift(() => Copy(row))), IO.lift(() => Fault.Unless(remove(doc, row), RhinoReason.Declined, key)),
               (prior, _) => IO.lift(() => Fault.Unless(Restore.Exists(restore => restore(doc, index)) || Insert(doc, prior) >= 0, RhinoReason.Declined, key)))
           select identity;

    protected virtual IO<T> Deleted(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => address.Find(table, deleted: true));

    public IO<T> Undelete(RhinoDoc doc, ComponentRef<T> address)
        => Commits.Commit(doc, nameof(Undelete),
            from restore in IO.lift(() => Restore.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Undelete), typeof(T)))))
            from row in Deleted(doc, address)
            let index = row.Index
            from restored in EditTransaction.Created(Calls.Accepted(() => restore(doc, index)), _ => Dropped(doc, index))
            from live in Find(doc, new ComponentRef<T>.ByIndex(index))
            select live, new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    // --- [ORDER]

    public IO<Unit> Reorder(RhinoDoc doc, Seq<ComponentRef<T>> order)
        => Commits.Commit(doc, nameof(Reorder),
            from rows in order.MapM(address => Find(doc, address))
            from unique in IO.lift(() => Conversions.Unique(rows, static row => row.Id))
            from sorted in Sorted(doc, unique)
            select sorted, new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    private IO<Unit> Sorted(RhinoDoc doc, Seq<T> first)
        => from sort in IO.lift(() => Sort.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Sort), typeof(T)))))
           from rows in IO.lift(() => Live(doc))
           let wanted = toSeq(first.UnionBy(rows, static row => row.Id)).Map(static row => row.Index).Strict()
           from sorted in Resorted(doc, IO.lift(() => sort(doc, wanted)))
           select sorted;

    protected IO<Unit> Resorted(RhinoDoc doc, IO<Unit> sort)
        => from held in IO.lift(() => Live(doc).Map(static row => row.Index).Strict())
           from sorted in EditTransaction.Recorded(sort, _ => IO.lift(() => Sort.Traverse(restore => restore(doc, held)).As().Map(static _ => unit)))
           select sorted;

    // --- [PLANS]

    internal RowSpec<T> Copied(T source)
        => new(source.Name, [new Step<T>(staged => Scopes.Transfer(() => Copy(source), copy => IO.lift(() => {
            copy.Name = staged.Name;
            return copy;
        })), source.Name)]);

    public IO<Seq<RowPlan<T, RowSpec<T>>>> Plan(RhinoDoc doc, Seq<RowSpec<T>> rows, Option<Prune> prune = default)
        => IO.lift(() =>
            from removal in prune.Traverse(Removal).As()
            from arranged in Conversions.Unique(rows, static spec => spec.Key, Names).Bind(Arranged)
            let live = Live(doc).Filter(static row => !row.IsReference).Strict()
            let matched = RowPlan.Matched(live, arranged, Key, static spec => spec.Key, Names, prune)
            let writes = matched.Filter(step => step switch {
                RowPlan<T, RowSpec<T>>.Create => true,
                RowPlan<T, RowSpec<T>>.Change change => !Placed(doc, Some(change.Row), change.Spec.Key).Exists(placed => EditStage.Held(change.Row, placed + change.Spec.Edits)),
                RowPlan<T, RowSpec<T>>.Remove or RowPlan<T, RowSpec<T>>.Order => false,
            })
            let removed = toHashMap(matched.Choose(static step => step is RowPlan<T, RowSpec<T>>.Remove remove ? Some((remove.Row.Id, step)) : None))
            let ordered = Sort.Bind(_ => {
                Seq<string> keys = live.Map(Key).Strict();
                Seq<string> wanted = arranged.Map(static spec => spec.Key);
                Seq<string> order = prune.IsSome ? wanted : toSeq(wanted.Union(keys, Names)).Strict();
                return Conversions.Present<RowPlan<T, RowSpec<T>>>(!order.SequenceEqual(keys, Names), new RowPlan<T, RowSpec<T>>.Order(order));
            })
            select (writes + (removed.IsEmpty ? [] : Nested(live).Choose(row => removed.Find(row.Id)))
                + ordered.ToSeq()).Strict()).OnMainThread;

    public IO<RowChanges> Apply(RhinoDoc doc, Seq<RowPlan<T, RowSpec<T>>> plan, bool failInUse = false)
        => plan.IsEmpty
            ? IO.pure(new RowChanges()).OnMainThread
            : Commits.Commit(doc, nameof(Apply), plan.MapM(step => Applied(doc, failInUse, step)).Map(RowChanges.All).Bracket(), new Redraw.Silent())
                .Map(static committed => committed.Value)
                .OnMainThread;

    private IO<RowChanges> Applied(RhinoDoc doc, bool failInUse, RowPlan<T, RowSpec<T>> step)
        => step switch {
            RowPlan<T, RowSpec<T>>.Create create => Added(doc, Insert, Some(create.Spec.Key), create.Spec.Edits)
                .Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] }),
            RowPlan<T, RowSpec<T>>.Change change =>
                from live in Find(doc, new ComponentRef<T>.ById(change.Row.Id))
                from placed in IO.lift(() => Placed(doc, Some(live), change.Spec.Key))
                from edited in Edited(doc, live, placed + change.Spec.Edits)
                select edited ? new RowChanges { Changed = [ComponentIdentity.Of(live)] } : new RowChanges(),
            RowPlan<T, RowSpec<T>>.Remove remove => Find(doc, new ComponentRef<T>.ById(remove.Row.Id))
                .Bind(row => IO.lift(() => InUse(doc)(row)).Bind(used => (used, failInUse) switch {
                    (true, true) => IO.fail<RowChanges>(Fault.Of(RhinoReason.Taken, Key(row))),
                    (true, false) => IO.pure(new RowChanges()),
                    (false, _) => Removed(doc, row, remove.Prune).Map(static identity => new RowChanges { Removed = [identity] }),
                })),
            RowPlan<T, RowSpec<T>>.Order order =>
                IO.lift(() => Live(doc).Filter(static row => !row.IsReference).ToLookup(Key, Names))
                    .Bind(owned => Sorted(doc, order.Keys.Bind(key => toSeq(owned[key])))).Map(static _ => new RowChanges()),
        };

    public IO<RowChanges> Reconcile(RhinoDoc doc, Seq<RowSpec<T>> rows, Option<Prune> prune = default, bool failInUse = false)
        => Plan(doc, rows, prune).Bind(plan => Apply(doc, plan, failInUse));

    private Seq<T> Nested(Seq<T> rows) {
        FrozenSet<Guid> ids = rows.Map(static row => row.Id).ToFrozenSet();
        ILookup<Option<Guid>, T> children = rows.ToLookup(row => Parent(row).Filter(ids.Contains));
        return toSeq(children[None].SelectMany(root => SuperEnumerable.TraverseDepthFirst(root, row => children[Some(row.Id)])).Reverse());
    }
}

public abstract class CurrentTable<T> : Table<T> where T : ModelComponent {
    protected abstract int CurrentIndex(RhinoDoc doc);

    protected abstract bool Activate(RhinoDoc doc, int index);

    public IO<T> Current(RhinoDoc doc) => IO.lift(() => CurrentIndex(doc)).Bind(index => Find(doc, new ComponentRef<T>.ByIndex(index))).OnMainThread;

    public IO<Unit> MakeCurrent(RhinoDoc doc, ComponentRef<T> address)
        => (from row in Find(doc, address)
            from prior in IO.lift(() => CurrentIndex(doc))
            from current in unless(prior == row.Index, EditTransaction.Recorded(Activated(doc, row.Index), _ => Activated(doc, prior))).As()
            select current).OnMainThread;

    private IO<Unit> Activated(RhinoDoc doc, int index) => IO.lift(() => Fault.Unless(Activate(doc, index), RhinoReason.Declined, index));
}
