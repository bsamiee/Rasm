using System.Collections.Generic;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.Rhino.Document.Tables;

// --- [MODELS] --------------------------------------------------------------------------

[Union]
public abstract partial record ComponentRef<T> {
    public sealed record ById(Guid Id) : ComponentRef<T>;

    public sealed record ByIndex(int Index) : ComponentRef<T>;

    public sealed record ByName(string Name) : ComponentRef<T>;
}

public sealed record ComponentIdentity(Guid Id, ModelComponentType Type) {
    public static ComponentIdentity Of(ModelComponent row) => new(row.Id, row.ComponentType);
}

public sealed record TableKind<T>(
    Func<RhinoDoc, RhinoDocCommonTable<T>> Table,
    Func<T> Fresh,
    Func<T, T> Copy,
    Func<RhinoDoc, T, int> Add,
    Func<RhinoDoc, T, int, bool> Modify,
    Func<RhinoDoc, string> FreeName) where T : ModelComponent {

    // --- [ROWS]

    public Func<RhinoDoc, Seq<T>> Live { get; init; } = doc => Conversions.Rows(Table(doc)).Filter(static row => !row.IsDeleted).Strict();

    public Func<T, string> Key { get; init; } = static row => row.Name;

    public IEqualityComparer<string> Names { get; init; } = Rows.Names<T>();

    public Option<Func<T, T, bool>> Unchanged { get; init; }

    // --- [WRITES]

    public Func<Seq<string>, Fin<Seq<string>>> Arrange { get; init; } = static keys => keys;

    public Func<RhinoDoc, Option<T>, string, Fin<Seq<RowEdit<T>>>> Place { get; init; } = static (_, _, key) =>
        Fault.Unless(ModelComponent.IsValidComponentName(key), RhinoReason.Unqualified, key)
            .Map(_ => Seq(Rows.Set<T, string>(static row => row.Name, static (row, name) => row.Name = name, key)));

    public Option<Action<RhinoDoc, Seq<int>>> Sort { get; init; }

    // --- [REMOVALS]

    public Func<RhinoDoc, Func<T, bool>> InUse { get; init; } = static _ => static _ => false;

    public Func<T, Option<Guid>> Parent { get; init; } = static _ => None;

    public Option<Func<RhinoDoc, T, bool>> Purge { get; init; }
}

public sealed class RowEdit<T> where T : class {
    internal RowEdit(Step<T> write, Option<Func<T, bool>> holds) => (Write, Holds) = (write, holds);

    public Step<T> Write { get; }

    public Option<Func<T, bool>> Holds { get; }
}

public sealed record RowSpec<T>(string Key, Seq<RowEdit<T>> Edits) where T : class;

[Union(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RowPlan<TRow, TSpec> {
    internal Option<TSpec> Wanted => Switch(create: static create => Some(create.Spec), change: static change => Some(change.Spec), remove: static _ => None, order: static _ => None);

    internal Option<TRow> Existing => Switch(create: static _ => None, change: static change => Some(change.Row), remove: static remove => Some(remove.Row), order: static _ => None);

    public sealed record Create(TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Change(TRow Row, TSpec Spec) : RowPlan<TRow, TSpec>;

    public sealed record Remove(TRow Row, Option<Func<RhinoDoc, TRow, bool>> Purge) : RowPlan<TRow, TSpec>;

    public sealed record Order(Seq<string> Keys, Action<RhinoDoc, Seq<int>> Sort) : RowPlan<TRow, TSpec>;
}

public sealed record RowChanges<T>(Seq<T> Written, Seq<ComponentIdentity> Removed) where T : ModelComponent;

[SmartEnum]
public sealed partial class Prune {
    public static readonly Prune Keep = new();
    public static readonly Prune Delete = new();
    public static readonly Prune Purge = new();

    public bool Removes => this != Keep;

    internal Fin<Option<Func<RhinoDoc, T, bool>>> Resolve<T>(Option<Func<RhinoDoc, T, bool>> purge) =>
        Map<Fin<Option<Func<RhinoDoc, T, bool>>>>(
            keep: Fault.Of(RhinoReason.Invalid, nameof(Keep)),
            delete: Option<Func<RhinoDoc, T, bool>>.None,
            purge: purge.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Purge), typeof(T)))).Map(static held => Some(held)));
}

// --- [TABLES] --------------------------------------------------------------------------

