using System.Collections.Generic;
using QuikGraph;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Prune {
    public static readonly Prune Delete = new();
    public static readonly Prune Purge = new();
}

public readonly union ComponentRef<T>(Guid, int, string) where T : ModelComponent {
    internal Error Missing => Fault.Of(RhinoReason.Missing, (Address: Value, Kind: ComponentRef.Kind<T>()));

    public IO<Option<T>> TryFind(RhinoDocCommonTable<T> table, bool deleted = false)
        => (this switch {
            Guid id => IO.lift(() => Optional(table.Document.Manifest.FindId<T>(id))),
            int index => IO.lift(() => Optional(table.Document.Manifest.FindIndex<T>(index))),
            string name => IO.lift(() => {
                ModelComponentType kind = ComponentRef.Kind<T>();
                return Fault.Unless(ModelComponent.ModelComponentTypeRequiresUniqueName(kind) && !ModelComponent.ModelComponentTypeIncludesParent(kind), RhinoReason.Unsupported, kind)
                    .Map(_ => Optional(table.Document.Manifest.FindName<T>(name, Guid.Empty)));
            }),
        }).Map(found => found.Filter(row => deleted || !row.IsDeleted));

    public IO<T> Find(RhinoDocCommonTable<T> table, bool deleted = false) {
        Error missing = Missing;
        return TryFind(table, deleted).Bind(found => IO.lift(found.ToFin(missing)));
    }

    internal IO<T> Put(IO<Option<T>> lookup, Func<T, IO<T>> change, Func<string, IO<T>> create) {
        IO<T> absent = this is string name ? create(name) : IO.fail<T>(Missing);
        return lookup.Bind(found => found.Match(Some: change, None: () => absent));
    }
}

public sealed record ComponentIdentity(Guid Id, ModelComponentType Type) {
    public static ComponentIdentity Of(ModelComponent row) => new(row.Id, row.ComponentType);
}

public sealed record RowSpec<T>(string Key, Seq<Step<T>> Edits) where T : ModelComponent {
    public Option<ComponentRef<T>> Row { get; init; }

    public Option<ComponentRef<T>> Source { get; init; }
}

public closed record RowPlan<TRow, TSpec> {
    public sealed record Create(TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Change(TRow Row, TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Remove(TRow Row, Prune Prune) : RowPlan<TRow, TSpec> {
        public bool InUse { get; init; }
    }

    public sealed record Order(Seq<string> Keys) : RowPlan<TRow, TSpec>;
}

public sealed record RowChanges {
    public Seq<ComponentIdentity> Created { get; init; }

    public Seq<ComponentIdentity> Changed { get; init; }

    public Seq<ComponentIdentity> Removed { get; init; }

    public static RowChanges All(Seq<RowChanges> changes)
        => new() {
            Created = changes.Bind(static change => change.Created).Strict(),
            Changed = changes.Bind(static change => change.Changed).Strict(),
            Removed = changes.Bind(static change => change.Removed).Strict(),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComponentRef {
    internal static ModelComponentType Kind<T>() where T : ModelComponent => ManifestTable.GetModelComponentTypeFromGenericType<T>();

    public static IEqualityComparer<string> Names<T>() where T : ModelComponent => Names(Kind<T>());

    public static IEqualityComparer<string> Names(ModelComponentType kind)
        => EqualityComparer<string>.Create(
            (left, right) => string.Equals(left, right, StringComparison.Ordinal) || new NameHash(left, Guid.Empty, kind) == new NameHash(right, Guid.Empty, kind),
            name => new NameHash(name, Guid.Empty, kind).GetHashCode());
}

public static class RowPlan {

    // --- [PLANNING]

    public static Fin<Seq<RowPlan<TRow, TSpec>>> Of<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Option<Prune> prune)
        => Conversions.Unique(specs, key, names).Map(unique => {
            ILookup<string, TRow> held = rows.ToLookup(rowKey, names);
            Seq<(string Key, TSpec Spec)> wanted = unique.Map(spec => (key(spec), spec)).Strict();
            FrozenSet<string> keys = wanted.Map(static item => item.Key).ToFrozenSet(names);
            return (wanted.Map(item => toSeq(held[item.Key]).Head.Match<RowPlan<TRow, TSpec>>(
                    Some: row => new RowPlan<TRow, TSpec>.Change(row, item.Spec),
                    None: () => new RowPlan<TRow, TSpec>.Create(item.Spec)))
                + prune.ToSeq().Bind(removal => toSeq(held).Bind(named => toSeq(named.Skip(keys.Contains(named.Key) ? 1 : 0)))
                    .Map<RowPlan<TRow, TSpec>>(row => new RowPlan<TRow, TSpec>.Remove(row, removal)))).Strict();
        });

    public static IO<Seq<RowPlan<TRow, TSpec>>> Of<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Option<Prune> prune, Func<TRow, TSpec, IO<bool>> holds)
        => IO.lift(() => Of(rows, specs, rowKey, key, names, prune)).Bind(plan => plan.FilterM(step => step switch {
            RowPlan<TRow, TSpec>.Change change => holds(change.Row, change.Spec).Map(static held => !held),
            RowPlan<TRow, TSpec>.Create or RowPlan<TRow, TSpec>.Remove or RowPlan<TRow, TSpec>.Order => IO.pure(value: true),
        }));

    internal static Fin<Seq<T>> Ordered<T>(Seq<T> rows, Func<T, string> key, Func<T, Seq<string>> sources, IEqualityComparer<string> names) where T : notnull {
        ILookup<string, T> keyed = rows.ToLookup(key, names);
        return rows.ToBidirectionalGraph(row => sources(row).Bind(source => toSeq(keyed[source])).Select(source => new SEquatableEdge<T>(row, source)), allowParallelEdges: false)
            .SourceFirst(cycle => Fault.Of(RhinoReason.Repeated, cycle.Map(key).Strict())).Map(static ordered => ordered.Rev().Strict());
    }

    // --- [WRITES]

    public static IO<RowChanges> Apply<TRow, TSpec>(
        RhinoDoc doc, Seq<RowPlan<TRow, TSpec>> plan,
        Func<TSpec, IO<ComponentIdentity>> create,
        Func<TRow, TSpec, IO<Option<ComponentIdentity>>> change,
        Func<TRow, Prune, IO<Option<ComponentIdentity>>> remove,
        Option<Func<Seq<string>, IO<Unit>>> sort = default)
        => plan.IsEmpty
            ? IO.pure(new RowChanges())
            : Commits.Write(doc, plan.MapM(step => step switch {
                RowPlan<TRow, TSpec>.Create added => create(added.Spec).Map(static row => new RowChanges { Created = [row] }),
                RowPlan<TRow, TSpec>.Change changed => change(changed.Row, changed.Spec).Map(static row => new RowChanges { Changed = row.ToSeq() }),
                RowPlan<TRow, TSpec>.Remove removed => remove(removed.Row, removed.Prune).Map(static row => new RowChanges { Removed = row.ToSeq() }),
                RowPlan<TRow, TSpec>.Order order => sort.Match(Some: sorted => sorted(order.Keys), None: () => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, step)))
                    .Map(static _ => new RowChanges()),
            }).Map(RowChanges.All).Bracket());
}
