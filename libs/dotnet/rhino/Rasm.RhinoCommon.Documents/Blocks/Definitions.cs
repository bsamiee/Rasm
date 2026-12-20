using System.Collections.Specialized;
using System.Drawing;
using System.Runtime.CompilerServices;
using QuikGraph;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DefinitionMetadata(string Name) {
    public Option<string> Description { get; init => field = value.Bind(Conversions.Present); }

    public Option<string> Url { get; init => field = value.Bind(Conversions.Present); }

    public Option<string> UrlDescription { get; init => field = value.Bind(Conversions.Present); }

    public static DefinitionMetadata Of(InstanceDefinitionGeometry definition)
        => new(definition.Name) { Description = Optional(definition.Description), Url = Optional(definition.Url), UrlDescription = Optional(definition.UrlDescription) };
}

public sealed record MemberReference(Guid Container, Guid Member, Guid Definition);

public sealed record DefinitionGraph {

    // --- [STATE]

    private DefinitionGraph(
        ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> nesting,
        HashMap<Guid, Seq<Guid>> placements,
        HashMap<Guid, Seq<Guid>> arrowBlocks,
        HashMap<Guid, string> emptyLinked,
        Seq<MemberReference> dangling)
        => (Nesting, Placements, ArrowBlocks, EmptyLinked, Dangling) = (nesting, placements, arrowBlocks, emptyLinked, dangling);

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Nesting { get; }

    public HashMap<Guid, Seq<Guid>> Placements { get; }

    public HashMap<Guid, Seq<Guid>> ArrowBlocks { get; }

    public HashMap<Guid, string> EmptyLinked { get; }

    public Seq<MemberReference> Dangling { get; }

    // --- [ORDER]

    public Seq<Guid> Removable(HashSet<Guid> stale, HashSet<Guid> rewritten)
        => Nesting.Components.All.Rev().Fold((Clear: HashSet<Guid>(), Removed: Seq<Guid>()), (held, component) => {
            HashSet<Guid> reached = held.Clear.AddRange(component);
            bool removed = component.ForAll(id =>
                stale.Contains(id)
                && !Placements.ContainsKey(id)
                && !ArrowBlocks.ContainsKey(id)
                && Nesting.OutEdges(id).All(edge => reached.Contains(edge.Target)));
            return (removed || component.ForAll(rewritten.Contains) ? reached : held.Clear, removed ? held.Removed + component : held.Removed);
        }).Removed;

    // --- [SOURCES]

    public static IO<DefinitionGraph> Read(RhinoDoc doc)
        => Definitions.Live(doc).Map(definitions => Of(doc, definitions)).Bracket().OnMainThread;

    internal static DefinitionGraph Of(RhinoDoc doc, Seq<InstanceDefinition> definitions) => Of(definitions, ArrowUsage(doc));

    internal static DefinitionGraph Of(Seq<InstanceDefinition> definitions, HashMap<Guid, Seq<Guid>> arrowBlocks = default) {
        Seq<Guid> ids = definitions.Map(static definition => definition.Id).Strict();
        HashSet<Guid> known = toHashSet(ids);
        ILookup<bool, MemberReference> members = definitions.Bind(static definition => Conversions.Rows(definition.GetObjects())
            .Choose(member => member.Geometry is InstanceReferenceGeometry placed ? Some(new MemberReference(definition.Id, member.Id, placed.ParentIdefId)) : None))
            .ToLookup(member => known.Contains(member.Definition));
        return Of(ids, toSeq(members[true]),
            toHashMap(definitions.Map(static definition => (definition.Id, Placed: Conversions.Rows(definition.GetReferences(wheretoLook: 0)).Map(static instance => instance.Id).Strict()))
                .Filter(static row => !row.Placed.IsEmpty)),
            arrowBlocks,
            toHashMap(definitions.Filter(static definition => definition.IsLinkedType && definition.ObjectCount is 0)
                .Choose(static definition => Conversions.Present(definition.SourceArchive).Map(path => (definition.Id, path)))),
            toSeq(members[false]));
    }

