using QuikGraph;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record PlannedMember {
    public Seq<Step<ObjectAttributes>> Attributes { get; init; }

    public sealed record Shape(GeometryBase Geometry) : PlannedMember;

    public sealed record Instance(string Definition, Transform Xform) : PlannedMember;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record PlannedDefinition(DefinitionMetadata Metadata) {
    internal Seq<string> Nested
        => this switch {
            Embedded embedded => embedded.Members.Choose(static member => member switch {
                PlannedMember.Instance { Definition: var nested } => Some(nested),
                PlannedMember.Shape => None,
            }),
            FromFile => [],
        };

    public sealed record Embedded(DefinitionMetadata Metadata, Point3d BasePoint, Seq<PlannedMember> Members) : PlannedDefinition(Metadata);

    public sealed record FromFile(DefinitionMetadata Metadata, FilePath Path) : PlannedDefinition(Metadata) {
        public InstanceDefinitionUpdateType Update { get; init; } = InstanceDefinitionUpdateType.Linked;

        public InstanceDefinitionLayerStyle Layers { get; init; } = InstanceDefinitionLayerStyle.Reference;

        public bool SkipNested { get; init; }

        public PathStyle Paths { get; init; } = PathStyle.Absolute;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plans {

    // --- [PROGRAMS]

    public static IO<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>> Plan(RhinoDoc doc, Seq<PlannedDefinition> definitions, Option<Prune> prune = default)
        => Planned(doc, definitions, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict());

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<PlannedDefinition> definitions, Option<Prune> prune = default)
        => Planned(doc, definitions, prune).Bind(static edits => edits.MapM(static edit => edit.Write)).Map(RowChanges.All).OnMainThread;

    private static IO<Seq<(RowPlan<InstanceDefinition, PlannedDefinition> Step, IO<RowChanges> Write)>> Planned(RhinoDoc doc, Seq<PlannedDefinition> planned, Option<Prune> prune)
        => from rows in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static row => !row.IsReference).Strict())
           from steps in IO.lift(
               from unique in Conversions.Unique(planned, static spec => spec.Metadata.Name, StringComparer.OrdinalIgnoreCase)
               from ordered in Ordered(unique)
               from matched in RowPlan.Of(rows, ordered, static row => row.Name, static spec => spec.Metadata.Name, StringComparer.OrdinalIgnoreCase, prune)
               select matched)
           from nesting in DefinitionGraph.Read(doc)
           from written in steps.MapM(step => Pending(doc, step).Map(write => write.Map(held => (Step: step, Write: held))))
           let placed = planned.Bind(static spec => spec.Nested).ToHashSet(StringComparer.OrdinalIgnoreCase)
           let stale = toHashMap(steps.Choose(step => step switch {
               RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove when !placed.Contains(remove.Row.Name) => Some((remove.Row.Id, remove)),
               RowPlan<InstanceDefinition, PlannedDefinition>.Remove or RowPlan<InstanceDefinition, PlannedDefinition>.Create
                   or RowPlan<InstanceDefinition, PlannedDefinition>.Change or RowPlan<InstanceDefinition, PlannedDefinition>.Order => None,
           }))
           let rewritten = prune == Some(Prune.Purge)
               ? HashSet<Guid>()
               : toHashSet(steps.Choose(static step => step switch {
                   RowPlan<InstanceDefinition, PlannedDefinition>.Change { Row: var row, Spec: PlannedDefinition.Embedded } => Some(row.Id),
                   RowPlan<InstanceDefinition, PlannedDefinition>.Change or RowPlan<InstanceDefinition, PlannedDefinition>.Create
                       or RowPlan<InstanceDefinition, PlannedDefinition>.Remove or RowPlan<InstanceDefinition, PlannedDefinition>.Order => None,
               }))
           let removed = nesting.Removable(toHashSet(stale.Keys), rewritten).Choose(stale.Find)
               .Map(remove => (Step: (RowPlan<InstanceDefinition, PlannedDefinition>)remove, Write: Removed(doc, remove).Map(static row => new RowChanges { Removed = [row] })))
           select (written.Somes() + removed).Strict();

    private static IO<Option<IO<RowChanges>>> Pending(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition> step)
        => step switch {
            RowPlan<InstanceDefinition, PlannedDefinition>.Create { Spec: var spec } =>
                IO.pure(Some(Written(doc, spec, Put(doc, None, spec)).Map(static row => new RowChanges { Created = [row] }))),
            RowPlan<InstanceDefinition, PlannedDefinition>.Change { Row: var row, Spec: var spec } =>
                from stored in Stored(doc.InstanceDefinitions, row, spec)
                from metadata in IO.lift(() => DefinitionMetadata.Of(row))
                select Conversions.Present(!stored || metadata != spec.Metadata, Written(doc, spec, Changed(doc, row, spec, stored)).Map(static changed => new RowChanges { Changed = [changed] })),
            RowPlan<InstanceDefinition, PlannedDefinition>.Remove or RowPlan<InstanceDefinition, PlannedDefinition>.Order => IO.pure(Option<IO<RowChanges>>.None),
        };

    // --- [ORDER]

    private static Fin<Seq<PlannedDefinition>> Ordered(Seq<PlannedDefinition> planned) {
        ILookup<string, PlannedDefinition> parents = planned.Bind(static row => row.Nested.Map(nested => (Nested: nested, Parent: row)))
            .ToLookup(static pair => pair.Nested, static pair => pair.Parent, StringComparer.OrdinalIgnoreCase);
        return planned.ToBidirectionalGraph(row => parents[row.Metadata.Name].Select(parent => new SEquatableEdge<PlannedDefinition>(row, parent)), allowParallelEdges: false)
            .SourceFirst(static cycle => Fault.Of(RhinoReason.Repeated, cycle.Map(static row => row.Metadata.Name).Strict()));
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
        => (planned, Linked: live.Filter(static row => row.IsLinkedType)) switch {
            (PlannedDefinition.Embedded embedded, var linked) =>
                (from freed in linked.Traverse(row => Products.Accepted(() => doc.InstanceDefinitions.DestroySourceArchive(row, quiet: true))).As()
                 from members in embedded.Members.Map((member, index) => Owned(doc, member, index)).MapM(static owned => owned)
                 from added in Products.Accepted(() => doc.InstanceDefinitions.Add(
                     embedded.Metadata.Name, Conversions.Unset(embedded.Metadata.Description), Conversions.Unset(embedded.Metadata.Url), Conversions.Unset(embedded.Metadata.UrlDescription),
                     embedded.BasePoint, members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), live.IsSome) >= 0)
                 select unit).Bracket(),
            (PlannedDefinition.FromFile source, var linked) => linked.Match(
                Some: row =>
                    from relinked in Links.Relink(doc, row, source.Path, source.Update, source.Layers, source.Paths)
                    from skipped in IO.lift(() => { row.SkipNestedLinkedDefinitions = source.SkipNested; })
                    from reloaded in Products.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(row))
                    select reloaded,
                None: () => Created(doc, source, live.IsSome ? InstanceDefinitionNameConflictResolution.Redefine : InstanceDefinitionNameConflictResolution.KeepCurrent)),
        };

    private static IO<Unit> Created(RhinoDoc doc, PlannedDefinition.FromFile source, InstanceDefinitionNameConflictResolution conflict)
        => from index in IO.lift(() => Conversions.Required(Conversions.Present(doc.InstanceDefinitions.CreateFromFile(
               source.Path.To(), source.Metadata.Name, Conversions.Unset(source.Metadata.Description), Conversions.Unset(source.Metadata.Url), Conversions.Unset(source.Metadata.UrlDescription),
               source.Update, source.Layers, conflict, source.SkipNested)), subject: source.Path))
           from made in IO.lift(Conversions.Required(doc.InstanceDefinitions[index], subject: source.Path))
           from named in IO.lift(Fault.Unless(string.Equals(made.Name, source.Metadata.Name, StringComparison.OrdinalIgnoreCase), RhinoReason.Taken, (source.Path, made.Name)))
           from relative in when(source.Paths == PathStyle.Relative, Links.Relink(doc, made, source.Path, source.Update, source.Layers, source.Paths)).As()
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
        => planned switch {
            PlannedDefinition.Embedded embedded =>
                from comparable in IO.lift(() => !live.IsLinkedType && live.ObjectCount == embedded.Members.Count)
                from pairs in IO.lift(() => comparable ? embedded.Members.Zip(Conversions.Rows(live.GetObjects())) : [])
                from same in pairs.FoldM(comparable, (held, pair) => held ? Same(table, pair.First, embedded.BasePoint, pair.Second) : IO.pure(value: false))
                select same,
            PlannedDefinition.FromFile source => IO.lift(() =>
                live.UpdateType == source.Update
                && string.Equals(live.SourceArchive, source.Path.To(), StringComparison.Ordinal)
                && (source.Update is not InstanceDefinitionUpdateType.Linked || live.LayerStyle == source.Layers)
                && live.SkipNestedLinkedDefinitions == source.SkipNested
                && (source.Paths == PathStyle.Absolute || PathStyle.Of(live) == source.Paths)
                && !live.ArchiveFileStatus.Outdated),
        };

    private static IO<bool> Same(InstanceDefinitionTable table, PlannedMember planned, Point3d basePoint, RhinoObject stored)
        => EditStage.Held(stored.Attributes, planned.Attributes)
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
        => member switch {
            PlannedMember.Shape { Geometry: var geometry } => IO.pure(geometry),
            PlannedMember.Instance nested => Conversions.Required(table.Find(nested.Definition), index, nested.Definition)
                .Map(found => use(() => new InstanceReferenceGeometry(found.Id, nested.Xform)).Map(static GeometryBase (made) => made)),
        };

    private static IO<(GeometryBase Geometry, ObjectAttributes Attributes)> Owned(RhinoDoc doc, PlannedMember member, int index)
        => from shape in IO.lift(() => Shaped(doc.InstanceDefinitions, member, index))
           from geometry in shape
           from defaults in use(doc.CreateDefaultAttributes)
           from attributes in EditStage.InPlace<ObjectAttributes>().Apply(defaults, member.Attributes)
           select (geometry, attributes);
}
