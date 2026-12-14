using System.Collections.Generic;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Document.Tables;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record ComponentRef<T> {
    public sealed record ById(Guid Id) : ComponentRef<T>;

    public sealed record ByIndex(int Index) : ComponentRef<T>;

    public sealed record ByName(string Name) : ComponentRef<T>;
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

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RowPlan<TRow, TSpec> {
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

public static class Rows {

    // --- [ADDRESSES]

    public static IO<T> Find<T>(RhinoDocCommonTable<T> table, ComponentRef<T> address, bool includeDeleted = false) where T : ModelComponent
        => IO.lift(() => address.Switch(
                table,
                byId: static (rows, byId) => Optional(rows.Document.Manifest.FindId<T>(byId.Id)),
                byIndex: static (rows, byIndex) => Optional(rows.Document.Manifest.FindIndex<T>(byIndex.Index)),
                byName: static Fin<Option<T>> (rows, byName) =>
                    Fault.Unless(
                            ModelComponent.ModelComponentTypeRequiresUniqueName(rows.ComponentType) && !ModelComponent.ModelComponentTypeIncludesParent(rows.ComponentType),
                            RhinoReason.Unsupported, rows.ComponentType)
                        .Map(_ => Optional(rows.Document.Manifest.FindName<T>(byName.Name, Guid.Empty))))
            .Bind(found => found.Filter(row => includeDeleted || !row.IsDeleted)
                .ToFin(Fault.Of(RhinoReason.Missing, (address, table.ComponentType)))));

    public static IEqualityComparer<string> Names<T>() where T : ModelComponent
        => Names(ModelComponent.ModelComponentTypeIgnoresCase(ManifestTable.GetModelComponentTypeFromGenericType<T>()));

    private static EqualityComparer<string> Names(bool ignoresCase)
        => EqualityComparer<string>.Create(
            (left, right) => string.Equals(left, right, StringComparison.Ordinal) || new NameHash(left, Guid.Empty, ignoresCase) == new NameHash(right, Guid.Empty, ignoresCase),
            name => new NameHash(name, Guid.Empty, ignoresCase).GetHashCode());

    // --- [PLANS]

    public static Fin<Seq<RowPlan<TRow, TSpec>>> Plan<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Option<Prune> prune)
        => from wanted in Conversions.Unique(specs, key, names)
           let held = rows.ToLookup(rowKey, names)
           let keys = wanted.Map(key).ToHashSet(names)
           select (wanted.Map(spec => toSeq(held[key(spec)]).Head.Match<RowPlan<TRow, TSpec>>(
                   Some: row => new RowPlan<TRow, TSpec>.Change(row, spec),
                   None: () => new RowPlan<TRow, TSpec>.Create(spec)))
               + prune.ToSeq().Bind(removal => toSeq(held).Bind(named => toSeq(named.Skip(keys.Contains(named.Key) ? 1 : 0)))
                   .Map<RowPlan<TRow, TSpec>>(row => new RowPlan<TRow, TSpec>.Remove(row, removal)))).Strict();

    internal static IO<Committed<RowChanges>> Commit(RhinoDoc doc, string name, RedrawPolicy redraw, IO<Seq<IO<RowChanges>>> plan)
        => plan.Bind(steps => steps.IsEmpty
            ? IO.pure(new Committed<RowChanges>(new RowChanges(), None))
            : Commits.Commit(doc, name, redraw, steps.MapM(static step => step).Map(RowChanges.All))).OnUiThread();
}
