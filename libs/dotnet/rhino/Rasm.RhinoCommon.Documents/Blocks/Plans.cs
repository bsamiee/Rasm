using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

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

    internal IO<(GeometryBase Geometry, ObjectAttributes Attributes)> In(RhinoDoc doc, int index)
        => from geometry in this switch {
            Shape shape => IO.pure(shape.Geometry),
            Instance instance => IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(instance.Definition), index, instance.Definition))
                .Bind(found => use(() => new InstanceReferenceGeometry(found.Id, instance.Xform))).Map(static GeometryBase (made) => made),
        }
           from defaults in use(doc.CreateDefaultAttributes)
           from attributes in Scopes.Retained(defaults, EditStage.InPlace<ObjectAttributes>().Apply(defaults, Attributes))
           select (geometry, attributes);

    internal IO<bool> Matches(RhinoDoc doc, Point3d origin, RhinoObject stored, double tolerance)
        => (from defaults in use(doc.CreateDefaultAttributes)
            from expected in Scopes.Retained(defaults, EditStage.InPlace<ObjectAttributes>().Apply(defaults, Attributes))
            from actual in use(() => stored.Attributes.Duplicate())
            from matched in IO.lift(() => {
                (expected.ObjectId, actual.ObjectId) = (Guid.Empty, Guid.Empty);
                if (!ComponentContent.Same(expected, actual))
                    return false;

                Vector3d offset = Point3d.Origin - origin;
                using GeometryBase? translated = this is Shape source && origin != Point3d.Origin ? source.Geometry.DuplicateShallow() : null;
                return (this, stored.Geometry) switch {
                    (Instance instance, InstanceReferenceGeometry reference) => doc.InstanceDefinitions.Find(instance.Definition)?.Id == reference.ParentIdefId
                        && TransformsClose(Transform.Translation(offset) * instance.Xform, reference.Xform, tolerance),
                    (Instance, _) => false,
                    (Shape shape, var live) when origin == Point3d.Origin => GeometryBase.GeometryEquals(shape.Geometry, live),
                    (Shape, var live) => Conversions.Required(translated).Bind(copy => Fault.Unless(copy.Translate(offset), RhinoReason.Declined, origin)
                        .Map(_ => GeometryBase.GeometryEquals(copy, live))),
                };
            })
            select matched).Bracket();

    private static bool TransformsClose(Transform left, Transform right, double tolerance) {
        double epsilon = Math.Max(tolerance, RhinoMath.ZeroTolerance);
        return Math.Abs(left.M00 - right.M00) <= epsilon && Math.Abs(left.M01 - right.M01) <= epsilon && Math.Abs(left.M02 - right.M02) <= epsilon && Math.Abs(left.M03 - right.M03) <= epsilon
            && Math.Abs(left.M10 - right.M10) <= epsilon && Math.Abs(left.M11 - right.M11) <= epsilon && Math.Abs(left.M12 - right.M12) <= epsilon && Math.Abs(left.M13 - right.M13) <= epsilon
            && Math.Abs(left.M20 - right.M20) <= epsilon && Math.Abs(left.M21 - right.M21) <= epsilon && Math.Abs(left.M22 - right.M22) <= epsilon && Math.Abs(left.M23 - right.M23) <= epsilon
            && Math.Abs(left.M30 - right.M30) <= epsilon && Math.Abs(left.M31 - right.M31) <= epsilon && Math.Abs(left.M32 - right.M32) <= epsilon && Math.Abs(left.M33 - right.M33) <= epsilon;
    }
}

