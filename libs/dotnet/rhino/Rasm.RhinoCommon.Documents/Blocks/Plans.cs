using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PlannedMember {
    public sealed record Shape(GeometryBase Geometry) : PlannedMember;

    public sealed record Instance(string Definition, Transform Xform) : PlannedMember;

    public Seq<Step<ObjectAttributes>> Attributes { get; init; }

    internal Fin<Unit> Valid(System.Collections.Generic.HashSet<string> available, int index)
        => this switch {
            Instance instance => Fault.Unless(available.Contains(instance.Definition), RhinoReason.Missing, instance.Definition, index)
                .Bind(_ => Fault.Unless(instance.Xform.IsValid, RhinoReason.Invalid, instance.Xform, index)),
            Shape shape => Fault.Unless(shape.Geometry.IsValidWithLog(out string log), RhinoReason.Invalid, log, index),
        };

    internal IO<Option<GeometryBase>> Shaped(RhinoDoc doc)
        => this switch {
            Shape shape => IO.pure(Some(shape.Geometry)),
            Instance instance => IO.lift(() => Optional(doc.InstanceDefinitions.Find(instance.Definition)))
                .Bind(found => found.Traverse(row => use(() => new InstanceReferenceGeometry(row.Id, instance.Xform))).As())
                .Map(static made => made.Map<GeometryBase>(static reference => reference)),
        };

    private IO<ObjectAttributes> Dressed(RhinoDoc doc, Vector3d offset, Option<RhinoObject> origin)
        => from held in use(doc.CreateDefaultAttributes)
           from kept in IO.lift(() => origin.Iter(stored => {
               UserData.Copy(stored.Attributes, held);
               _ = held.Transform(Transform.Translation(-offset));
               held.ObjectId = stored.Id;
           }))
           from dressed in Scopes.Retained(held, EditStage.InPlace<ObjectAttributes>().Apply(held, Attributes))
           select dressed;

    internal IO<(GeometryBase Geometry, ObjectAttributes Attributes)> In(RhinoDoc doc, int index, Vector3d offset, Option<RhinoObject> origin)
        => from shaped in Shaped(doc)
           from geometry in IO.lift(() => Conversions.Required(shaped, index, this))
           from attributes in Dressed(doc, offset, origin)
           select (geometry, attributes);

    internal IO<bool> Wears(RhinoDoc doc, Vector3d offset, RhinoObject stored)
        => Dressed(doc, offset, Some(stored)).Bind(dressed => IO.lift(() => {
            _ = dressed.Transform(Transform.Translation(offset));
            dressed.Mode = stored.Attributes.Mode;
            return ComponentContent.Same(stored.Attributes, dressed);
        })).Bracket();
}

