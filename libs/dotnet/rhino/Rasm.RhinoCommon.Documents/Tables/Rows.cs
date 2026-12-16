using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ComponentRef<T> where T : ModelComponent {
    public sealed record ById(Guid Id) : ComponentRef<T>;

    public sealed record ByIndex(int Index) : ComponentRef<T>;

    public sealed record ByName(string Name) : ComponentRef<T>;

    private static ModelComponentType Kind { get; } = ManifestTable.GetModelComponentTypeFromGenericType<T>();

    public IO<T> Find(RhinoDocCommonTable<T> table, bool deleted = false)
        => IO.lift(() => (this switch {
            ById { Id: var id } => Optional(table.Document.Manifest.FindId<T>(id)),
            ByIndex { Index: var index } => Optional(table.Document.Manifest.FindIndex<T>(index)),
            ByName { Name: var name } => Fault.Unless(
                    ModelComponent.ModelComponentTypeRequiresUniqueName(Kind) && !ModelComponent.ModelComponentTypeIncludesParent(Kind), RhinoReason.Unsupported, Kind)
                .Map(_ => Optional(table.Document.Manifest.FindName<T>(name, Guid.Empty))),
        })
            .Bind(found => found.Filter(row => deleted || !row.IsDeleted).ToFin(Fault.Of(RhinoReason.Missing, (Address: this, Kind)))));

    internal IO<T> OrAdded(IO<T> found, Func<string, IO<T>> add)
        => this switch {
            ByName { Name: var name } => found | @catch(
                    static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason.Exists(static reason => reason == RhinoReason.Missing),
                    _ => add(name)),
            ById or ByIndex => found,
        };
}

public static class ComponentRef {
    public static IEqualityComparer<string> Names<T>() where T : ModelComponent {
        Lazy<bool> ignoresCase = new(static () => ModelComponent.ModelComponentTypeIgnoresCase(ManifestTable.GetModelComponentTypeFromGenericType<T>()));
        return EqualityComparer<string>.Create(
            (left, right) => string.Equals(left, right, StringComparison.Ordinal)
                || new NameHash(left, Guid.Empty, ignoresCase.Value) == new NameHash(right, Guid.Empty, ignoresCase.Value),
            name => new NameHash(name, Guid.Empty, ignoresCase.Value).GetHashCode());
    }
}

public sealed record ComponentIdentity(Guid Id, ModelComponentType Type) {
    public static ComponentIdentity Of(ModelComponent row) => new(row.Id, row.ComponentType);
}

public sealed record RowSpec<T>(string Key, Seq<Step<T>> Edits) where T : class;

[SmartEnum]
public sealed partial class Prune {
    public static readonly Prune Delete = new();
    public static readonly Prune Purge = new();
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record RowPlan<TRow, TSpec> {
    public sealed record Create(TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Change(TRow Row, TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Remove(TRow Row, Prune Prune) : RowPlan<TRow, TSpec>;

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

public static class RowPlan {
    public static Fin<Seq<RowPlan<TRow, TSpec>>> Of<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Option<Prune> prune)
        => from wanted in Conversions.Unique(specs, key, names)
           let held = rows.ToLookup(rowKey, names)
           let keys = wanted.Map(key).ToHashSet(names)
           select (wanted.Map(spec => toSeq(held[key(spec)]).Head.Match<RowPlan<TRow, TSpec>>(
                   Some: row => new RowPlan<TRow, TSpec>.Change(row, spec),
                   None: () => new RowPlan<TRow, TSpec>.Create(spec)))
               + prune.ToSeq().Bind(removal => toSeq(held).Bind(named => toSeq(named.Skip(keys.Contains(named.Key) ? 1 : 0)))
                   .Map<RowPlan<TRow, TSpec>>(row => new RowPlan<TRow, TSpec>.Remove(row, removal)))).Strict();
}
