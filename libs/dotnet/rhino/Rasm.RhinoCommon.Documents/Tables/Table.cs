using System.Collections.Generic;
using System.Collections.Specialized;
using System.Reflection;
using Rasm.RhinoCommon.Documents.Attachments;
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
    private sealed record Drafts(ImmutableDictionary<string, (T Row, bool Complete)> Rows, Seq<RowPlan<T, RowSpec<T>>> Steps);

    private readonly Lazy<Seq<(Func<T, object?> Read, Func<T, Step<T>> Take)>> _settings;

    protected Table()
        => _settings = new(() => (toSeq(typeof(T).GetProperties(BindingFlags.Public | BindingFlags.Instance))
            .Filter(static property => property is { GetMethod.IsPublic: true, SetMethod.IsPublic: true } && !property.IsDefined(typeof(ObsoleteAttribute), inherit: false)
                && (property.PropertyType.IsValueType || property.PropertyType == typeof(string) || property.PropertyType == typeof(Font))
                && (property.Name is nameof(ModelComponent.Name) || typeof(ModelComponent).GetProperty(property.Name) is null))
            .Map(static property => (
                Read: new Func<T, object?>(property.GetValue),
                Take: new Func<T, Step<T>>(prior => Step.Write<T>(row => IO.lift(() => property.SetValue(row, property.GetValue(prior))), property.Name))))
            + Contents).Strict());

    // --- [ROWS]

    public virtual IEqualityComparer<string> Names { get; } = ComponentRef.Names<T>();

    protected abstract RhinoDocCommonTable<T> Host(RhinoDoc doc);

    protected internal virtual Seq<T> Live(RhinoDoc doc) => Conversions.Rows(Host(doc)).Filter(static row => !row.IsDeleted).Strict();

    public IO<Seq<T>> Rows(RhinoDoc doc) => IO.lift(() => Live(doc)).OnMainThread;

    protected virtual string Key(T row) => row.Name;

    protected virtual (Option<string> Above, string Name) Place(string key) => (None, key);

    protected virtual Option<Guid> Parent(T row) => None;

    protected virtual Seq<Step<T>> At(Guid parent, string name) => [Step.Set(static (T row) => row.Name, name)];

    public virtual IO<Option<T>> TryFind(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => address.TryFind(table)).OnMainThread;

    public virtual IO<T> Find(RhinoDoc doc, ComponentRef<T> address) => IO.lift(() => Host(doc)).Bind(table => address.Find(table)).OnMainThread;

    private static Func<Guid, Option<T>> Found(RhinoDoc doc) => id => Optional(doc.Manifest.FindId<T>(id));

    // --- [CONTENT]

    protected virtual Seq<(Func<T, object?> Read, Func<T, Step<T>> Take)> Contents => [];

    protected virtual Unit Settle(RhinoDoc doc, Option<T> live, T staged, Func<Guid, Option<T>> rows) => unit;

    protected static (Func<T, object?> Read, Func<T, Step<T>> Take) Texts(Func<T, NameValueCollection> read, Func<T, TextOwner> owner)
        => (row => UserText.Of(read(row)),
            prior => Step.Then<T>(row => UserText.Staged<T>(UserText.Replacing(UserText.Of(read(row)), UserText.Of(read(prior))), owner).Run(row), nameof(Texts)));

    protected static (Func<T, object?> Read, Func<T, Step<T>> Take) Nested<TNested>(Func<T, TNested?> read, Action<T, TNested?> write) where TNested : ModelComponent
        => (row => {
            using TNested? held = read(row);
            return Optional(held).Map(static own => ComponentContent.Hash(own));
        },
            prior => Step.Write<T>(row => IO.lift(() => {
                using TNested? held = read(prior);
                write(row, held);
            }), nameof(Nested)));

    private bool Same(T live, T staged) {
        return ReferenceEquals(live, staged) || (ComponentContent.Same(live, staged) && Alike());

        bool Alike() {
            using T held = Copy(live);
            return _settings.Value.ForAll(setting => Conversions.Same(setting.Read(held), setting.Read(staged)));
        }
    }

    // --- [WRITES]

    protected abstract T Fresh();

    protected abstract T Copy(T live);

    protected abstract string FreeName(RhinoDoc doc);

    protected abstract int Insert(RhinoDoc doc, T row);

    protected abstract bool Write(RhinoDoc doc, T row, int index);

    protected virtual Option<Func<RhinoDoc, T, int>> Reference => None;

    protected virtual Option<Func<RhinoDoc, int, bool>> Restore => None;

    public IO<T> Put(RhinoDoc doc, ComponentRef<T> address, Seq<Step<T>> edits, bool reference = false)
        => Commits.Write(doc, Insertion(reference).Bind(insert => address.Put(
            Find(doc, address),
            TryFind(doc, address),
            row => Edited(doc, row, edits).Bind(changed => changed ? Find(doc, row.Id) : IO.pure(row)),
            key => Placed(doc, key).Bind(place => Added(doc, insert, At(place.Parent, place.Name) + edits)))).Bracket());

    public IO<T> Add(RhinoDoc doc, Seq<Step<T>> edits, bool reference = false)
        => Commits.Write(doc, Insertion(reference).Bind(insert => IO.lift(() => At(Guid.Empty, FreeName(doc))).Bind(place => Added(doc, insert, place + edits))).Bracket());

    public Step<T> CopyFrom(IO<T> source)
        => Step.Then<T>(staged => Scopes.Transfer(source.Map(Copy), copy =>
            iff(staged.HasId, IO.lift(() => { copy.Id = staged.Id; }), IO.lift(copy.ClearId)).As()
                >> EditStage.InPlace<T>().Apply(copy, At(Conversions.Unset(Parent(staged)), staged.Name))), nameof(CopyFrom));

    internal RowSpec<T> Copied(T source)
        => new(source.Name, [CopyFrom(IO.pure(source)), Step.Write<T>(staged => unless(staged.HasId, IO.lift(() => { staged.Id = source.Id; })).As(), nameof(Copied))]);

    private IO<Func<RhinoDoc, T, int>> Insertion(bool reference)
        => IO.lift(() => reference ? Reference.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Reference), typeof(T)))) : Fin.Succ<Func<RhinoDoc, T, int>>(Insert));

    private IO<(Guid Parent, string Name)> Placed(RhinoDoc doc, string key) {
        (Option<string> above, string name) = Place(key);
        return from named in IO.lift(() => Fault.Unless(ModelComponent.IsValidComponentName(name), RhinoReason.Unqualified, name))
               from parent in above.Traverse(path => Find(doc, path)).As()
               select (Conversions.Unset(parent.Map(static row => row.Id)), name);
    }

    private Step<T> Settled(RhinoDoc doc, Option<T> live, Func<Guid, Option<T>> rows) => Step.Write<T>(staged => IO.lift(() => Settle(doc, live, staged, rows)), nameof(Settled));

    private IO<T> Drafted(RhinoDoc doc, Option<T> live, Seq<Step<T>> steps, Func<Guid, Option<T>> rows)
        => use(() => live.Map(Copy).IfNone(Fresh))
            .Bind(copy => Scopes.Retained(copy, EditStage.InPlace<T>().Apply(copy, steps.Add(Settled(doc, live, rows)))));

    private IO<T> Added(RhinoDoc doc, Func<RhinoDoc, T, int> insert, Seq<Step<T>> steps)
        => Drafted(doc, None, steps, Found(doc))
            .Bind(staged => Inserted(doc, IO.lift(() => Conversions.Present(insert(doc, staged)).ToFin(Fault.Of(RhinoReason.Declined, staged.Name))))).Bracket();

    protected IO<T> Inserted(RhinoDoc doc, IO<int> insert)
        => EditTransaction.Created(insert, index => Dropped(doc, index)).Bind(index => Find(doc, index));

    private IO<Unit> Dropped(RhinoDoc doc, int index)
        => Find(doc, index).Bind(row => IO.lift(() => Fault.Unless(Delete(doc, row), RhinoReason.Declined, index)));

    private IO<bool> Edited(RhinoDoc doc, T live, Seq<Step<T>> edits)
        => IO.lift(() => EditStage.Held(live, edits)).Bind(held => held
            ? IO.pure(value: false)
            : Scopes.Retained(live, new EditStage<T>(
                    Copy: row => IO.lift(() => Copy(row)),
                    Unchanged: Same,
                    Commit: (row, staged) => Stored(doc, row, staged).Map(_ => staged))
                .Apply(live, edits.Add(Settled(doc, live, Found(doc))))).Map(result => !ReferenceEquals(live, result)).Bracket());

    private IO<Unit> Stored(RhinoDoc doc, T live, T staged) {
        (Guid id, int index) = (live.Id, live.Index);
        return (from left in atomIO(Option<(UInt128 Content, Seq<object?> Settings)>.None)
                from written in EditTransaction.Recorded(Scopes.Acquired(IO.lift(() => Copy(live))), Written(staged),
                    (prior, _) => TryFind(doc, id).Bind(found => found.Traverse(row => left.Value.Filter(held => held.Content != ComponentContent.Hash(row))
                        .Match(Some: held => Restored(prior, row, held.Settings), None: () => Written(prior))).As()).Map(unit))
                from row in Find(doc, id)
                from copy in use(() => Copy(row))
                let held = (ComponentContent.Hash(row), _settings.Value.Map(setting => setting.Read(copy)).Strict())
                from kept in left.SwapIO(_ => Some(held))
                select unit).Bracket();

        IO<Unit> Written(T next) => IO.lift(() => Fault.Unless(Write(doc, next, index), RhinoReason.Declined, id));

        IO<Unit> Restored(T prior, T row, Seq<object?> settings)
            => use(() => Copy(row)).Bind(held => Edited(doc, row, _settings.Value.Zip(settings)
                .Filter(pair => !Conversions.Same(pair.First.Read(prior), pair.Second) && Conversions.Same(pair.First.Read(held), pair.Second))
                .Map(pair => pair.First.Take(prior)).Strict())).Map(unit).Bracket();
    }

    // --- [REMOVALS]

    protected virtual Option<Func<RhinoDoc, T, bool>> Purge => None;

    protected internal virtual Func<T, bool> InUse(RhinoDoc doc) => static _ => false;

    protected virtual bool Delete(RhinoDoc doc, T row) => Host(doc).Delete(row);

    public IO<ComponentIdentity> Remove(RhinoDoc doc, ComponentRef<T> address, Prune prune)
        => Commits.Write(doc,
            from row in Find(doc, address)
            from free in IO.lift(() => Fault.Unless(!Used(doc, prune)(row), RhinoReason.Taken, Key(row)))
            from removed in Removed(doc, row, prune)
            select removed);

    private Func<T, bool> Used(RhinoDoc doc, Prune prune) => prune == Prune.Purge ? static _ => false : InUse(doc);

    private Fin<Func<RhinoDoc, T, bool>> Removal(Prune prune) => prune.Map(delete: Fin.Succ(Delete), purge: Purge.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Prune.Purge), typeof(T)))));

    internal IO<ComponentIdentity> Removed(RhinoDoc doc, T row, Prune prune)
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
        => Commits.Write(doc,
            from restore in IO.lift(() => Restore.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Undelete), typeof(T)))))
            from row in Deleted(doc, address)
            let index = row.Index
            from restored in EditTransaction.Created(Calls.Accepted(() => restore(doc, index)), _ => Dropped(doc, index))
            from live in Find(doc, index)
            select live);

    // --- [ORDER]

    protected virtual Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort => None;

    public IO<Unit> Reorder(RhinoDoc doc, Seq<ComponentRef<T>> order)
        => Commits.Write(doc,
            from rows in order.MapM(address => Find(doc, address))
            from unique in IO.lift(() => Conversions.Unique(rows, static row => row.Id))
            from sorted in Sorted(doc, unique)
            select sorted);

    private IO<Unit> Sorted(RhinoDoc doc, Seq<T> first)
        => from sort in IO.lift(() => Sort.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Sort), typeof(T)))))
           from rows in IO.lift(() => Live(doc))
           let wanted = toSeq(first.UnionBy(rows, static row => row.Id)).Map(static row => row.Index).Strict()
           from sorted in Resorted(doc, IO.lift(() => sort(doc, wanted)))
           select sorted;

    protected IO<Unit> Resorted(RhinoDoc doc, IO<Unit> sort)
        => from held in IO.lift(() => Ranked(doc))
           from sorted in EditTransaction.Recorded(sort >> IO.lift(() => Ranked(doc)), left => IO.lift(() => Sort
               .Filter(_ => Ranked(doc).Filter(toHashSet(left).Contains).Strict() == left).Traverse(restore => restore(doc, held)).As().Map(static _ => unit)))
           select unit;

    private Seq<int> Ranked(RhinoDoc doc) => Live(doc).Map(static row => row.Index).Strict();

    // --- [PLANS]

    public IO<Seq<RowPlan<T, RowSpec<T>>>> Plan(RhinoDoc doc, Seq<RowSpec<T>> rows, Option<Prune> prune = default) {
        return (from removal in IO.lift(() => prune.Traverse(Removal).As())
                from arranged in IO.lift(() => Arranged(rows))
                from named in arranged.ChooseM(spec => spec.Row.Traverse(address => Find(doc, address).Map(row => (spec.Key, Row: row))).As())
                from unique in IO.lift(() => Conversions.Unique(named, static item => item.Row.Id))
                let given = unique.ToLookup(static item => item.Key, static item => item.Row, Names)
                let claims = toHashMap(unique.Map(static item => (item.Row.Id, item.Key)))
                let keys = arranged.Map(static spec => spec.Key).ToFrozenSet(Names)
                from basis in arranged.ChooseM(spec => spec.Source.Traverse(source => source switch {
                    string name when keys.Contains(name) => IO.pure((spec.Key, Source: Some(name), Row: Option<T>.None)),
                    Guid or int or string => Find(doc, source).Map(row =>
                        (spec.Key, Source: claims.Find(row.Id) || Some(Key(row)).Filter(key => keys.Contains(key) && !given.Contains(key)), Row: Some(row))),
                }).As())
                let sources = basis.ToLookup(static item => item.Key, static item => (item.Source, item.Row), Names)
                from ordered in IO.lift(() => RowPlan.Ordered(
                    arranged, static spec => spec.Key, spec => Place(spec.Key).Above.ToSeq() + toSeq(sources[spec.Key]).Choose(static source => source.Source), Names))
                from live in IO.lift(() => Live(doc))
                let standing = live.ToLookup(static row => row.Name, Names)
                from drafts in ordered.FoldM(new Drafts(ImmutableDictionary.Create<string, (T Row, bool Complete)>(Names), []), (held, spec) => Draft(
                    held, spec, toSeq(given[spec.Key]).Head, toSeq(sources[spec.Key]).Head, toSeq(standing[Place(spec.Key).Name]).Filter(row => !claims.ContainsKey(row.Id))))
                from planned in IO.lift(() => {
                    Seq<T> drafted = ordered.Map(spec => drafts.Rows[spec.Key].Row).Strict();
                    FrozenSet<Guid> kept = drafted.Map(static row => row.Id).ToFrozenSet();
                    Seq<RowPlan<T, RowSpec<T>>.Remove> removed = prune.ToSeq().Bind(mode => {
                        Seq<T> stale = live.Filter(row => !row.IsReference && !kept.Contains(row.Id)).Strict();
                        Func<T, bool> used = stale.IsEmpty ? static _ => false : Used(doc, mode);
                        return ChildrenFirst(stale).Map(row => new RowPlan<T, RowSpec<T>>.Remove(row, mode) { InUse = used(row) });
                    }).Strict();
                    FrozenSet<Guid> gone = removed.Filter(static step => !step.InUse).Map(static step => step.Row.Id).ToFrozenSet();
                    return drafts.Steps + removed.Map<RowPlan<T, RowSpec<T>>>(static step => step)
                        + Sort.Bind(_ => Order(live.Filter(row => !gone.Contains(row.Id)).Strict(), drafted, rows.Map(spec => drafts.Rows[spec.Key].Row.Id))).ToSeq();
                })
                select planned.Strict()).Bracket().OnMainThread;

        IO<Drafts> Draft(Drafts held, RowSpec<T> spec, Option<T> given, Option<(Option<string> Source, Option<T> Row)> source, Seq<T> named) {
            (Option<string> above, string name) = Place(spec.Key);
            Option<T> parent = above.Map(path => held.Rows[path].Row);
            Guid parentId = Conversions.Unset(parent.Map(static row => row.Id));
            Seq<T> here = named.Filter(row => Conversions.Unset(Parent(row)) == parentId).Strict();
            Option<T> live = given || here.Head;
            Seq<Step<T>> place = At(parentId, name);
            Seq<Step<T>> steps = place + source.Map(basis => CopyFrom(IO.lift(() => basis.Source
                    .Map(key => held.Rows[key]).Match(Some: static draft => Conversions.Present(draft.Complete, draft.Row), None: () => basis.Row)
                    .ToFin(Fault.Of(RhinoReason.Missing, spec.Key))))).ToSeq() + spec.Edits;
            return from free in IO.lift(() => Fault.Unless(
                       given.IsNone || here.IsEmpty || prune.Exists(mode => !here.Exists(Used(doc, mode))), RhinoReason.Taken, spec.Key))
                   from draft in live.Filter(row => EditStage.Held(row, steps)).Match(
                       Some: static row => IO.pure((Row: row, Complete: true)),
                       None: () => +(Staged(steps).Map(static row => (Row: row, Complete: true))
                           | @catch(static error => error.Only(RhinoReason.Missing), _ => Staged(place).Map(static row => (Row: row, Complete: false)))))
                   from step in IO.lift(() => live.Match<Option<RowPlan<T, RowSpec<T>>>>(
                       Some: row => Conversions.Present<RowPlan<T, RowSpec<T>>>(!draft.Complete || !Same(row, draft.Row), new RowPlan<T, RowSpec<T>>.Change(row, spec)),
                       None: () => new RowPlan<T, RowSpec<T>>.Create(spec)))
                   select new Drafts(held.Rows.SetItem(spec.Key, draft), held.Steps + step.ToSeq());

            IO<T> Staged(Seq<Step<T>> wanted)
                => Drafted(doc, live, wanted.Add(Step.Write<T>(staged => when(live.IsNone, IO.lift(() => { staged.Id = Guid.NewGuid(); })).As(), nameof(Staged))),
                    id => parent.Filter(row => row.Id == id) || Found(doc)(id));
        }
    }

    private Fin<Seq<RowSpec<T>>> Arranged(Seq<RowSpec<T>> rows) {
        ILookup<string, RowSpec<T>> declared = rows.ToLookup(static row => row.Key, Names);
        return from unique in Conversions.Unique(rows, static spec => spec.Key, Names)
               let paths = toSeq(unique.Bind(row => toSeq(LanguageExt.List.unfold(row.Key, path => Place(path).Above)).Rev()).Distinct(Names)).Strict()
               from valid in Calls.Each(paths, (path, index) => Fault.Unless(ModelComponent.IsValidComponentName(Place(path).Name), RhinoReason.Unqualified, path, index).Map(_ => path))
               let children = valid.ToLookup(path => Conversions.Unset(Place(path).Above), Names)
               select toSeq(SuperEnumerable.TraverseDepthFirst("", parent => children[parent]).Skip(1))
                   .Map(path => toSeq(declared[path]).Head.IfNone(() => new RowSpec<T>(path, []))).Strict();
    }

    private Seq<T> ChildrenFirst(Seq<T> rows) {
        FrozenSet<Guid> ids = rows.Map(static row => row.Id).ToFrozenSet();
        ILookup<Option<Guid>, T> children = rows.ToLookup(row => Parent(row).Filter(ids.Contains));
        return toSeq(children[None].SelectMany(root => SuperEnumerable.TraverseDepthFirst(root, row => children[Some(row.Id)])).Reverse());
    }

    private Option<RowPlan<T, RowSpec<T>>> Order(Seq<T> live, Seq<T> drafted, Seq<Guid> stated) {
        HashMap<Guid, T> drafts = toHashMap(drafted.Map(static row => (row.Id, row)));
        FrozenSet<Guid> present = live.Map(static row => row.Id).ToFrozenSet();
        FrozenDictionary<Guid, int> ranks = stated.Map(static (id, rank) => (Id: id, Rank: rank)).ToFrozenDictionary(static item => item.Id, static item => item.Rank);
        FrozenDictionary<Guid, Seq<T>> siblings = (live.Map(row => drafts.Find(row.Id).IfNone(row)) + drafted.Filter(row => !present.Contains(row.Id)))
            .GroupBy(row => Conversions.Unset(Parent(row))).ToFrozenDictionary(static rows => rows.Key, static rows => toSeq(rows).Strict());
        return siblings.Values.Any(rows => Refilled(rows).Map(static row => row.Id) != rows.Map(static row => row.Id))
            ? Some<RowPlan<T, RowSpec<T>>>(new RowPlan<T, RowSpec<T>>.Order(toSeq(SuperEnumerable.TraverseDepthFirst((Id: Guid.Empty, Key: ""), node => siblings.TryGetValue(node.Id, out Seq<T> rows)
                    ? Refilled(rows).Map(row => (row.Id, node.Key.Length is 0 ? row.Name : $"{node.Key}{ModelComponent.NamePathSeparator}{row.Name}"))
                    : []).Skip(1)).Map(static node => node.Key).Strict()))
            : None;

        Seq<T> Refilled(Seq<T> held)
            => held.Fold((Placed: Seq<T>(), Rest: toSeq(held.Filter(row => ranks.ContainsKey(row.Id)).OrderBy(row => ranks[row.Id])).Strict()), (state, row) => ranks.ContainsKey(row.Id)
                ? (state.Placed.Add(state.Rest[0]), state.Rest.Tail)
                : (state.Placed.Add(row), state.Rest)).Placed;
    }

    public IO<RowChanges> Apply(RhinoDoc doc, Seq<RowPlan<T, RowSpec<T>>> plan, bool failInUse = false)
        => plan.IsEmpty
            ? IO.pure(new RowChanges()).OnMainThread
            : Commits.Write(doc, IO.lift(() => Applied(doc, plan, failInUse)).Bind(static parts =>
                from writes in parts.Writes
                from removals in parts.Removals
                select RowChanges.All([writes, removals])));

    internal (IO<RowChanges> Writes, IO<RowChanges> Removals) Applied(RhinoDoc doc, Seq<RowPlan<T, RowSpec<T>>> plan, bool failInUse = false) {
        FrozenSet<Guid> moving = plan.Choose(static step => step switch {
            RowPlan<T, RowSpec<T>>.Change change => Some(change.Row.Id),
            RowPlan<T, RowSpec<T>>.Remove remove => Some(remove.Row.Id),
            RowPlan<T, RowSpec<T>>.Create or RowPlan<T, RowSpec<T>>.Order => None,
        }).ToFrozenSet();
        Lazy<Func<T, bool>> used = new(() => InUse(doc));
        (Seq<RowPlan<T, RowSpec<T>>> removals, Seq<RowPlan<T, RowSpec<T>>> writes) = plan.Partition(static step => step is RowPlan<T, RowSpec<T>>.Remove);
        return (Run(writes), Run(removals));

        IO<RowChanges> Run(Seq<RowPlan<T, RowSpec<T>>> steps)
            => RowPlan.Apply(doc, steps,
                create: spec => Freed(spec, None).Bind(wanted => Added(doc, Insert, wanted)).Map(static row => ComponentIdentity.Of(row)),
                change: (row, spec) =>
                    from live in Find(doc, row.Id)
                    from wanted in Freed(spec, Some(live.Id))
                    from edited in Edited(doc, live, wanted)
                    select Conversions.Present(edited, ComponentIdentity.Of(live)),
                remove: (row, prune) =>
                    from live in Find(doc, row.Id)
                    from kept in IO.lift(() => prune != Prune.Purge && used.Value(live))
                    from free in IO.lift(() => Fault.Unless(!kept || !failInUse, RhinoReason.Taken, Key(live)))
                    from removed in kept ? IO.pure(Option<ComponentIdentity>.None) : Removed(doc, live, prune).Map(static identity => Some(identity))
                    select removed,
                sort: Some<Func<Seq<string>, IO<Unit>>>(keys => IO.lift(() => Live(doc).ToLookup(Key, Names)).Bind(rows => Sorted(doc, keys.Bind(key => toSeq(rows[key]))))));

        IO<Seq<Step<T>>> Freed(RowSpec<T> spec, Option<Guid> row)
            => from place in Placed(doc, spec.Key)
               from held in IO.lift(() => Optional(doc.Manifest.FindName<T>(place.Name, place.Parent))
                   .Filter(found => !found.IsDeleted && row != Some(found.Id) && moving.Contains(found.Id)))
               from parked in held.Traverse(found => IO.lift(() => At(place.Parent, FreeName(doc))).Bind(steps => Edited(doc, found, steps))).As()
               select At(place.Parent, place.Name) + spec.Source.Map(source => CopyFrom(Find(doc, source))).ToSeq() + spec.Edits;
    }

    public IO<RowChanges> Reconcile(RhinoDoc doc, Seq<RowSpec<T>> rows, Option<Prune> prune = default, bool failInUse = false)
        => Plan(doc, rows, prune).Bind(plan => Apply(doc, plan, failInUse));
}

public abstract class CurrentTable<T> : Table<T> where T : ModelComponent {
    protected abstract int CurrentIndex(RhinoDoc doc);

    protected abstract bool Activate(RhinoDoc doc, int index);

    protected virtual IO<Unit> Opened(RhinoDoc doc, T row) => unitIO;

    public IO<T> Current(RhinoDoc doc) => IO.lift(() => CurrentIndex(doc)).Bind(index => Find(doc, index)).OnMainThread;

    public IO<Unit> MakeCurrent(RhinoDoc doc, ComponentRef<T> address) {
        return (from row in Find(doc, address)
                from prior in IO.lift(() => CurrentIndex(doc))
                let index = row.Index
                from current in unless(prior == index, Commits.Write(doc, Opened(doc, row) >> EditTransaction.Run(edit => edit.Apply(
                    Activated(index), _ => when(IO.lift(() => CurrentIndex(doc) == index), Activated(prior)).As())))).As()
                select current).OnMainThread;

        IO<Unit> Activated(int index) => IO.lift(() => Fault.Unless(Activate(doc, index), RhinoReason.Declined, index));
    }
}