public closed record PlannedDefinition(DefinitionMetadata Metadata) {
    public sealed record Embedded(DefinitionMetadata Metadata, Point3d BasePoint, Seq<PlannedMember> Members) : PlannedDefinition(Metadata) {
        internal Vector3d Offset => Point3d.Origin - BasePoint;
    }

    public sealed record FromFile(DefinitionMetadata Metadata, FilePath Path) : PlannedDefinition(Metadata) {
        public InstanceDefinitionUpdateType Update { get; init; } = InstanceDefinitionUpdateType.Linked;

        public InstanceDefinitionLayerStyle Layers { get; init; } = InstanceDefinitionLayerStyle.Reference;

        public bool SkipNested { get; init; }

        public PathStyle Paths { get; init; } = PathStyle.Absolute;

        internal bool Loads(InstanceDefinition row)
            => row.UpdateType == Update && string.Equals(row.SourceArchive, Path.To(), StringComparison.Ordinal)
                && (Update is not InstanceDefinitionUpdateType.Linked || row.LayerStyle == Layers);
    }

    internal Seq<string> Nested
        => this switch {
            Embedded embedded => embedded.Members.Choose(static member => member switch {
                PlannedMember.Instance { Definition: var nested } => Some(nested),
                PlannedMember.Shape => None,
            }).Strict(),
            FromFile => [],
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Plans {
    private static System.Collections.Generic.IEqualityComparer<string> Names { get; } = ComponentRef.Names<InstanceDefinition>();

    // --- [PLANNING]

    public static IO<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>> Plan(RhinoDoc doc, Seq<PlannedDefinition> definitions, Option<Prune> prune = default)
        => Planned(doc, definitions, prune).Map(static edits => edits.Map(static edit => edit.Step).Strict()).Bracket().OnMainThread;

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<PlannedDefinition> definitions, Option<Prune> prune = default)
        => Commits.Write(doc,
            Planned(doc, definitions, prune).Bind(static edits => edits.MapM(static edit => edit.Write).Map(RowChanges.All)).Bracket());

    private static IO<Seq<(RowPlan<InstanceDefinition, PlannedDefinition> Step, IO<RowChanges> Write)>> Planned(RhinoDoc doc, Seq<PlannedDefinition> planned, Option<Prune> prune)
        => (from rows in Definitions.Live(doc)
            from unique in IO.lift(Conversions.Unique(planned, static spec => spec.Metadata.Name, Names))
            let references = unique.ToDictionary(static spec => spec.Metadata.Name, static spec => spec.Nested, Names)
            from ordered in IO.lift(RowPlan.Ordered(unique, static spec => spec.Metadata.Name, spec => references[spec.Metadata.Name], Names))
            let available = rows.Map(static row => row.Name).Concat(references.Keys).ToHashSet(Names)
            from valid in IO.lift(ordered.Traverse(spec => spec switch {
                PlannedDefinition.Embedded embedded => Calls.Each(embedded.Members, (member, index) => member.Valid(available, index)).Map(static _ => unit),
                PlannedDefinition.FromFile source => source.Paths.Beside(doc, source.Path).Map(static _ => unit),
            }).As())
            let steps = RowPlan.Matched(rows.Filter(static row => !row.IsReference), ordered, static row => row.Name, static spec => spec.Metadata.Name, Names, prune)
            from writes in steps.MapM(step => step switch {
                RowPlan<InstanceDefinition, PlannedDefinition>.Create create => IO.pure(Some((Step: step,
                    Write: Put(doc, None, create.Spec, []).Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] })))),
                RowPlan<InstanceDefinition, PlannedDefinition>.Change change => Stored(doc, change.Row, change.Spec).Map(stored =>
                    Conversions.Present(!stored.Same || DefinitionMetadata.Of(change.Row) != change.Spec.Metadata,
                        (Step: step, Write: Changed(doc, change.Row, change.Spec, stored)))),
                RowPlan<InstanceDefinition, PlannedDefinition>.Remove or RowPlan<InstanceDefinition, PlannedDefinition>.Order =>
                    IO.pure(Option<(RowPlan<InstanceDefinition, PlannedDefinition> Step, IO<RowChanges> Write)>.None),
            })
            let pending = writes.Somes().Strict()
            let removed = prune.ToSeq().Bind(mode => {
                System.Collections.Generic.HashSet<string> placed = references.Values.SelectMany(static nested => nested).ToHashSet(Names);
                HashSet<Guid> retained = toHashSet(ordered.OfType<PlannedDefinition.Embedded>().SelectMany(static spec => spec.Members)
                    .OfType<PlannedMember.Shape>().Select(static member => member.Geometry).OfType<InstanceReferenceGeometry>().Select(static geometry => geometry.ParentIdefId));
                HashMap<Guid, RowPlan<InstanceDefinition, PlannedDefinition>.Remove> stale = toHashMap(steps.OfType<RowPlan<InstanceDefinition, PlannedDefinition>.Remove>()
                    .Where(remove => !placed.Contains(remove.Row.Name) && !retained.Contains(remove.Row.Id)).Select(static remove => (remove.Row.Id, remove)));
                HashSet<Guid> rewritten = mode == Prune.Purge ? [] : toHashSet(pending.Map(static write => write.Step)
                    .OfType<RowPlan<InstanceDefinition, PlannedDefinition>.Change>().Where(static change => change.Spec is PlannedDefinition.Embedded).Select(static change => change.Row.Id));
                return stale.IsEmpty
                    ? Seq<RowPlan<InstanceDefinition, PlannedDefinition>.Remove>()
                    : DefinitionGraph.Of(doc, rows).Removable(toHashSet(stale.Keys), rewritten).Choose(stale.Find);
            })
            select (pending + removed.Map(remove => (Step: (RowPlan<InstanceDefinition, PlannedDefinition>)remove, Write: Removed(doc, remove)))).Strict()).OnMainThread;

    // --- [CHANGES]

    private static IO<RowChanges> Changed(RhinoDoc doc, InstanceDefinition live, PlannedDefinition spec, (bool Same, Seq<Option<RhinoObject>> Origins) stored)
        => from row in stored.Same ? IO.pure(live) : Put(doc, Some(live), spec, stored.Origins)
           from described in unless(DefinitionMetadata.Of(row) == spec.Metadata, Definitions.Described(doc, row, spec.Metadata)).As()
           select new RowChanges { Changed = [ComponentIdentity.Of(row)] };

    private static IO<InstanceDefinition> Put(RhinoDoc doc, Option<InstanceDefinition> live, PlannedDefinition planned, Seq<Option<RhinoObject>> origins) {
        Option<InstanceDefinition> linked = live.Filter(static row => row.IsLinkedType);
        return planned switch {
            PlannedDefinition.Embedded embedded =>
                (from members in embedded.Members.Map((member, index) => member.In(doc, index, embedded.Offset, origins.At(index).Bind(identity))).MapM(identity)
                 from freed in linked.Traverse(row => Links.Own(doc, row)).As()
                 from row in Definitions.Defined(doc, embedded.Metadata, embedded.BasePoint,
                     members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), live)
                 select row).Bracket(),
            PlannedDefinition.FromFile source => linked.Filter(row => row.SkipNestedLinkedDefinitions == source.SkipNested).Match(
                Some: row => {
                    bool loaded = source.Loads(row);
                    return from relinked in unless(loaded && PathStyle.Of(row) == source.Paths,
                               Links.Relink(doc, row, source.Path, source.Update, source.Layers, source.Paths)).As()
                           from reloaded in unless(loaded && !row.ArchiveFileStatus.Outdated, Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(row))).As()
                           select row;
                },
                None: () =>
                    from made in Links.Load(doc, source, live, live.IsSome ? InstanceDefinitionNameConflictResolution.Redefine : InstanceDefinitionNameConflictResolution.KeepCurrent)
                    from named in IO.lift(Fault.Unless(Names.Equals(made.Name, source.Metadata.Name), RhinoReason.Taken, (source.Path, made.Name)))
                    select made),
        };
    }

    private static IO<RowChanges> Removed(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove) {
        ComponentIdentity identity = ComponentIdentity.Of(remove.Row);
        return Definitions.Removed(doc, remove.Row.Index, remove.Prune).Map(_ => new RowChanges { Removed = [identity] });
    }

    // --- [COMPARISON]

    private static IO<(bool Same, Seq<Option<RhinoObject>> Origins)> Stored(RhinoDoc doc, InstanceDefinition live, PlannedDefinition planned)
        => planned switch {
            PlannedDefinition.Embedded embedded =>
                from shapes in embedded.Members.MapM(member => member.Shaped(doc)
                    .Bind(shaped => shaped.Traverse(shape => Definitions.Offset(shape, embedded.Offset)).As()))
                from paired in IO.lift(() => Definitions.Paired(live, shapes, doc.ModelAbsoluteTolerance))
                from same in paired.Whole && !live.IsLinkedType
                    ? embedded.Members.Zip(paired.Origins.Somes()).ForAllM(pair => pair.First.Wears(doc, embedded.Offset, pair.Second))
                    : IO.pure(value: false)
                select (same, paired.Origins),
            PlannedDefinition.FromFile source => IO.lift(() => (source.Loads(live)
                && live.SkipNestedLinkedDefinitions == source.SkipNested
                && (!live.IsLinkedType || PathStyle.Of(live) == source.Paths)
                && !live.ArchiveFileStatus.Outdated, Seq<Option<RhinoObject>>())),
        };
}