    public static DefinitionGraph Of(ArchiveGraph archive) {
        ILookup<RelationKind, ComponentRelation> relations = archive.Components.Edges.ToLookup(static edge => edge.Kind);
        ILookup<Guid, Guid> containers = relations[RelationKind.MemberOf].ToLookup(static edge => edge.Source.Id, static edge => edge.Target.Id);
        ILookup<bool, ComponentRelation> instances = relations[RelationKind.InstanceOf].ToLookup(instance => containers.Contains(instance.Source.Id));
        HashSet<Guid> filled = toHashSet(relations[RelationKind.MemberOf].Select(static edge => edge.Target.Id));
        Seq<RelationKind> arrowKinds = [RelationKind.FirstArrow, RelationKind.SecondArrow, RelationKind.LeaderArrow];
        Seq<(Guid Block, Guid Style)> arrows = arrowKinds.Bind(kind => toSeq(relations[kind]).Map(static edge => (Block: edge.Target.Id, Style: edge.Source.Id)))
            + archive.Dangling.Choose(link => arrowKinds.Exists(kind => kind == link.Kind) ? link.Reference.ToOption().Map(target => (Block: target, Style: link.Source)) : None);
        return Of(
            toSeq(archive.Components.Vertices).Filter(static vertex => vertex.Type is ModelComponentType.InstanceDefinition).Map(static vertex => vertex.Id).Strict(),
            toSeq(from instance in instances[true]
                  from container in containers[instance.Source.Id]
                  select new MemberReference(container, instance.Source.Id, instance.Target.Id)),
            toHashMap(instances[false].GroupBy(static instance => instance.Target.Id, static instance => instance.Source.Id).Select(static placed => (placed.Key, toSeq(placed).Strict()))),
            ByArrowBlock(arrows),
            archive.Sources.Filter((id, _) => !filled.Contains(id)),
            from link in archive.Dangling
            where link.Kind == RelationKind.InstanceOf
            from container in toSeq(containers[link.Source])
            from definition in link.Reference.ToOption().ToSeq()
            select new MemberReference(container, link.Source, definition));
    }

    internal static HashMap<Guid, Seq<Guid>> ArrowUsage(RhinoDoc doc)
        => ByArrowBlock(DimensionStyles.Table.Live(doc).Bind(static style => RelationKind.Arrows(style).Map(arrow => (arrow.Target, style.Id))));

    private static HashMap<Guid, Seq<Guid>> ByArrowBlock(Seq<(Guid Block, Guid Style)> arrows)
        => toHashMap(arrows.GroupBy(static pair => pair.Block, static pair => pair.Style)
            .Select(static group => (group.Key, toSeq(group.Distinct()).Strict())));

