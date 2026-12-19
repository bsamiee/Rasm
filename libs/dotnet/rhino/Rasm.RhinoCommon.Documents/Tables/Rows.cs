using System.Collections.Generic;
using QuikGraph;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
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

// --- [MODELS] --------------------------------------------------------------------------

public closed record PrunePolicy {
    public sealed record SkipInUse : PrunePolicy;

    public sealed record FailInUse : PrunePolicy;
}

public closed record ComponentRef<T> where T : ModelComponent {
    public sealed record ById(Guid Id) : ComponentRef<T>;

    public sealed record ByIndex(int Index) : ComponentRef<T>;

    public sealed record ByName(string Name) : ComponentRef<T>;

    private static ModelComponentType Kind { get; } = ManifestTable.GetModelComponentTypeFromGenericType<T>();

    public IO<Option<T>> TryFind(RhinoDocCommonTable<T> table, bool deleted = false)
        => IO.lift(() => (this switch {
            ById { Id: var id } => Optional(table.Document.Manifest.FindId<T>(id)),
            ByIndex { Index: var index } => Optional(table.Document.Manifest.FindIndex<T>(index)),
            ByName { Name: var name } => Fault.Unless(
                    ModelComponent.ModelComponentTypeRequiresUniqueName(Kind) && !ModelComponent.ModelComponentTypeIncludesParent(Kind), RhinoReason.Unsupported, Kind)
                .Map(_ => Optional(table.Document.Manifest.FindName<T>(name, Guid.Empty))),
        }).Map(found => found.Filter(row => deleted || !row.IsDeleted)));

    public IO<T> Find(RhinoDocCommonTable<T> table, bool deleted = false)
        => TryFind(table, deleted).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, (Address: this, Kind)))));

    internal IO<T> Put(IO<T> lookup, IO<Option<T>> tryLookup, Func<T, IO<T>> change, Func<string, IO<T>> create)
        => this switch {
            ById or ByIndex => lookup.Bind(change),
            ByName name => tryLookup.Bind(found => found.Match(Some: change, None: () => create(name.Name))),
        };
}

public sealed record ComponentIdentity(Guid Id, ModelComponentType Type) {
    public static ComponentIdentity Of(ModelComponent row) => new(row.Id, row.ComponentType);
}

public sealed record RowSpec<T>(string Key, Seq<Step<T>> Edits) where T : class;

public closed record RowPlan<TRow, TSpec> {
    public sealed record Create(TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Change(TRow Row, TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Remove(TRow Row, Prune Prune) : RowPlan<TRow, TSpec>;

    public sealed record Order(Seq<string> Keys) : RowPlan<TRow, TSpec>;
}

public sealed record TablePlan<TRow, TSpec>(Seq<RowPlan<TRow, TSpec>> Steps, PrunePolicy Policy);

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
    public static IEqualityComparer<string> Names<T>() where T : ModelComponent => Names(ManifestTable.GetModelComponentTypeFromGenericType<T>());

    public static IEqualityComparer<string> Names(ModelComponentType kind)
        => EqualityComparer<string>.Create(
            (left, right) => string.Equals(left, right, StringComparison.Ordinal) || new NameHash(left, Guid.Empty, kind) == new NameHash(right, Guid.Empty, kind),
            name => new NameHash(name, Guid.Empty, kind).GetHashCode());
}

public static class RowPlan {
    public static Fin<Seq<RowPlan<TRow, TSpec>>> Of<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Option<Prune> prune)
        => Conversions.Unique(specs, key, names).Map(unique => Matched(rows, unique, rowKey, key, names, prune));

    internal static Seq<RowPlan<TRow, TSpec>> Matched<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Option<Prune> prune) {
        ILookup<string, TRow> held = rows.ToLookup(rowKey, names);
        Seq<(string Key, TSpec Spec)> wanted = specs.Map(spec => (key(spec), spec)).Strict();
        Seq<RowPlan<TRow, TSpec>> writes = wanted.Map(item => toSeq(held[item.Key]).Head.Match<RowPlan<TRow, TSpec>>(
            Some: row => new RowPlan<TRow, TSpec>.Change(row, item.Spec),
            None: () => new RowPlan<TRow, TSpec>.Create(item.Spec)));
        return (writes + prune.ToSeq().Bind(removal => {
            FrozenSet<string> keys = wanted.Map(static item => item.Key).ToFrozenSet(names);
            return toSeq(held).Bind(group => toSeq(group.Skip(keys.Contains(group.Key) ? 1 : 0)))
                .Map<RowPlan<TRow, TSpec>>(row => new RowPlan<TRow, TSpec>.Remove(row, removal));
        })).Strict();
    }

    internal static Fin<Seq<T>> Ordered<T>(Seq<T> rows, Func<T, string> key, Func<T, Seq<string>> sources, IEqualityComparer<string> names) where T : notnull {
        ILookup<string, T> dependents = rows.Bind(row => sources(row).Map(source => (Source: source, Row: row))).ToLookup(static pair => pair.Source, static pair => pair.Row, names);
        return rows.ToBidirectionalGraph(row => dependents[key(row)].Select(child => new SEquatableEdge<T>(row, child)), allowParallelEdges: false)
            .SourceFirst(cycle => Fault.Of(RhinoReason.Repeated, cycle.Map(key).Strict()));
    }
}