public static class TableKinds {
    public static TableKind<SectionStyle> SectionStyles { get; } = new(
        static doc => doc.SectionStyles,
        static () => new SectionStyle(),
        static live => new SectionStyle(live),
        static (doc, row) => doc.SectionStyles.Add(row),
        static (doc, row, index) => doc.SectionStyles.Modify(row, index, quiet: true),
        static doc => doc.SectionStyles.GetUnusedSectionStyleName()) {
        InUse = static _ => static row => row.InUse,
    };

    public static TableKind<Linetype> Linetypes { get; } = new(
        static doc => doc.Linetypes,
        static () => new Linetype(),
        static live => new Linetype(live),
        static (doc, row) => doc.Linetypes.Add(row),
        static (doc, row, index) => doc.Linetypes.Modify(row, index, quiet: true),
        static doc => doc.Linetypes.GetUnusedLinetypeName()) {
        InUse = static doc => row => row.InUse || row.Index == doc.Linetypes.CurrentLinetypeIndex || SectionStyles.Live(doc).Exists(style => style.BoundaryLinetypeIndex == row.Index),
    };

    public static TableKind<DimensionStyle> DimensionStyles { get; } = new(
        static doc => doc.DimStyles,
        static () => new DimensionStyle(),
        static live => live.Duplicate(),
        static (doc, row) => doc.DimStyles.Add(row, reference: false),
        static (doc, row, index) => doc.DimStyles.Modify(row, index, quiet: true),
        static doc => doc.DimStyles.GetUnusedStyleName()) {
        Parent = static row => Conversions.Present(row.ParentId),
        InUse = DimensionStylesInUse,
    };

    public static TableKind<HatchPattern> HatchPatterns { get; } = new(
        static doc => doc.HatchPatterns,
        static () => new HatchPattern(),
        static live => new HatchPattern(live),
        static (doc, row) => doc.HatchPatterns.Add(row),
        static (doc, row, index) => doc.HatchPatterns.Modify(row, index, quiet: true),
        static doc => doc.HatchPatterns.GetUnusedHatchPatternName()) {
        InUse = static doc => row => row.InUse || row.Index == doc.HatchPatterns.CurrentHatchPatternIndex || SectionStyles.Live(doc).Exists(style => style.HatchIndex == row.Index),
    };

    public static TableKind<Markup> Markups { get; } = new(
        static doc => doc.Markups,
        static () => new Markup(),
        static live => new Markup(live),
        static (doc, row) => doc.Markups.Add(row),
        static (doc, row, index) => doc.Markups.Modify(row, index, quiet: true),
        static doc => doc.Markups.GetUnusedMarkupName());