public closed record PlannedDefinition(DefinitionMetadata Metadata) {
    public sealed record Embedded(DefinitionMetadata Metadata, Point3d BasePoint, Seq<PlannedMember> Members) : PlannedDefinition(Metadata);

    public sealed record FromFile(DefinitionMetadata Metadata, FilePath Path) : PlannedDefinition(Metadata) {
        public InstanceDefinitionUpdateType Update { get; init; } = InstanceDefinitionUpdateType.Linked;

        public InstanceDefinitionLayerStyle Layers { get; init; } = InstanceDefinitionLayerStyle.Reference;

        public bool SkipNested { get; init; }

        public PathStyle Paths { get; init; } = PathStyle.Absolute;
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
        => Commits.Commit(doc, nameof(Reconcile),
            Planned(doc, definitions, prune).Bind(static edits => edits.MapM(static edit => edit.Write).Map(RowChanges.All)).Bracket(),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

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
                    Write: Put(doc, None, create.Spec).Map(static row => new RowChanges { Created = [ComponentIdentity.Of(row)] })))),
                RowPlan<InstanceDefinition, PlannedDefinition>.Change change => Stored(doc, change.Row, change.Spec).Map(stored =>
                    Conversions.Present(!stored || DefinitionMetadata.Of(change.Row) != change.Spec.Metadata,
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

    private static IO<RowChanges> Changed(RhinoDoc doc, InstanceDefinition live, PlannedDefinition spec, bool stored)
        => from row in stored ? IO.pure(live) : Put(doc, Some(live), spec)
           let metadata = spec.Metadata
           from named in unless(DefinitionMetadata.Of(row) == metadata, Calls.Accepted(() => doc.InstanceDefinitions.Modify(
               row, metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription), quiet: true))).As()
           select new RowChanges { Changed = [ComponentIdentity.Of(row)] };

    private static IO<InstanceDefinition> Put(RhinoDoc doc, Option<InstanceDefinition> live, PlannedDefinition planned) {
        InstanceDefinitionTable table = doc.InstanceDefinitions;
        DefinitionMetadata metadata = planned.Metadata;
        Option<InstanceDefinition> linked = live.Filter(static row => row.IsLinkedType);
        return planned switch {
            PlannedDefinition.Embedded embedded =>
                (from members in embedded.Members.Map((member, index) => member.In(doc, index)).MapM(static owned => owned)
                 from freed in linked.Traverse(row => Calls.Accepted(() => table.DestroySourceArchive(row, quiet: true))).As()
                 from index in IO.lift(() => Conversions.Present(table.Add(
                     metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription),
                     embedded.BasePoint, members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), live.IsSome))
                     .ToFin(Fault.Of(RhinoReason.Declined, metadata.Name)))
                 from row in IO.lift(Conversions.Required(table[index], subject: metadata.Name))
                 select row).Bracket(),
            PlannedDefinition.FromFile source => linked.Filter(row => row.SkipNestedLinkedDefinitions == source.SkipNested).Match(
                Some: row => {
                    bool metadataChanged = row.UpdateType != source.Update
                        || !string.Equals(row.SourceArchive, source.Path.To(), StringComparison.Ordinal)
                        || (source.Update is InstanceDefinitionUpdateType.Linked && row.LayerStyle != source.Layers)
                        || PathStyle.Of(row) != source.Paths;
                    bool contentChanged = row.UpdateType != source.Update
                        || !string.Equals(row.SourceArchive, source.Path.To(), StringComparison.Ordinal)
                        || (source.Update is InstanceDefinitionUpdateType.Linked && row.LayerStyle != source.Layers)
                        || row.ArchiveFileStatus.Outdated;
                    return from relinked in when(metadataChanged, Links.Relink(doc, row, source.Path, source.Update, source.Layers, source.Paths)).As()
                           from reloaded in when(contentChanged, Calls.Accepted(() => table.RefreshLinkedBlock(row))).As()
                           select row;
                },
                None: () =>
                    from index in IO.lift(() => Conversions.Required(Conversions.Present(table.CreateFromFile(
                        source.Path.To(), metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription),
                        source.Update, source.Layers, live.IsSome ? InstanceDefinitionNameConflictResolution.Redefine : InstanceDefinitionNameConflictResolution.KeepCurrent, source.SkipNested)),
                        subject: source.Path))
                    from made in IO.lift(Conversions.Required(table[index], subject: source.Path))
                    from named in IO.lift(Fault.Unless(Names.Equals(made.Name, metadata.Name), RhinoReason.Taken, (source.Path, made.Name)))
                    from relative in when(made.IsLinkedType && PathStyle.Of(made) != source.Paths, Links.Relink(doc, made, source.Path, source.Update, source.Layers, source.Paths)).As()
                    select made),
        };
    }

    private static IO<RowChanges> Removed(RhinoDoc doc, RowPlan<InstanceDefinition, PlannedDefinition>.Remove remove)
        => IO.lift(() => {
            ComponentIdentity identity = ComponentIdentity.Of(remove.Row);
            return Fault.Unless(remove.Prune.Switch(
                (Table: doc.InstanceDefinitions, remove.Row.Index),
                delete: static state => state.Table.Delete(state.Index, deleteReferences: false, quiet: true),
                purge: static state => state.Table.Purge(state.Index)), RhinoReason.Declined, identity)
                .Map(_ => new RowChanges { Removed = [identity] });
        });

    // --- [COMPARISON]

    private static IO<bool> Stored(RhinoDoc doc, InstanceDefinition live, PlannedDefinition planned)
        => planned switch {
            PlannedDefinition.Embedded embedded => MatchesMembers(doc, live, embedded),
            PlannedDefinition.FromFile source => IO.lift(() =>
                live.UpdateType == source.Update
                && string.Equals(live.SourceArchive, source.Path.To(), StringComparison.Ordinal)
                && (source.Update is not InstanceDefinitionUpdateType.Linked || live.LayerStyle == source.Layers)
                && live.SkipNestedLinkedDefinitions == source.SkipNested
                && (!live.IsLinkedType || PathStyle.Of(live) == source.Paths)
                && !live.ArchiveFileStatus.Outdated),
        };

    private static IO<bool> MatchesMembers(RhinoDoc doc, InstanceDefinition live, PlannedDefinition.Embedded embedded) {
        if (live.IsLinkedType || live.ObjectCount != embedded.Members.Count)
            return IO.pure(value: false);

        Seq<RhinoObject> stored = Conversions.Rows(live.GetObjects());
        if (stored.Count != embedded.Members.Count)
            return IO.pure(value: false);

        double tolerance = doc.ModelAbsoluteTolerance;
        return embedded.Members.FoldM(
            (Matched: true, Remaining: toSeq(Range(0, stored.Count)).Strict()),
            (state, wanted) => !state.Matched
                ? IO.pure(state)
                : FindMatch(doc, embedded.BasePoint, wanted, stored, state.Remaining, tolerance).Map(found => found.Match(
                    Some: matched => (Matched: true, Remaining: state.Remaining.Filter(index => index != matched).Strict()),
                    None: static () => (Matched: false, Remaining: Seq<int>()))))
            .Map(static state => state.Matched);
    }

    private static IO<Option<int>> FindMatch(
        RhinoDoc doc, Point3d basePoint, PlannedMember wanted, Seq<RhinoObject> stored, Seq<int> remaining, double tolerance)
        => remaining.FoldM(Option<int>.None, (found, index) => found.IsSome
            ? IO.pure(found)
            : wanted.Matches(doc, basePoint, stored[index], tolerance).Map(matched => matched ? Some(index) : None));
}
