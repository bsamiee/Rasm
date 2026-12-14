using LanguageExt.ClassInstances;
using QuikGraph;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None, ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PlannedMember {
    public Seq<RowEdit<ObjectAttributes>> Attributes { get; init; }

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

        public bool Relative { get; init; }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plans {

    // --- [PROGRAMS]

    private sealed record DefinitionEdit(RowPlan<InstanceDefinition, PlannedDefinition> Step, IO<Unit> Write);

    public static IO<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>> Plan(RhinoDoc doc, Seq<PlannedDefinition> planned, Prune prune)
        => Planned(doc, planned, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict());

    public static IO<Committed<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>>> Reconcile(RhinoDoc doc, Seq<PlannedDefinition> planned, Prune prune, RedrawPolicy redraw)
        => Commits.Commit(doc, $"{nameof(Reconcile)} {nameof(ModelComponentType.InstanceDefinition)}", redraw,
            from edits in Planned(doc, planned, prune)
            from written in edits.TraverseM(static edit => edit.Write).As()
            select edits.Map(static edit => edit.Step).Strict());

    private static IO<Seq<DefinitionEdit>> Planned(RhinoDoc doc, Seq<PlannedDefinition> planned, Prune prune)
        => from rows in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static row => !row.IsReference).Strict())
           from steps in IO.lift(Rows.Plan(
               rows, planned, static row => row.Name, static spec => spec.Metadata.Name, StringComparer.OrdinalIgnoreCase, prune,
               Some<Func<RhinoDoc, InstanceDefinition, bool>>(static (document, row) => document.InstanceDefinitions.Purge(row.Index)), Some(Ordered)))
           from nesting in DefinitionGraph.Read(doc)
           from written in steps.Choose(step => step.Wanted.Map(spec => Written(doc, step, spec))).TraverseM(static edit => edit).As()
           let placed = planned.Bind(static spec => spec.Nested).ToHashSet(StringComparer.OrdinalIgnoreCase)
           let stale = toHashMap(steps.Choose(step => step is RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove && !placed.Contains(remove.Row.Name) ? Some((remove.Row.Id, remove)) : None))
           let rewritten = prune == Prune.Purge ? HashSet<Guid>() : toHashSet(steps.Choose(static step => step.Wanted.Filter(static spec => spec is PlannedDefinition.Embedded).Bind(_ => step.Existing)).Map(static row => row.Id))
           let removed = nesting.Removable(toHashSet(stale.Keys), rewritten).Choose(stale.Find).Map(remove => new DefinitionEdit(remove, Removed(doc, remove)))
           select (written.Somes() + removed).Strict();

    // --- [ORDER]

    private static Fin<Seq<PlannedDefinition>> Ordered(Seq<PlannedDefinition> planned) {
        HashMap<EqStringOrdinalIgnoreCase, string, PlannedDefinition> byName = toHashMap<EqStringOrdinalIgnoreCase, string, PlannedDefinition>(planned.Map(static row => (row.Metadata.Name, row)));
        ILookup<string, SEquatableEdge<string>> dependents = (from row in planned
                                                              from nested in row.Nested
                                                              from found in byName.Find(nested).ToSeq()
                                                              select new SEquatableEdge<string>(found.Metadata.Name, row.Metadata.Name)).ToLookup(static edge => edge.Source, StringComparer.Ordinal);
        return planned.Map(static row => row.Metadata.Name).ToBidirectionalGraph(name => dependents[name], allowParallelEdges: false).Condensed.SourceFirst
            .Map(order => order.Choose(byName.Find).Strict());
    }

    // --- [CHANGES]

    private static IO<Option<DefinitionEdit>> Written(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition> step, PlannedDefinition planned)
        => step.Existing.Match(
            Some: live =>
                from stored in Stored(doc.InstanceDefinitions, live, planned)
                from metadata in IO.lift(() => DefinitionMetadata.Of(live))
                select Conversions.Present(!stored || metadata != planned.Metadata, new DefinitionEdit(step, Changed(doc, live, planned, stored))),
            None: () => IO.pure(Some(new DefinitionEdit(step, Put(doc, None, planned)))));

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
                 from members in embedded.Members.Map((member, index) => Owned(state.Document, member, index)).TraverseM(static owned => owned).As()
                 from added in Products.Accepted(() => state.Document.InstanceDefinitions.Add(
                     embedded.Metadata.Name, Conversions.Unset(embedded.Metadata.Description), Conversions.Unset(embedded.Metadata.Url), Conversions.Unset(embedded.Metadata.UrlDescription), embedded.BasePoint,
                     members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), state.Live.IsSome) >= 0)
                 select unit).Bracket(),
            linked: static (state, linked) => state.Linked.Match(
                Some: row =>
                    from relinked in Links.Relink(state.Document, row, linked.Path, linked.UpdateType, linked.LayerStyle, linked.Relative)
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
           from relative in when(linked.Relative, Links.Relink(doc, made, linked.Path, linked.UpdateType, linked.LayerStyle, linked.Relative)).As()
           select unit;

    private static IO<Unit> Removed(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove)
        => Products.Accepted(() => remove.Purge.Match(
            Some: purge => purge(doc, remove.Row),
            None: () => doc.InstanceDefinitions.Delete(remove.Row.Index, deleteReferences: false, quiet: true)));

    // --- [COMPARISON]

    private static IO<bool> Stored(InstanceDefinitionTable table, InstanceDefinition live, PlannedDefinition planned)
        => planned.Switch(
            (Table: table, Live: live),
            embedded: static (state, embedded) =>
                from comparable in IO.lift(() => !state.Live.IsLinkedType && state.Live.ObjectCount == embedded.Members.Count)
                from pairs in IO.lift(() => comparable ? embedded.Members.Zip(Conversions.Rows(state.Live.GetObjects())) : [])
                from same in pairs.FoldM(comparable, (held, pair) => held ? Same(state.Table, pair.First, embedded.BasePoint, pair.Second) : IO.pure(value: false)).As()
                select same,
            linked: static (state, linked) => IO.lift(() =>
                state.Live.UpdateType == linked.UpdateType
                && string.Equals(state.Live.SourceArchive, linked.Path, StringComparison.Ordinal)
                && (linked.UpdateType is not InstanceDefinitionUpdateType.Linked || state.Live.LayerStyle == linked.LayerStyle)
                && state.Live.SkipNestedLinkedDefinitions == linked.SkipNested
                && (!linked.Relative || Conversions.Present(state.Live.SourceArchiveRelativePath).IsSome)
                && !state.Live.ArchiveFileStatus.Outdated));

    private static IO<bool> Same(InstanceDefinitionTable table, PlannedMember planned, Point3d basePoint, RhinoObject stored)
        => Rows.Satisfied(planned.Attributes, stored.Attributes)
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
           from attributes in Edits.Apply(Stage.InPlace<ObjectAttributes>(), defaults, member.Attributes.Map(static edit => edit.Write))
           select (geometry, attributes);
}
