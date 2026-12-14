using QuikGraph;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None, ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PlannedMember {
    public Seq<Step<ObjectAttributes>> Attributes { get; init; }

    public sealed record Shape(GeometryBase Geometry) : PlannedMember;

    public sealed record Instance(string Definition, Transform Xform) : PlannedMember;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None, ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PlannedDefinition {
    public abstract DefinitionMetadata Metadata { get; init; }

    internal Seq<string> Nested
        => Switch(
            embedded: static embedded => embedded.Members.Choose(static member => member is PlannedMember.Instance nested ? Some(nested.Definition) : None),
            linked: static _ => Seq<string>());

    public sealed record Embedded(DefinitionMetadata Metadata, Point3d BasePoint, Seq<PlannedMember> Members) : PlannedDefinition;

    public sealed record Linked(DefinitionMetadata Metadata, InputPath Path) : PlannedDefinition {
        public InstanceDefinitionUpdateType UpdateType { get; init; } = InstanceDefinitionUpdateType.Linked;

        public InstanceDefinitionLayerStyle LayerStyle { get; init; } = InstanceDefinitionLayerStyle.Reference;

        public bool SkipNested { get; init; }

        public PathStyle Paths { get; init; } = PathStyle.Absolute;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plans {

    // --- [PROGRAMS]

    public static IO<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>> Plan(RhinoDoc doc, Seq<PlannedDefinition> planned, Option<Prune> prune)
        => Planned(doc, planned, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict());

    public static IO<Committed<RowChanges>> Reconcile(RhinoDoc doc, Seq<PlannedDefinition> planned, Option<Prune> prune, RedrawPolicy redraw)
        => Rows.Commit(doc, $"{nameof(Reconcile)} {nameof(ModelComponentType.InstanceDefinition)}", redraw,
            Planned(doc, planned, prune).Map(static edits => edits.Map(static edit => edit.Write).Strict()));

    private static IO<Seq<(RowPlan<InstanceDefinition, PlannedDefinition> Step, IO<RowChanges> Write)>> Planned(RhinoDoc doc, Seq<PlannedDefinition> planned, Option<Prune> prune)
        => from rows in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static row => !row.IsReference).Strict())
           from steps in IO.lift(
               from unique in Conversions.Unique(planned, static spec => spec.Metadata.Name, StringComparer.OrdinalIgnoreCase)
               from ordered in Ordered(unique)
               from matched in Rows.Plan(rows, ordered, static row => row.Name, static spec => spec.Metadata.Name, StringComparer.OrdinalIgnoreCase, prune)
               select matched)
           from nesting in DefinitionGraph.Read(doc)
           from written in steps.MapM(step => Pending(doc, step).Map(write => write.Map(held => (Step: step, Write: held))))
           let placed = planned.Bind(static spec => spec.Nested).ToHashSet(StringComparer.OrdinalIgnoreCase)
           let stale = toHashMap(steps.Choose(step => step is RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove && !placed.Contains(remove.Row.Name) ? Some((remove.Row.Id, remove)) : None))
           let rewritten = prune == Some(Prune.Purge)
               ? HashSet<Guid>()
               : toHashSet(steps.Choose(static step => step is RowPlan<InstanceDefinition, PlannedDefinition>.Change { Spec: PlannedDefinition.Embedded } change ? Some(change.Row.Id) : None))
           let removed = nesting.Removable(toHashSet(stale.Keys), rewritten).Choose(stale.Find)
               .Map(remove => (Step: (RowPlan<InstanceDefinition, PlannedDefinition>)remove, Write: Removed(doc, remove).Map(static row => new RowChanges { Removed = [row] })))
           select (written.Somes() + removed).Strict();

    private static IO<Option<IO<RowChanges>>> Pending(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition> step)
        => step.Switch(
            doc,
            create: static (document, create) => IO.pure(Some(Written(document, create.Spec, Put(document, None, create.Spec)).Map(static row => new RowChanges { Created = [row] }))),
            change: static (document, change) =>
                from stored in Stored(document.InstanceDefinitions, change.Row, change.Spec)
                from metadata in IO.lift(() => DefinitionMetadata.Of(change.Row))
                select Conversions.Present(!stored || metadata != change.Spec.Metadata,
                    Written(document, change.Spec, Changed(document, change.Row, change.Spec, stored)).Map(static row => new RowChanges { Changed = [row] })),
            remove: static (_, _) => IO.pure(Option<IO<RowChanges>>.None),
            order: static (_, _) => IO.pure(Option<IO<RowChanges>>.None));

    // --- [ORDER]

    private static Fin<Seq<PlannedDefinition>> Ordered(Seq<PlannedDefinition> planned) {
        ILookup<string, string> parents = (from row in planned
                                           from nested in row.Nested
                                           select (Nested: nested, Parent: row.Metadata.Name)).ToLookup(static pair => pair.Nested, static pair => pair.Parent, StringComparer.OrdinalIgnoreCase);
        HashMap<string, PlannedDefinition> named = toHashMap(planned.Map(static row => (row.Metadata.Name, row)));
        return planned.Map(static row => row.Metadata.Name)
            .ToBidirectionalGraph(name => parents[name].Select(parent => new SEquatableEdge<string>(name, parent)), allowParallelEdges: false).SourceFirst
            .Map(order => order.Map(name => named[name]).Strict());
    }

    // --- [CHANGES]

    private static IO<ComponentIdentity> Written(RhinoDoc doc, PlannedDefinition planned, IO<Unit> write)
        => write.Bind(_ => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(planned.Metadata.Name), subject: planned.Metadata.Name).Map(ComponentIdentity.Of)));

    private static IO<Unit> Changed(RhinoDoc doc, InstanceDefinition live, PlannedDefinition planned, bool stored)
        => from written in unless(stored, Put(doc, Some(live), planned)).As()
           from held in IO.lift(Conversions.Required(doc.InstanceDefinitions.Find(planned.Metadata.Name), subject: planned.Metadata.Name))
           from metadata in IO.lift(() => DefinitionMetadata.Of(held))
           from named in when(metadata != planned.Metadata, Products.Accepted(() => doc.InstanceDefinitions.Modify(
               held, planned.Metadata.Name, Conversions.Unset(planned.Metadata.Description), Conversions.Unset(planned.Metadata.Url), Conversions.Unset(planned.Metadata.UrlDescription), quiet: true))).As()
           select unit;

    private static IO<Unit> Put(RhinoDoc doc, Option<InstanceDefinition> live, PlannedDefinition planned)
        => planned.Switch(
            (Document: doc, Live: live, Linked: live.Filter(static row => row.IsLinkedType)),
            embedded: static (state, embedded) =>
                (from freed in state.Linked.Traverse(row => Products.Accepted(() => state.Document.InstanceDefinitions.DestroySourceArchive(row, quiet: true))).As()
                 from members in embedded.Members.Map((member, index) => Owned(state.Document, member, index)).MapM(static owned => owned)
                 from added in Products.Accepted(() => state.Document.InstanceDefinitions.Add(
                     embedded.Metadata.Name, Conversions.Unset(embedded.Metadata.Description), Conversions.Unset(embedded.Metadata.Url), Conversions.Unset(embedded.Metadata.UrlDescription), embedded.BasePoint,
                     members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), state.Live.IsSome) >= 0)
                 select unit).Bracket(),
            linked: static (state, linked) => state.Linked.Match(
                Some: row =>
                    from relinked in Links.Relink(state.Document, row, linked.Path, linked.UpdateType, linked.LayerStyle, linked.Paths)
                    from skipped in IO.lift(() => { row.SkipNestedLinkedDefinitions = linked.SkipNested; })
                    from reloaded in Products.Accepted(() => state.Document.InstanceDefinitions.RefreshLinkedBlock(row))
                    select reloaded,
                None: () => Created(state.Document, linked, state.Live.IsSome ? InstanceDefinitionNameConflictResolution.Redefine : InstanceDefinitionNameConflictResolution.KeepCurrent)));

    private static IO<Unit> Created(RhinoDoc doc, PlannedDefinition.Linked linked, InstanceDefinitionNameConflictResolution conflict)
        => from index in IO.lift(() => Conversions.Required(Conversions.Present(doc.InstanceDefinitions.CreateFromFile(
            linked.Path, linked.Metadata.Name, Conversions.Unset(linked.Metadata.Description), Conversions.Unset(linked.Metadata.Url), Conversions.Unset(linked.Metadata.UrlDescription),
            linked.UpdateType, linked.LayerStyle, conflict, linked.SkipNested)), subject: linked.Path))
           from made in IO.lift(Conversions.Required(doc.InstanceDefinitions[index], subject: linked.Path))
           from named in IO.lift(Fault.Unless(string.Equals(made.Name, linked.Metadata.Name, StringComparison.OrdinalIgnoreCase), RhinoReason.Taken, (linked.Path, made.Name)))
           from relative in when(linked.Paths == PathStyle.Relative, Links.Relink(doc, made, linked.Path, linked.UpdateType, linked.LayerStyle, linked.Paths)).As()
           select unit;

    private static IO<ComponentIdentity> Removed(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove)
        => from held in IO.lift(() => ComponentIdentity.Of(remove.Row))
           from removed in Products.Accepted(() => remove.Prune.Switch(
               (Table: doc.InstanceDefinitions, remove.Row.Index),
               delete: static state => state.Table.Delete(state.Index, deleteReferences: false, quiet: true),
               purge: static state => state.Table.Purge(state.Index)))
           select held;

    // --- [COMPARISON]

    private static IO<bool> Stored(InstanceDefinitionTable table, InstanceDefinition live, PlannedDefinition planned)
        => planned.Switch(
            (Table: table, Live: live),
            embedded: static (state, embedded) =>
                from comparable in IO.lift(() => !state.Live.IsLinkedType && state.Live.ObjectCount == embedded.Members.Count)
                from pairs in IO.lift(() => comparable ? embedded.Members.Zip(Conversions.Rows(state.Live.GetObjects())) : [])
                from same in pairs.FoldM(comparable, (held, pair) => held ? Same(state.Table, pair.First, embedded.BasePoint, pair.Second) : IO.pure(value: false))
                select same,
            linked: static (state, linked) => IO.lift(() =>
                state.Live.UpdateType == linked.UpdateType
                && string.Equals(state.Live.SourceArchive, linked.Path, StringComparison.Ordinal)
                && (linked.UpdateType is not InstanceDefinitionUpdateType.Linked || state.Live.LayerStyle == linked.LayerStyle)
                && state.Live.SkipNestedLinkedDefinitions == linked.SkipNested
                && (linked.Paths == PathStyle.Absolute || PathStyle.Of(state.Live) == linked.Paths)
                && !state.Live.ArchiveFileStatus.Outdated));

    private static IO<bool> Same(InstanceDefinitionTable table, PlannedMember planned, Point3d basePoint, RhinoObject stored)
        => Edits.Held(stored.Attributes, planned.Attributes)
            ? Shaped(table, planned, None).Match(
                Succ: shape =>
                    (from geometry in shape
                     from placed in basePoint == Point3d.Origin ? IO.pure(geometry) : use(() => geometry.DuplicateShallow())
                     from moved in unless(ReferenceEquals(placed, geometry), Products.Accepted(() => placed.Translate(Point3d.Origin - basePoint))).As()
                     select GeometryBase.GeometryEquals(placed, stored.Geometry)).Bracket(),
                Fail: static _ => IO.pure(value: false))
            : IO.pure(value: false);

    // --- [MEMBERS]

    private static Fin<IO<GeometryBase>> Shaped(InstanceDefinitionTable table, PlannedMember member, Option<int> index)
        => member.Switch(
            (Table: table, Index: index),
            shape: static Fin<IO<GeometryBase>> (_, shape) => IO.pure(shape.Geometry),
            instance: static Fin<IO<GeometryBase>> (state, nested) => Conversions.Required(state.Table.Find(nested.Definition), state.Index, nested.Definition)
                .Map(found => use(() => new InstanceReferenceGeometry(found.Id, nested.Xform)).Map(static GeometryBase (made) => made)));

    private static IO<(GeometryBase Geometry, ObjectAttributes Attributes)> Owned(RhinoDoc doc, PlannedMember member, int index)
        => from shape in IO.lift(() => Shaped(doc.InstanceDefinitions, member, index))
           from geometry in shape
           from defaults in use(doc.CreateDefaultAttributes)
           from attributes in Edits.Apply(Stage.InPlace<ObjectAttributes>(), defaults, member.Attributes)
           select (geometry, attributes);
}
