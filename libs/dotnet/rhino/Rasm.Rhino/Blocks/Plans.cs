using LanguageExt.ClassInstances;
using QuikGraph;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.Rhino.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[Union(MapMethods = SwitchMapMethodsGeneration.None, ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PlannedMember {
    public Seq<RowEdit<ObjectAttributes>> Attributes { get; init; }

    public sealed record Shape(GeometryBase Geometry) : PlannedMember;

    public sealed record Instance(string Definition, Transform Xform) : PlannedMember;
}

public sealed record PlannedDefinition(DefinitionMetadata Metadata, Point3d BasePoint, Seq<PlannedMember> Members) {
    internal Seq<string> Nested => Members.Choose(static member => member is PlannedMember.Instance nested ? Some(nested.Definition) : None);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plans {

    // --- [PROGRAMS]

    private sealed record DefinitionEdit(RowPlan<InstanceDefinition, PlannedDefinition> Step, IO<Unit> Write);

    public static IO<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>> Plan(RhinoDoc doc, Seq<PlannedDefinition> planned, Prune prune) =>
        Planned(doc, planned, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict());

    public static IO<Committed<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>>> Reconcile(RhinoDoc doc, Seq<PlannedDefinition> planned, Prune prune, RedrawPolicy redraw) =>
        Commits.Commit(doc, $"{nameof(Reconcile)} {nameof(ModelComponentType.InstanceDefinition)}", redraw,
            from edits in Planned(doc, planned, prune)
            from written in edits.TraverseM(static edit => edit.Write).As()
            select edits.Map(static edit => edit.Step).Strict());

    private static IO<Seq<DefinitionEdit>> Planned(RhinoDoc doc, Seq<PlannedDefinition> planned, Prune prune) =>
        from rows in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static row => !row.IsReference).Strict())
        from steps in IO.lift(Rows.Plan(rows, planned, static row => row.Name, static spec => spec.Metadata.Name, StringComparer.OrdinalIgnoreCase, prune, Some(Ordered)))
        from nesting in DefinitionGraph.Read(doc)
        from written in steps.Choose(step => step.Wanted.Map(spec => Written(doc, step, spec))).TraverseM(static edit => edit).As()
        let placed = planned.Bind(static spec => spec.Nested).ToHashSet(StringComparer.OrdinalIgnoreCase)
        let stale = toHashMap(steps.Choose(step => step is RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove && !placed.Contains(remove.Row.Name) ? Some((remove.Row.Id, remove)) : None))
        let rewritten = prune == Prune.Purge ? HashSet<Guid>() : toHashSet(steps.Choose(static step => step.Wanted.Bind(_ => step.Existing)).Map(static row => row.Id))
        let removed = nesting.Removable(toHashSet(stale.Keys), rewritten).Choose(stale.Find).Map(remove => new DefinitionEdit(remove, Removed(doc.InstanceDefinitions, remove)))
        select (written.Somes() + removed).Strict();

    // --- [ORDER]

    private static Fin<Seq<PlannedDefinition>> Ordered(Seq<PlannedDefinition> planned) =>
        toHashMap<EqStringOrdinalIgnoreCase, string, PlannedDefinition>(planned.Map(static row => (row.Metadata.Name, row))) switch {
            var byName => planned.Map(static row => row.Metadata.Name)
                .ToBidirectionalGraph(name => byName.Find(name).ToSeq().Bind(static row => row.Nested)
                    .Choose(nested => byName.Find(nested).Map(found => new SEquatableEdge<string>(found.Metadata.Name, name))), allowParallelEdges: false)
                .ToArrayBidirectionalGraph().Condensed.SourceFirst
                .Map(order => order.Choose(byName.Find).Strict()),
        };

    // --- [CHANGES]

    private static IO<Option<DefinitionEdit>> Written(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition> step, PlannedDefinition planned) =>
        step.Existing.Match(
            Some: live =>
                from stored in Stored(doc.InstanceDefinitions, live, planned)
                from metadata in IO.lift(() => DefinitionMetadata.Of(live))
                select Conversions.Present(!stored || metadata != planned.Metadata, new DefinitionEdit(step, Changed(doc, live, planned, stored))),
            None: () => IO.pure(Some(new DefinitionEdit(step, Added(doc, planned, overrideExisting: false)))));

    private static IO<Unit> Changed(RhinoDoc doc, InstanceDefinition live, PlannedDefinition planned, bool stored) =>
        from added in unless(stored, Added(doc, planned, overrideExisting: true)).As()
        from metadata in IO.lift(() => DefinitionMetadata.Of(live))
        from named in when(metadata != planned.Metadata, Products.Accepted(() => doc.InstanceDefinitions.Modify(
            live, planned.Metadata.Name, Conversions.Unset(planned.Metadata.Description), planned.Metadata.Url, planned.Metadata.UrlTag, quiet: true))).As()
        select unit;

    private static IO<Unit> Added(RhinoDoc doc, PlannedDefinition planned, bool overrideExisting) =>
        (from members in planned.Members.Map((member, index) => Owned(doc, member, index)).TraverseM(static owned => owned).As()
         from added in Products.Accepted(() => doc.InstanceDefinitions.Add(
             planned.Metadata.Name, Conversions.Unset(planned.Metadata.Description), planned.Metadata.Url, planned.Metadata.UrlTag, planned.BasePoint,
             members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), overrideExisting) >= 0)
         select unit).Bracket();

    private static IO<bool> Stored(InstanceDefinitionTable table, InstanceDefinition live, PlannedDefinition planned) =>
        IO.lift(() => Conversions.Rows(live.GetObjects())).Bind(held => planned.Members.Zip(held).FoldM(
            held.Count == planned.Members.Count,
            (same, pair) => same ? Same(table, pair.First, planned.BasePoint, pair.Second) : IO.pure(value: false)).As());

    private static IO<bool> Same(InstanceDefinitionTable table, PlannedMember planned, Point3d basePoint, RhinoObject stored) =>
        Shaped(table, planned, None).Match(
            Succ: shape =>
                (from geometry in shape
                 from placed in use(() => geometry.DuplicateShallow())
                 from moved in Products.Accepted(() => placed.Translate(Point3d.Origin - basePoint))
                 select GeometryBase.GeometryEquals(placed, stored.Geometry) && Rows.Satisfied(planned.Attributes, stored.Attributes)).Bracket(),
            Fail: static _ => IO.pure(value: false));

    private static IO<Unit> Removed(InstanceDefinitionTable table, RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove) =>
        Products.Accepted(() => remove.Prune == Prune.Purge
            ? table.Purge(remove.Row.Index)
            : table.Delete(remove.Row.Index, deleteReferences: false, quiet: true));

    // --- [MEMBERS]

    private static Fin<IO<GeometryBase>> Shaped(InstanceDefinitionTable table, PlannedMember member, Option<int> index) =>
        member.Switch(
            (Table: table, Index: index),
            shape: static Fin<IO<GeometryBase>> (_, shape) => IO.pure(shape.Geometry),
            instance: static Fin<IO<GeometryBase>> (state, nested) => Conversions.Required(state.Table.Find(nested.Definition), state.Index, nested.Definition)
                .Map(found => use(() => new InstanceReferenceGeometry(found.Id, nested.Xform)).Map(GeometryBase (made) => made)));

    private static IO<(GeometryBase Geometry, ObjectAttributes Attributes)> Owned(RhinoDoc doc, PlannedMember member, int index) =>
        from shape in IO.lift(() => Shaped(doc.InstanceDefinitions, member, index))
        from geometry in shape
        from defaults in use(doc.CreateDefaultAttributes)
        from attributes in Edits.Apply(Stages.InPlace<ObjectAttributes>(), defaults, member.Attributes.Map(static edit => edit.Write))
        select (geometry, attributes);
}
