using System.Collections.Generic;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.RhinoCommon.Document.Tables;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class Table<T> where T : ModelComponent {

    // --- [ROWS]

    public virtual IEqualityComparer<string> Names { get; } = Rows.Names<T>();

    protected abstract RhinoDocCommonTable<T> Host(RhinoDoc doc);

    protected internal virtual Seq<T> Live(RhinoDoc doc) => Conversions.Rows(Host(doc)).Filter(static row => !row.IsDeleted).Strict();

    protected virtual string Key(T row) => row.Name;

    public virtual IO<T> Find(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => Rows.Find(table, address));

    // --- [WRITES]

    protected abstract T Fresh();

    protected abstract T Copy(T live);

    protected abstract string FreeName(RhinoDoc doc);

    protected abstract int Insert(RhinoDoc doc, T row);

    protected abstract bool Write(RhinoDoc doc, T row, int index);

    protected virtual Option<Func<RhinoDoc, T, int>> Reference => None;

    protected virtual Option<Action<RhinoDoc, Seq<int>>> Sort => None;

    protected virtual bool Unchanged(T live, T staged) => Edits.Archived<T>(Copy)(live, staged);

    protected virtual Fin<Seq<string>> Arranged(Seq<string> keys) => keys;

    protected virtual Fin<Seq<Step<T>>> Placed(RhinoDoc doc, Option<T> live, string key)
        => Fault.Unless(ModelComponent.IsValidComponentName(key), RhinoReason.Unqualified, key)
            .Map(_ => Seq(Step.Set<T, string>(static row => row.Name, static (row, name) => row.Name = name, key)));

    // --- [REMOVALS]

    protected virtual Option<Func<RhinoDoc, T, bool>> Purge => None;

    protected virtual Func<T, bool> InUse(RhinoDoc doc) => static _ => false;

    protected virtual Option<Guid> Parent(T row) => None;

    protected virtual bool Delete(RhinoDoc doc, T row) => Host(doc).Delete(row);

    private Fin<Func<RhinoDoc, T, bool>> Removal(Prune prune)
        => prune.Map(delete: fun<RhinoDoc, T, bool>(Delete), purge: Purge.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(T)))));

    // --- [EDITS]

    public IO<T> Edit(RhinoDoc doc, ComponentRef<T> address, Seq<Step<T>> steps)
        => Find(doc, address).Bind(live => Edits.Changed(
                new Stage<T>(
                    Copy: held => IO.lift(() => Copy(held)),
                    Unchanged: Unchanged,
                    Commit: (held, staged) => Products.Accepted(() => Write(doc, staged, held.Index)).Map(_ => held)),
                live, steps))
            .Bracket().OnUiThread();

    public IO<T> Add(RhinoDoc doc, Option<string> key, Seq<Step<T>> steps) => Added(doc, key, steps, Insert);

    public IO<T> AddReference(RhinoDoc doc, Option<string> key, Seq<Step<T>> steps)
        => IO.lift(Reference.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Reference), typeof(T))))).Bind(insert => Added(doc, key, steps, insert));

    private IO<T> Added(RhinoDoc doc, Option<string> key, Seq<Step<T>> steps, Func<RhinoDoc, T, int> insert)
        => (from fresh in use(Fresh)
            from placed in IO.lift(() => Placed(doc, None, key.IfNone(() => FreeName(doc))))
            from staged in Edits.Apply(Stage.InPlace<T>(), fresh, placed + steps)
            from index in IO.lift(() => Conversions.Present(insert(doc, staged)).ToFin(Fault.Of(RhinoReason.Declined, staged.Name)))
            from added in Find(doc, new ComponentRef<T>.ByIndex(index))
            select added).Bracket().OnUiThread();

    public IO<ComponentIdentity> Remove(RhinoDoc doc, T row, Prune prune)
        => IO.lift(() => Fault.Unless(!InUse(doc)(row), RhinoReason.Taken, Key(row))).Bind(_ => Removed(doc, row, prune));

    private IO<ComponentIdentity> Removed(RhinoDoc doc, T row, Prune prune)
        => from removal in IO.lift(() => Removal(prune))
           from held in IO.lift(() => (Identity: ComponentIdentity.Of(row), Key: Key(row)))
           from gone in IO.lift(() => Fault.Unless(removal(doc, row), RhinoReason.Declined, held.Key))
           select held.Identity;

    // --- [PLANS]

    internal RowSpec<T> Copied(T source)
        => new(source.Name, [new Step<T>(
            staged =>
                from copy in use(() => Copy(source))
                from named in IO.lift(() => { copy.Name = staged.Name; })
                select copy,
            source.Name)]);

    public IO<Seq<RowPlan<T, RowSpec<T>>>> Plan(RhinoDoc doc, Seq<RowSpec<T>> specs, Option<Prune> prune)
        => IO.lift(() =>
            from removal in prune.Traverse(Removal).As()
            from unique in Conversions.Unique(specs, static spec => spec.Key, Names)
            from arranged in Arranged(unique.Map(static spec => spec.Key))
            let declared = unique.ToLookup(static spec => spec.Key, Names)
            let rows = Live(doc).Filter(static row => !row.IsReference).Strict()
            from matched in Rows.Plan(rows, arranged.Map(key => toSeq(declared[key]).Head.IfNone(() => new RowSpec<T>(key, []))).Strict(), Key, static spec => spec.Key, Names, prune)
            let removed = toHashMap(matched.Choose(static step => step is RowPlan<T, RowSpec<T>>.Remove remove ? Some((remove.Row.Id, step)) : None))
            let keys = rows.Map(Key)
            let order = prune.IsSome ? arranged : toSeq(arranged.Union(keys, Names))
            select (matched.Filter(step => step.Switch(
                (Table: this, Document: doc),
                create: static (_, _) => true,
                change: static (held, change) => !held.Table.Placed(held.Document, Some(change.Row), change.Spec.Key).Exists(placed => Edits.Held(change.Row, placed + change.Spec.Edits)),
                remove: static (_, _) => false,
                order: static (_, _) => false))
                + (removed.IsEmpty ? [] : Nested(rows).Choose(row => removed.Find(row.Id)))
                + Sort.Filter(_ => !order.SequenceEqual(keys, Names)).Map<RowPlan<T, RowSpec<T>>>(_ => new RowPlan<T, RowSpec<T>>.Order(order)).ToSeq()).Strict());

    private Seq<T> Nested(Seq<T> rows) {
        LanguageExt.HashSet<Guid> ids = toHashSet(rows.Map(static row => row.Id));
        ILookup<Option<Guid>, T> children = rows.ToLookup(row => Parent(row).Filter(ids.Contains));
        return toSeq(children[None].SelectMany(root => SuperEnumerable.TraverseDepthFirst(root, row => children[Some(row.Id)])).Reverse());
    }

    public IO<RowChanges> Apply(RhinoDoc doc, Seq<RowPlan<T, RowSpec<T>>> plan) => Steps(doc, plan).MapM(static step => step).Map(RowChanges.All).OnUiThread();

    public IO<Committed<RowChanges>> Reconcile(RhinoDoc doc, Seq<RowSpec<T>> specs, Option<Prune> prune, RedrawPolicy redraw)
        => Rows.Commit(doc, $"{nameof(Reconcile)} {ManifestTable.GetModelComponentTypeFromGenericType<T>()}", redraw, Plan(doc, specs, prune).Map(plan => Steps(doc, plan)));

    internal Seq<IO<RowChanges>> Steps(RhinoDoc doc, Seq<RowPlan<T, RowSpec<T>>> plan) {
        Lazy<Func<T, bool>> used = new(() => InUse(doc));
        return plan.Map(step => step.Switch(
            (Table: this, Document: doc, Used: used),
            create: static (held, create) => held.Table.Add(held.Document, Some(create.Spec.Key), create.Spec.Edits).Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] }),
            change: static (held, change) =>
                from placed in IO.lift(() => held.Table.Placed(held.Document, Some(change.Row), change.Spec.Key))
                from edited in held.Table.Edit(held.Document, new ComponentRef<T>.ById(change.Row.Id), placed + change.Spec.Edits)
                select new RowChanges { Changed = [ComponentIdentity.Of(edited)] },
            remove: static (held, remove) => IO.lift(() => held.Used.Value(remove.Row)).Bind(kept => kept
                ? IO.pure(new RowChanges())
                : held.Table.Removed(held.Document, remove.Row, remove.Prune).Map(static removed => new RowChanges { Removed = [removed] })),
            order: static (held, order) => held.Table.Sorted(held.Document, order.Keys).Map(static _ => new RowChanges()))).Strict();
    }

    private IO<Unit> Sorted(RhinoDoc doc, Seq<string> keys)
        => IO.lift(() => {
            Seq<T> rows = Live(doc);
            ILookup<string, T> owned = rows.Filter(static row => !row.IsReference).ToLookup(Key, Names);
            Sort.Iter(sort => sort(doc, toSeq(keys.Bind(key => toSeq(owned[key])).UnionBy(rows, static row => row.Id)).Map(static row => row.Index).Strict()));
        });
}

public abstract class CurrentTable<T> : Table<T> where T : ModelComponent {
    protected abstract int Current(RhinoDoc doc);

    protected abstract bool MakeCurrent(RhinoDoc doc, int index);

    public IO<T> FindCurrent(RhinoDoc doc) => IO.lift(() => Current(doc)).Bind(index => Find(doc, new ComponentRef<T>.ByIndex(index)));

    public IO<Unit> SetCurrent(RhinoDoc doc, ComponentRef<T> address) => Find(doc, address).Bind(row => SetCurrent(doc, row.Index));

    internal IO<Unit> SetCurrent(RhinoDoc doc, int index)
        => IO.lift(() => Current(doc) == index).Bind(held => unless(held, Products.Accepted(() => MakeCurrent(doc, index))).As());
}