    private static DefinitionGraph Of(
        Seq<Guid> definitions,
        Seq<MemberReference> nested,
        HashMap<Guid, Seq<Guid>> placements,
        HashMap<Guid, Seq<Guid>> arrowBlocks,
        HashMap<Guid, string> emptyLinked,
        Seq<MemberReference> dangling) {
        ILookup<Guid, SEquatableEdge<Guid>> outEdges = nested.ToLookup(static member => member.Definition, static member => new SEquatableEdge<Guid>(member.Definition, member.Container));
        return new DefinitionGraph(definitions.ToBidirectionalGraph(vertex => outEdges[vertex], allowParallelEdges: false).ToArrayBidirectionalGraph(),
            placements, arrowBlocks, emptyLinked, dangling.Strict());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Definitions {

    // --- [HOST_ACCESSORS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "IsDrawing")]
    private static extern bool IsClippingDrawing([UnsafeAccessorType("Rhino.Geometry.ClippingDrawingTags, RhinoCommon")] object? owner, InstanceDefinitionGeometry instanceDefinition);

    // --- [FACTS]

    extension(InstanceDefinitionArchiveFileStatus status) {
        public bool Outdated
            => status is InstanceDefinitionArchiveFileStatus.LinkedFileIsNewer or InstanceDefinitionArchiveFileStatus.LinkedFileIsOlder or InstanceDefinitionArchiveFileStatus.LinkedFileIsDifferent;
    }

    extension(InstanceDefinition definition) {
        public bool Hidden => definition.Name.StartsWith('*');

        public IO<bool> ClippingDrawing => IO.lift(() => IsClippingDrawing(owner: null, definition)).OnMainThread;

        public IO<UInt128> Key(RhinoDoc doc)
            => (from id in IO.lift(() => definition.Id)
                from local in Local(doc, id)
                from members in Conversions.Rows(local.GetObjects()).MapM(member => Member(doc, member))
                let archive = ArchiveHash(doc, local)
                let metadata = DefinitionMetadata.Of(local)
                let userStrings = SortedStrings(local.GetUserStrings())
                select ContentKeys.Of("instance-definition", stream => stream
                    .Text(metadata.Name)
                    .Rows(metadata.Description.ToSeq(), static (row, text) => row.Text(text))
                    .Rows(metadata.Url.ToSeq(), static (row, text) => row.Text(text))
                    .Rows(metadata.UrlDescription.ToSeq(), static (row, text) => row.Text(text))
                    .Integer((int)local.UpdateType)
                    .Integer((int)local.LayerStyle)
                    .Integer(Convert.ToInt32(local.SkipNestedLinkedDefinitions))
                    .Integer((int)local.UnitSystem)
                    .Rows(userStrings, static (row, pair) => row.Text(pair.Key).Text(pair.Value))
                    .Rows(members, static (row, member) => row.Integer(member.Shape).Integer(member.Dress).Rows(member.References, static (held, text) => held.Text(text)))
                    .Bytes(archive))).Bracket().OnMainThread;

        public IO<Bitmap> Preview(RhinoDoc doc, Guid displayMode, DefinedViewportProjection projection, IsometricCamera camera, bool decorations, Size pixels, bool applyDpiScaling = true)
            => (from id in IO.lift(() => definition.Id)
                from local in Local(doc, id)
                from image in Calls.Of(() => local.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling))
                select image).Bracket().OnMainThread;
    }

    // --- [QUERIES]

    public static IO<Option<InstanceDefinition>> Find(RhinoDoc doc, Guid id, bool ignoreDeleted = true)
        => Scopes.Acquired(IO.lift(() => Optional(doc.InstanceDefinitions.Find(id, ignoreDeleted)))).OnMainThread;

    public static IO<Option<InstanceDefinition>> Find(RhinoDoc doc, string name)
        => Scopes.Acquired(IO.lift(() => Optional(doc.InstanceDefinitions.Find(name)))).OnMainThread;

    public static IO<Seq<InstanceDefinition>> Live(RhinoDoc doc)
        => Scopes.Acquired(
            IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true))),
            static rows => IO.lift(() => Calls.Disposed(rows))).OnMainThread;

    public static IO<string> GetUnusedName(RhinoDoc doc, Option<string> prefix = default)
        => IO.lift(() => prefix.Match(
            Some: value => doc.InstanceDefinitions.GetUnusedInstanceDefinitionName(value),
            None: doc.InstanceDefinitions.GetUnusedInstanceDefinitionName)).OnMainThread;

    public static IO<(int Total, int TopLevel, int Nested)> UseCount(RhinoDoc doc, Guid definition)
        => Local(doc, definition).Map(static local => {
            int total = local.UseCount(out int top, out int nested);
            return (Total: total, TopLevel: top, Nested: nested);
        }).Bracket().OnMainThread;

    public static IO<Seq<Guid>> Containers(RhinoDoc doc, Guid definition)
        => Local(doc, definition).Map(static local => {
            Seq<InstanceDefinition> rows = Conversions.Rows(local.GetContainers());
            Seq<Guid> ids = rows.Map(static row => row.Id).Strict();
            ignore(Calls.Disposed(rows));
            return ids;
        }).Bracket().OnMainThread;

    public static IO<int> Uses(RhinoDoc doc, Guid definition, Guid candidate)
        => (from local in Local(doc, definition)
            from target in Local(doc, candidate)
            select local.UsesDefinition(target.Index)).Bracket().OnMainThread;

    public static IO<bool> IsArrowBlock(RhinoDoc doc, Guid definition)
        => IO.lift(() => DefinitionGraph.ArrowUsage(doc).ContainsKey(definition)).OnMainThread;

    internal static IO<InstanceDefinition> Local(RhinoDoc doc, Guid id, bool ignoreDeleted = true)
        => use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeleted), subject: id)));

    // --- [AUTHORING]

    public static IO<Guid> Add(RhinoDoc doc, DefinitionMetadata metadata, Point3d basePoint, Seq<GeometryPair> members, bool overwrite = false)
        => Commits.Commit(doc, nameof(Add),
            (from valid in IO.lift(() =>
                 (Fault.Unless(ModelComponent.IsValidComponentName(metadata.Name), RhinoReason.Unqualified, metadata.Name),
                  Fault.Unless(basePoint.IsValid, RhinoReason.Invalid, basePoint),
                  Fault.Unless(!members.IsEmpty, RhinoReason.Missing, metadata.Name))
                     .Apply((_, _, _) => unit).As())
             from resolved in members.MapM(pair => pair.Attributes.Match(
                 Some: static held => use(held.Duplicate),
                 None: () => use(doc.CreateDefaultAttributes)).Map(dress => (pair.Geometry, Attributes: dress)))
             from index in IO.lift(() => Conversions.Present(doc.InstanceDefinitions.Add(
                     metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription),
                     basePoint, resolved.Map(static row => row.Geometry), resolved.Map(static row => row.Attributes), overwrite))
                 .ToFin(Fault.Of(RhinoReason.Declined, metadata.Name)))
             from added in IO.lift(() => Conversions.Required(doc.InstanceDefinitions[index], subject: metadata.Name).Map(static row => row.Id))
             select added).Bracket(),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Unit> ModifyMetadata(RhinoDoc doc, Guid definition, DefinitionMetadata metadata)
        => Commits.Commit(doc, nameof(ModifyMetadata),
            (from valid in IO.lift(() => Fault.Unless(ModelComponent.IsValidComponentName(metadata.Name), RhinoReason.Unqualified, metadata.Name))
             from local in Local(doc, definition)
             from modified in Calls.Accepted(() => doc.InstanceDefinitions.Modify(
                 local, metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription), quiet: true))
             select modified).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> ModifyUserData(RhinoDoc doc, Guid definition, UserData userData)
        => Commits.Commit(doc, nameof(ModifyUserData),
            Local(doc, definition).Bind(local => Calls.Accepted(() => doc.InstanceDefinitions.Modify(local.Index, userData, quiet: true))).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> ModifyGeometry(RhinoDoc doc, Guid definition, Seq<GeometryPair> members)
        => Commits.Commit(doc, nameof(ModifyGeometry),
            (from nonEmpty in IO.lift(() => Fault.Unless(!members.IsEmpty, RhinoReason.Missing, definition))
             from local in Local(doc, definition)
             from resolved in members.MapM(pair => pair.Attributes.Match(
                 Some: static held => use(held.Duplicate),
                 None: () => use(doc.CreateDefaultAttributes)).Map(dress => (pair.Geometry, Attributes: dress)))
             from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(
                 local.Index, resolved.Map(static row => row.Geometry), resolved.Map(static row => row.Attributes)))
             select modified).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> EditMembers(
        RhinoDoc doc, Guid definition, Func<RhinoObject, Seq<Step<ObjectAttributes>>> editAttributes, Option<Func<RhinoObject, Seq<Step<GeometryBase>>>> editGeometry = default) {
        return Commits.Commit(doc, nameof(EditMembers),
            (from local in Local(doc, definition)
             let parts = Conversions.Rows(local.GetObjects())
             from geometries in parts.MapM(EditedGeometry)
             from attributes in parts.MapM(EditedAttributes)
             from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(local.Index, geometries, attributes))
             select modified).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

        IO<GeometryBase> EditedGeometry(RhinoObject part) {
            GeometryBase live = part.Geometry;
            return editGeometry.Match(
                Some: steps => Scopes.Retained(live, EditStage.Geometry<GeometryBase>().Apply(live, steps(part))),
                None: () => IO.pure(live));
        }

        IO<ObjectAttributes> EditedAttributes(RhinoObject part)
            => Scopes.Acquired(Calls.Of(part.Attributes.Duplicate))
                .Bind(copy => Scopes.Retained(copy, EditStage.InPlace<ObjectAttributes>().Apply(copy, editAttributes(part))));
    }

    // --- [EDITS]

    public static IO<Unit> Move(RhinoDoc doc, Guid definition, Plane insertion, bool keepPlaced = true, bool updateNested = true)
        => Commits.Commit(doc, nameof(Move),
            (from local in Local(doc, definition)
             from valid in IO.lift(Fault.Unless(insertion.IsValid, RhinoReason.Invalid, insertion))
             let origin = Transform.PlaneToPlane(Plane.WorldXY, insertion)
             let placed = keepPlaced ? Conversions.Rows(local.GetReferences(wheretoLook: 0)) : []
             from moves in IO.lift(Calls.Each(placed, (instance, index) => {
                 Transform placement = instance.InstanceXform;
                 return Fault.Unless(placement.TryGetInverse(out Transform inverse), RhinoReason.Declined, instance.Id, index)
                     .Map(_ => (instance.Id, Compensation: placement * origin * inverse));
             }))
             from containerIds in updateNested && keepPlaced ? Containers(doc, definition) : IO.pure(Seq<Guid>())
             from moved in IO.lift(() => Fault.Unless(doc.InstanceDefinitions.ModifyInsertionPlane(local.Index, insertion), RhinoReason.Declined, definition))
             from kept in moves.IterM(move => IO.lift(() => Fault.Unless(doc.Objects.Transform(move.Id, move.Compensation, deleteOriginal: true) != Guid.Empty, RhinoReason.Declined, move.Id)))
             from nested in containerIds.IterM(containerId => Local(doc, containerId).Bind(container => {
                 Seq<RhinoObject> parts = Conversions.Rows(container.GetObjects());
                 Seq<GeometryBase> geometry = parts.Map(static part => part.Geometry).Strict();
                 Seq<IO<GeometryBase>> geometries = geometry.Map(part => part is InstanceReferenceGeometry reference && reference.ParentIdefId == definition
                     ? IO.lift<GeometryBase>(() => new InstanceReferenceGeometry(reference.ParentIdefId, reference.Xform * origin))
                     : Calls.Copied(part));
                 Seq<IO<ObjectAttributes>> attributes = parts.Map(static part => Calls.Of(part.Attributes.Duplicate));
                 return geometry.Exists(part => part is InstanceReferenceGeometry reference && reference.ParentIdefId == definition)
                     ? (from movedGeometry in Scopes.Acquired(Scopes.Transfer(geometries))
                        from copiedAttributes in Scopes.Acquired(Scopes.Transfer(attributes))
                        from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(container.Index, movedGeometry, copiedAttributes))
                        select modified).Bracket()
                     : unitIO;
             }).Bracket())
             select unit).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> MoveBasePoint(RhinoDoc doc, Guid definition, Point3d basePoint, bool keepPlaced = true, bool updateNested = true)
        => IO.lift(() => Fault.Unless(basePoint.IsValid, RhinoReason.Invalid, basePoint))
            .Bind(_ => Move(doc, definition, new Plane(basePoint, Vector3d.XAxis, Vector3d.YAxis), keepPlaced, updateNested));

    public static IO<Unit> Own(RhinoDoc doc, Guid definition)
        => Commits.Commit(doc, nameof(Own),
            Local(doc, definition).Bind(local => Calls.Accepted(() => doc.InstanceDefinitions.DestroySourceArchive(local, quiet: true))).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Export(RhinoDoc doc, Guid definition, FilePath target)
        => Local(doc, definition).Bind(local => Calls.Accepted(() => doc.InstanceDefinitions.Export(local.Index, target.To()))).Bracket().OnMainThread;

    // --- [REMOVALS]

    public static IO<Unit> Delete(RhinoDoc doc, Guid definition, bool deleteReferences = false)
        => Commits.Commit(doc, nameof(Delete),
            (from local in Local(doc, definition)
             from arrow in IsArrowBlock(doc, definition)
             from free in IO.lift(() => Fault.Unless(!arrow && (deleteReferences || !local.InUse(2)), RhinoReason.Taken, definition))
             from deleted in Calls.Accepted(() => doc.InstanceDefinitions.Delete(local.Index, deleteReferences, quiet: true))
             select deleted).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Purge(RhinoDoc doc, Guid definition)
        => Commits.Commit(doc, nameof(Purge),
            (from local in Local(doc, definition)
             from arrow in IsArrowBlock(doc, definition)
             from free in IO.lift(() => Fault.Unless(!arrow && !local.InUse(2), RhinoReason.Taken, definition))
             from purged in Calls.Accepted(() => doc.InstanceDefinitions.Purge(local.Index))
             select purged).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<int> PurgeUnused(RhinoDoc doc)
        => Commits.Commit(doc, nameof(PurgeUnused), IO.lift(doc.InstanceDefinitions.PurgeUnused), new Redraw.Silent())
            .Map(static committed => committed.Value).OnMainThread;

    public static unsafe IO<int> PurgeCyclic(RhinoDoc doc)
        => Native.Available
            ? Commits.Commit(doc, nameof(PurgeCyclic),
                IO.lift(() => Native.Value<int>(doc.RuntimeSerialNumber, purged => DocumentNative.rhino_block_purge_cyclic(doc.RuntimeSerialNumber, purged))),
                new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread
            : IO.fail<int>(Native.Unavailable);

    public static IO<Unit> Undelete(RhinoDoc doc, Guid definition)
        => Commits.Commit(doc, nameof(Undelete),
            Local(doc, definition, ignoreDeleted: false).Bind(local => Calls.Accepted(() => doc.InstanceDefinitions.Undelete(local.Index))).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Compact(RhinoDoc doc, bool ignoreUndoRecords = false)
        => Commits.Commit(doc, nameof(Compact), IO.lift(() => doc.InstanceDefinitions.Compact(ignoreUndoRecords)), new Redraw.Silent())
            .Map(static _ => unit).OnMainThread;

    // --- [MEMBERS]

    private static byte[] ArchiveHash(RhinoDoc doc, InstanceDefinition local) {
        if (!local.IsLinkedType || string.IsNullOrWhiteSpace(local.SourceArchive))
            return [];

        string candidate = local.SourceArchive.Replace('\\', Path.DirectorySeparatorChar);
        Option<string> resolved = Path.IsPathFullyQualified(candidate)
            ? Some(candidate)
            : Conversions.Present(doc.Path).Bind(static path => Optional(Path.GetDirectoryName(path)))
                .Filter(static folder => Path.IsPathFullyQualified(folder))
                .Map(folder => Path.GetFullPath(candidate, folder));
        return resolved.Filter(File.Exists).Map(static path => ContentHash.CreateFromFile(path).Sha1ContentHash).IfNone([]);
    }

    private static Seq<(string Key, string Value)> SortedStrings(NameValueCollection? values)
        => values is null
            ? []
            : toSeq(toSeq(values.AllKeys).Choose(key => Optional(key).Map(name => (Key: name, Value: Conversions.Unset(Optional(values[name])))))
                .OrderBy(static pair => pair.Key, StringComparer.Ordinal)).Strict();

    private static IO<(uint Shape, UInt128 Dress, Seq<string> References)> Member(RhinoDoc doc, RhinoObject member)
        => (from dress in use(() => member.Attributes.Duplicate())
            let linetype = Optional(doc.Linetypes.FindIndex(dress.LinetypeIndex)).Map(static row => row.Name)
                || LinetypeRef.FromHost(dress.LinetypeIndex).Map(static builtIn => builtIn.GetType().Name)
            let sectionStyle = Optional(doc.SectionStyles.FindIndex(dress.SectionStyleIndex)).Map(static row => row.Name)
            let hatchPattern = member.Geometry is Hatch hatch ? Optional(doc.HatchPatterns.FindIndex(hatch.PatternIndex)).Map(static row => row.Name) : None
            let material = Optional(doc.Materials.FindIndex(dress.MaterialIndex)).Map(static row => $"{row.Id}:{row.RenderMaterialInstanceId}")
            let renderMaterial = Optional(member.RenderMaterial).Map(static row => $"{row.Id}")
            let references = Seq(
                Conversions.Unset(Optional(doc.Layers.FindIndex(dress.LayerIndex)).Map(static row => row.FullPath)),
                Conversions.Unset(linetype),
                Conversions.Unset(material),
                Conversions.Unset(renderMaterial),
                Conversions.Unset(sectionStyle),
                Conversions.Unset(hatchPattern))
            from cleared in IO.lift(() => {
                (dress.ObjectId, dress.LayerIndex, dress.LinetypeIndex, dress.MaterialIndex, dress.SectionStyleIndex) = (Guid.Empty, 0, -1, -1, RhinoMath.UnsetIntIndex);
                dress.RemoveFromAllGroups();
            })
            select (member.Geometry.DataCRC(0u), ComponentContent.Hash(dress), references)).Bracket();
}
