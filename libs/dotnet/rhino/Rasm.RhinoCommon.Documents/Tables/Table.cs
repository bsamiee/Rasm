using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class Table<T> where T : ModelComponent {

    // --- [ROWS]

    public virtual IEqualityComparer<string> Names => ComponentRef<T>.Names;

    protected abstract RhinoDocCommonTable<T> Host(RhinoDoc doc);

    protected internal virtual Seq<T> Live(RhinoDoc doc) => Conversions.Rows(Host(doc)).Filter(static row => !row.IsDeleted).Strict();

    protected virtual string Key(T row) => row.Name;

    public virtual IO<T> Find(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => address.Find(table)).OnMainThread;

    // --- [WRITES]

    protected abstract T Fresh();

    protected abstract T Copy(T live);

    protected abstract string FreeName(RhinoDoc doc);

    protected abstract int Insert(RhinoDoc doc, T row);

    protected abstract bool Write(RhinoDoc doc, T row, int index);

    protected virtual Option<Func<RhinoDoc, T, int>> Reference => None;

    protected virtual Option<Action<RhinoDoc, Seq<int>>> Sort => None;

    protected virtual bool Unchanged(T live, T staged) => EditStage.Archived<T>(Copy)(live, staged);

    protected virtual Fin<Seq<string>> Arranged(Seq<string> keys) => keys;

    protected virtual Fin<Seq<Step<T>>> Placed(RhinoDoc doc, Option<T> live, string key)
        => Fault.Unless(ModelComponent.IsValidComponentName(key), RhinoReason.Unqualified, key)
            .Map(_ => Seq(Step.Set<T, string>(static row => row.Name, static (row, name) => row.Name = name, key)));

    public IO<T> Put(RhinoDoc doc, Option<ComponentRef<T>> address, Seq<Step<T>> edits, bool reference = false)
        => address.Match(
                Some: held => map(
                    Find(doc, held).Bind(live => new EditStage<T>(
                            Copy: row => IO.lift(() => Copy(row)),
                            Unchanged: Unchanged,
                            Commit: (row, staged) => Products.Accepted(() => Write(doc, staged, row.Index)).Map(_ => row))
                        .Apply(live, edits)),
                    edited => held switch {
                        ComponentRef<T>.ByName { Name: var name } => (edited | @catch(
                                static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing),
                                _ => Added(doc, Some(name), edits, reference)))
                            .As(),
                        ComponentRef<T>.ById or ComponentRef<T>.ByIndex => edited,
                    }),
                None: () => Added(doc, None, edits, reference))
            .Bracket().OnMainThread;

    private IO<T> Added(RhinoDoc doc, Option<string> key, Seq<Step<T>> edits, bool reference)
        => from insert in IO.lift(() => reference ? Reference.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Reference), typeof(T)))) : Fin.Succ<Func<RhinoDoc, T, int>>(Insert))
           from fresh in use(Fresh)
           from placed in IO.lift(() => Placed(doc, None, key.IfNone(() => FreeName(doc))))
           from staged in EditStage.InPlace<T>().Apply(fresh, placed + edits)
           from index in IO.lift(() => Conversions.Present(insert(doc, staged)).ToFin(Fault.Of(RhinoReason.Declined, staged.Name)))
           from added in Find(doc, new ComponentRef<T>.ByIndex(index))
           select added;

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
            select removed).Bracket().OnMainThread;

    public IO<int> PurgeUnused(RhinoDoc doc)
        => IO.lift(() => Unused.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(PurgeUnused), typeof(T))))).Bind(purge => IO.lift(() => purge(doc))).OnMainThread;

    private Fin<Func<RhinoDoc, T, bool>> Removal(Prune prune)
        => prune.Map(delete: fun<RhinoDoc, T, bool>(Delete), purge: Purge.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(T)))));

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
                from named in IO.lift(() => copy.Name = staged.Name)
                select copy,
            source.Name)]);

    public IO<Seq<RowPlan<T, RowSpec<T>>>> Plan(RhinoDoc doc, Seq<RowSpec<T>> rows, Option<Prune> prune = default)
        => IO.lift(() =>
            from removal in prune.Traverse(Removal).As()
            from unique in Conversions.Unique(rows, static spec => spec.Key, Names)
            from arranged in Arranged(unique.Map(static spec => spec.Key))
            let declared = unique.ToLookup(static spec => spec.Key, Names)
            let live = Live(doc).Filter(static row => !row.IsReference).Strict()
            from matched in RowPlan.Of(live, arranged.Map(key => toSeq(declared[key]).Head.IfNone(() => new RowSpec<T>(key, []))).Strict(), Key, static spec => spec.Key, Names, prune)
            let removed = toHashMap(matched.Choose(static step => step switch {
                RowPlan<T, RowSpec<T>>.Remove remove => Some((remove.Row.Id, step)),
                RowPlan<T, RowSpec<T>>.Create or RowPlan<T, RowSpec<T>>.Change or RowPlan<T, RowSpec<T>>.Order => None,
            }))
            let keys = live.Map(Key)
            let order = prune.IsSome ? arranged : toSeq(arranged.Union(keys, Names))
            select (matched.Filter(step => step switch {
                RowPlan<T, RowSpec<T>>.Create => true,
                RowPlan<T, RowSpec<T>>.Change { Row: var row, Spec: var spec } => !Placed(doc, Some(row), spec.Key).Exists(placed => EditStage.Held(row, placed + spec.Edits)),
                RowPlan<T, RowSpec<T>>.Remove or RowPlan<T, RowSpec<T>>.Order => false,
            })
                + (removed.IsEmpty ? [] : Nested(live).Choose(row => removed.Find(row.Id)))
                + Sort.Filter(_ => !order.SequenceEqual(keys, Names)).Map<RowPlan<T, RowSpec<T>>>(_ => new RowPlan<T, RowSpec<T>>.Order(order)).ToSeq()).Strict())
            .OnMainThread;

    public IO<RowChanges> Apply(RhinoDoc doc, Seq<RowPlan<T, RowSpec<T>>> plan)
        => map(new Lazy<Func<T, bool>>(() => InUse(doc)), used => plan.MapM(step => step switch {
            RowPlan<T, RowSpec<T>>.Create { Spec: var spec } => Added(doc, Some(spec.Key), spec.Edits, reference: false)
                .Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] }),
            RowPlan<T, RowSpec<T>>.Change { Row: var row, Spec: var spec } =>
                from placed in IO.lift(() => Placed(doc, Some(row), spec.Key))
                from edited in Put(doc, Some<ComponentRef<T>>(new ComponentRef<T>.ById(row.Id)), placed + spec.Edits)
                select new RowChanges { Changed = [ComponentIdentity.Of(edited)] },
            RowPlan<T, RowSpec<T>>.Remove { Row: var row, Prune: var prune } => iff(
                    IO.lift(() => used.Value(row)),
                    IO.pure(new RowChanges()),
                    Removed(doc, row, prune).Map(static removed => new RowChanges { Removed = [removed] }))
                .As(),
            RowPlan<T, RowSpec<T>>.Order { Keys: var keys } => Sorted(doc, keys).Map(static _ => new RowChanges()),
        }))
            .Map(RowChanges.All).Bracket().OnMainThread;

    public IO<RowChanges> Reconcile(RhinoDoc doc, Seq<RowSpec<T>> rows, Option<Prune> prune = default) => Plan(doc, rows, prune).Bind(plan => Apply(doc, plan));

    private Seq<T> Nested(Seq<T> rows)
        => map(toHashSet(rows.Map(static row => row.Id)), ids => map(rows.ToLookup(row => Parent(row).Filter(ids.Contains)), children =>
            toSeq(children[None].SelectMany(root => SuperEnumerable.TraverseDepthFirst(root, row => children[Some(row.Id)])).Reverse())));

    private IO<Unit> Sorted(RhinoDoc doc, Seq<string> keys)
        => IO.lift(() => Live(doc)).Bind(rows => IO.lift(() => map(rows.Filter(static row => !row.IsReference).ToLookup(Key, Names), owned =>
            Sort.Iter(sort => sort(doc, toSeq(keys.Bind(key => toSeq(owned[key])).UnionBy(rows, static row => row.Id)).Map(static row => row.Index).Strict())))));
}

public abstract class CurrentTable<T> : Table<T> where T : ModelComponent {
    protected abstract int CurrentIndex(RhinoDoc doc);

    protected abstract bool Activate(RhinoDoc doc, int index);

    public IO<T> Current(RhinoDoc doc) => IO.lift(() => CurrentIndex(doc)).Bind(index => Find(doc, new ComponentRef<T>.ByIndex(index))).OnMainThread;

    public IO<Unit> MakeCurrent(RhinoDoc doc, ComponentRef<T> address)
        => Find(doc, address).Bind(row => unless(IO.lift(() => CurrentIndex(doc) == row.Index), Products.Accepted(() => Activate(doc, row.Index))).As()).OnMainThread;
}