    private static Func<DimensionStyle, bool> DimensionStylesInUse(RhinoDoc doc) =>
        toHashSet(Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            ObjectTypeFilter = ObjectType.Annotation | ObjectType.ClipPlane, HiddenObjects = true, ReferenceObjects = true, IdefObjects = true,
        })).Choose(static user => user switch {
            AnnotationObjectBase annotation => Some(annotation.AnnotationGeometry.DimensionStyleId),
            ClippingPlaneObject plane => Some(plane.ClippingPlaneGeometry.DimensionStyleId),
            _ => Option<Guid>.None,
        })) switch {
            var used => row => used.Contains(row.Id) || row.Index == doc.DimStyles.CurrentIndex || DimensionStyles.Live(doc).Exists(child => child.ParentId == row.Id),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Rows {

    // --- [ADDRESSES]

    public static IO<T> Find<T>(RhinoDocCommonTable<T> table, ComponentRef<T> address, bool includeDeleted = false) where T : ModelComponent =>
        IO.lift(() => address.Switch(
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

    public static IEqualityComparer<string> Names<T>() where T : ModelComponent =>
        EqualityComparer<string>.Create(static (left, right) => NameKey<T>(left) == NameKey<T>(right), static name => NameKey<T>(name).GetHashCode());

    private static NameHash NameKey<T>(string? name) where T : ModelComponent => new(name, Guid.Empty, ManifestTable.GetModelComponentTypeFromGenericType<T>());

    // --- [EDITS]

    public static RowEdit<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : class =>
        new(new Step<T>(row => IO.lift(() => {
            write(row, value);
            return row;
        }), (member, line)), Some<Func<T, bool>>(row => (read(row), value) switch {
            (Color held, Color wanted) => Conversions.Same(held, wanted),
            var (held, wanted) => EqualityComparer<TValue>.Default.Equals(held, wanted),
        }));

    public static RowEdit<T> Write<T>(Func<T, IO<Unit>> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class =>
        new(new Step<T>(row => write(row).Map(_ => row), (member, line)), None);

    public static IO<T> Edit<T>(RhinoDoc doc, TableKind<T> kind, ComponentRef<T> address, Seq<RowEdit<T>> edits) where T : ModelComponent =>
        (from live in Find(kind.Table(doc), address)
         from edited in Edits.Apply(Staged(doc, kind, edits), live, edits.Map(static edit => edit.Write))
         select edited).Bracket();

    public static IO<T> Add<T>(RhinoDoc doc, TableKind<T> kind, Option<string> key, Seq<RowEdit<T>> edits) where T : ModelComponent =>
        (from fresh in use(kind.Fresh)
         from placed in IO.lift(kind.Place(doc, None, key.IfNone(() => kind.FreeName(doc))))
         from staged in Edits.Apply(Stages.InPlace<T>(), fresh, (placed + edits).Map(static edit => edit.Write))
         from index in IO.lift(Conversions.Present(kind.Add(doc, staged)).ToFin(Fault.Of(RhinoReason.Declined, staged.Name)))
         from added in Find(kind.Table(doc), new ComponentRef<T>.ByIndex(index))
         select added).Bracket();

    // --- [STAGES]

    public static Stage<T> Staged<T>(RhinoDoc doc, TableKind<T> kind, Seq<RowEdit<T>> edits) where T : ModelComponent =>
        new(
            Copy: live => use(() => kind.Copy(live)),
            Unchanged: (live, staged) => Satisfied(edits, live) || (edits.ForAll(edit => edit.Holds.ForAll(holds => holds(live))) && kind.Unchanged.Exists(same => same(live, staged))),
            Commit: (live, staged) => Products.Accepted(() => kind.Modify(doc, staged, live.Index)).Map(_ => live));

    internal static bool Satisfied<T>(Seq<RowEdit<T>> edits, T row) where T : class =>
        edits.ForAll(edit => edit.Holds.Exists(holds => holds(row)));

    // --- [PLANS]

    public static Fin<Seq<RowPlan<TRow, TSpec>>> Plan<TRow, TSpec>(
        Seq<TRow> rows, Seq<TSpec> specs, Func<TRow, string> rowKey, Func<TSpec, string> key, IEqualityComparer<string> names, Prune prune,
        Option<Func<RhinoDoc, TRow, bool>> purge = default, Option<Func<Seq<TSpec>, Fin<Seq<TSpec>>>> arrange = default) =>
        from unique in Conversions.Unique(specs, key, names)
        from arranged in arrange.Match(Some: order => order(unique), None: () => unique)
        let held = rows.ToLookup(rowKey, names)
        let wanted = arranged.Map(key).ToHashSet(names)
        from removed in prune.Removes
            ? prune.Resolve(purge).Map(resolved => rows.Filter(row => !wanted.Contains(rowKey(row))).Map<RowPlan<TRow, TSpec>>(row => new RowPlan<TRow, TSpec>.Remove(row, resolved)))
            : Seq<RowPlan<TRow, TSpec>>()
        select arranged.Map(spec => toSeq(held[key(spec)]).Head.Match<RowPlan<TRow, TSpec>>(
                Some: row => new RowPlan<TRow, TSpec>.Change(row, spec),
                None: () => new RowPlan<TRow, TSpec>.Create(spec)))
            + removed;

    public static IO<Seq<RowPlan<T, RowSpec<T>>>> Plan<T>(RhinoDoc doc, TableKind<T> kind, Seq<RowSpec<T>> specs, Prune prune) where T : ModelComponent =>
        from rows in IO.lift(() => kind.Live(doc).Filter(static row => !row.IsReference).Strict())
        from matched in IO.lift(Plan(rows, specs, kind.Key, static spec => spec.Key, kind.Names, prune, kind.Purge, Some(fun((Seq<RowSpec<T>> unique) => Arranged(kind, unique)))))
        let parents = toHashMap(rows.Map(row => (row.Id, kind.Parent(row))))
        let pending = toSeq(matched
            .Filter(step => step is not RowPlan<T, RowSpec<T>>.Change change
                || !kind.Place(doc, Some(change.Row), change.Spec.Key).Exists(placed => Satisfied(placed + change.Spec.Edits, change.Row)))
            .OrderBy(step => step is RowPlan<T, RowSpec<T>>.Remove remove
                ? -LanguageExt.List.unfold(remove.Row.Id, id => parents.Find(id).Bind(static parent => parent).Map(static above => (above, above))).Count()
                : int.MinValue))
        let keys = rows.Map(kind.Key)
        let arranged = matched.Choose(static step => step.Wanted.Map(static spec => spec.Key))
        let order = prune.Removes ? arranged : toSeq(arranged.Union(keys, kind.Names))
        select pending + kind.Sort.Filter(_ => !order.SequenceEqual(keys, kind.Names)).Map<RowPlan<T, RowSpec<T>>>(sort => new RowPlan<T, RowSpec<T>>.Order(order, sort)).ToSeq();

    private static Fin<Seq<RowSpec<T>>> Arranged<T>(TableKind<T> kind, Seq<RowSpec<T>> specs) where T : ModelComponent =>
        specs.ToLookup(static spec => spec.Key, kind.Names) switch {
            var declared => kind.Arrange(specs.Map(static spec => spec.Key)).Map(keys => keys.Map(key => toSeq(declared[key]).Head.IfNone(() => new RowSpec<T>(key, [])))),
        };

    public static IO<RowChanges<T>> Apply<T>(RhinoDoc doc, TableKind<T> kind, Seq<RowPlan<T, RowSpec<T>>> plan) where T : ModelComponent =>
        from used in IO.lift(() => new Lazy<Func<T, bool>>(() => kind.InUse(doc)))
        from applied in plan.TraverseM(step => step.Switch(
            (Document: doc, Kind: kind, Used: used),
            create: static (state, create) => Add(state.Document, state.Kind, Some(create.Spec.Key), create.Spec.Edits).Map(static row => new RowChanges<T>([row], [])),
            change: static (state, change) =>
                from placed in IO.lift(() => state.Kind.Place(state.Document, Some(change.Row), change.Spec.Key))
                from edited in Edit(state.Document, state.Kind, new ComponentRef<T>.ById(change.Row.Id), placed + change.Spec.Edits)
                select new RowChanges<T>([edited], []),
            remove: static (state, remove) =>
                from kept in IO.lift(() => state.Used.Value(remove.Row))
                from gone in kept ? IO.pure(Seq<ComponentIdentity>()) : Deleted(state.Document, state.Kind, remove.Row, remove.Purge).Map(static removed => Seq(removed))
                select new RowChanges<T>([], gone),
            order: static (state, order) => Sorted(state.Document, state.Kind, order.Keys, order.Sort).Map(static _ => new RowChanges<T>([], [])))).As()
        select new RowChanges<T>(applied.Bind(static change => change.Written).Strict(), applied.Bind(static change => change.Removed).Strict());

    public static IO<Committed<Seq<RowPlan<T, RowSpec<T>>>>> Reconcile<T>(RhinoDoc doc, TableKind<T> kind, Seq<RowSpec<T>> specs, Prune prune, RedrawPolicy redraw)
        where T : ModelComponent =>
        Commits.Commit(doc, $"{nameof(Reconcile)} {ManifestTable.GetModelComponentTypeFromGenericType<T>()}", redraw,
            from plan in Plan(doc, kind, specs, prune)
            from applied in Apply(doc, kind, plan)
            select plan);

    public static IO<ComponentIdentity> Remove<T>(RhinoDoc doc, TableKind<T> kind, T row, Prune prune) where T : ModelComponent =>
        from purge in IO.lift(() => prune.Resolve(kind.Purge))
        from unused in IO.lift(Fault.Unless(!kind.InUse(doc)(row), RhinoReason.Taken, kind.Key(row)))
        from removed in Deleted(doc, kind, row, purge)
        select removed;

    private static IO<ComponentIdentity> Deleted<T>(RhinoDoc doc, TableKind<T> kind, T row, Option<Func<RhinoDoc, T, bool>> purge) where T : ModelComponent =>
        from held in IO.lift(() => (Identity: ComponentIdentity.Of(row), Key: kind.Key(row)))
        from removal in IO.lift(() => purge.Match(Some: run => run(doc, row), None: () => kind.Table(doc).Delete(row)))
        from gone in IO.lift(Fault.Unless(removal, RhinoReason.Declined, held.Key))
        select held.Identity;

    private static IO<Unit> Sorted<T>(RhinoDoc doc, TableKind<T> kind, Seq<string> keys, Action<RhinoDoc, Seq<int>> sort) where T : ModelComponent =>
        from rows in IO.lift(() => kind.Live(doc))
        let owned = rows.Filter(static row => !row.IsReference).ToLookup(kind.Key, kind.Names)
        from sorted in IO.lift(() => sort(doc, toSeq(keys.Bind(key => toSeq(owned[key])).UnionBy(rows, static row => row.Id)).Map(static row => row.Index)))
        select sorted;
}
