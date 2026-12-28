using System.Collections.Specialized;
using System.Drawing;
using System.Runtime.CompilerServices;
using QuikGraph;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DefinitionMetadata(string Name) {
    public Option<string> Description { get; init => field = value.Bind(Conversions.Present); }

    public Option<string> Url { get; init => field = value.Bind(Conversions.Present); }

    public Option<string> UrlDescription { get; init => field = value.Bind(Conversions.Present); }

    public static DefinitionMetadata Of(InstanceDefinitionGeometry definition)
        => new(definition.Name) { Description = Optional(definition.Description), Url = Optional(definition.Url), UrlDescription = Optional(definition.UrlDescription) };
}

public sealed record MemberReference(Guid Container, Guid Member, Guid Definition);

public sealed record DefinitionGraph {
    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Nesting { get; }

    public HashMap<Guid, Seq<Guid>> Placements { get; }

    public HashMap<Guid, Seq<Guid>> ArrowBlocks { get; }

    public HashMap<Guid, string> EmptyLinked { get; }

    public Seq<MemberReference> Dangling { get; }

    private DefinitionGraph(
        ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> nesting,
        HashMap<Guid, Seq<Guid>> placements,
        HashMap<Guid, Seq<Guid>> arrowBlocks,
        HashMap<Guid, string> emptyLinked,
        Seq<MemberReference> dangling)
        => (Nesting, Placements, ArrowBlocks, EmptyLinked, Dangling) = (nesting, placements, arrowBlocks, emptyLinked, dangling);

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
        Seq<(Guid Block, Guid User)> arrows = arrowKinds.Bind(kind => toSeq(relations[kind]).Map(static edge => (Block: edge.Target.Id, User: edge.Source.Id)))
            + archive.Dangling.Choose(link => arrowKinds.Exists(kind => kind == link.Kind) ? link.Reference.ToOption().Map(target => (Block: target, User: link.Source)) : None);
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
        => ByArrowBlock(DimensionStyles.Table.Live(doc).Bind(static style => RelationKind.Arrows(style).Map(arrow => (arrow.Target, style.Id)))
            + Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                ObjectTypeFilter = ObjectType.Annotation,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
                IdefObjects = true,
                ReferenceObjects = true,
                IncludeMarkups = true,
            })).Bind(Overridden));

    private static Seq<(Guid Block, Guid User)> Overridden(RhinoObject drawn) {
        using DimensionStyle? style = drawn.Geometry is AnnotationBase { HasPropertyOverrides: true } annotation ? annotation.DimensionStyle : null;
        return Optional(style).ToSeq().Bind(RelationKind.Arrows).Map(arrow => (arrow.Target, drawn.Id)).Strict();
    }

    private static HashMap<Guid, Seq<Guid>> ByArrowBlock(Seq<(Guid Block, Guid User)> arrows)
        => toHashMap(arrows.GroupBy(static pair => pair.Block, static pair => pair.User)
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
    private static readonly EditStage<ObjectAttributes> s_dress = new(
        Copy: static held => Calls.Of(held.Duplicate), Unchanged: ComponentContent.Same, Commit: static (_, staged) => IO.pure(staged));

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
                || toSeq(BuiltInLinetype.Items).Find(row => row.Index == dress.LinetypeIndex).Map(static row => row.Name)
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

    internal static IO<InstanceDefinition> At(RhinoDoc doc, int index, object? subject = null) => IO.lift(() => Conversions.Required(doc.InstanceDefinitions[index], subject: subject ?? index));

    // --- [PAIRING]

    internal static IO<GeometryBase> Offset(GeometryBase shape, Vector3d offset)
        => offset.IsZero ? IO.pure(shape) : use(shape.DuplicateShallow).Bind(copy => Calls.Accepted(() => copy.Translate(offset)).Map(_ => copy));

    internal static (Seq<Option<RhinoObject>> Origins, bool Whole) Paired(InstanceDefinition row, Seq<Option<GeometryBase>> shapes, double tolerance) {
        double slack = Math.Max(tolerance, RhinoMath.ZeroTolerance);
        Seq<(RhinoObject Object, GeometryBase Shape, BoundingBox Extent)> members = Conversions.Rows(row.GetObjects())
            .Map(static member => (Object: member, Shape: member.Geometry, Extent: Extent(member.Geometry))).Strict();
        (Seq<Option<RhinoObject>> origins, HashSet<Guid> taken) = shapes.Fold((Origins: Seq<Option<RhinoObject>>(), Taken: HashSet<Guid>()), (held, wanted) => {
            Option<RhinoObject> found = wanted.Map(static shape => (Shape: shape, Extent: Extent(shape))).Bind(shape => members
                .Find(member => Meets(member.Extent, shape.Extent) && !held.Taken.Contains(member.Object.Id) && Alike(member.Shape, shape.Shape))
                .Map(static member => member.Object));
            return (held.Origins.Add(found), found.Fold(held.Taken, static (known, item) => known.Add(item.Id)));
        });
        Option<RhinoObject> remaining = members.Count - taken.Count is 1 && origins.Count(static origin => origin.IsNone) is 1
            ? members.Find(member => !taken.Contains(member.Object.Id)).Map(static member => member.Object)
            : None;
        return (origins.Map(origin => origin || remaining).Strict(), taken.Count == members.Count && taken.Count == shapes.Count);

        static BoundingBox Extent(GeometryBase shape)
            => shape is InstanceReferenceGeometry { Xform: var xform } ? new BoundingBox(xform * Point3d.Origin, xform * Point3d.Origin) : shape.GetBoundingBox(accurate: false);

        bool Meets(BoundingBox left, BoundingBox right)
            => !left.IsValid || !right.IsValid
                || (left.Min.X <= right.Max.X + slack && right.Min.X <= left.Max.X + slack
                    && left.Min.Y <= right.Max.Y + slack && right.Min.Y <= left.Max.Y + slack
                    && left.Min.Z <= right.Max.Z + slack && right.Min.Z <= left.Max.Z + slack);

        bool Alike(GeometryBase left, GeometryBase right)
            => (left, right) switch {
                (InstanceReferenceGeometry held, InstanceReferenceGeometry wanted) => held.ParentIdefId == wanted.ParentIdefId
                    && held.Xform.ToDoubleArray(rowDominant: true).Zip(wanted.Xform.ToDoubleArray(rowDominant: true)).All(pair => Math.Abs(pair.First - pair.Second) <= slack),
                _ => GeometryBase.GeometryEquals(left, right),
            };
    }

    // --- [WRITES]

    internal static IO<T> Edit<T>(RhinoDoc doc, Guid definition, Func<InstanceDefinition, IO<T>> edit, bool ignoreDeleted = true, [CallerMemberName] string operation = "")
        => Commits.Write(doc, Local(doc, definition, ignoreDeleted).Bind(edit).Bracket(), operation: operation);

    private static IO<Unit> Described(RhinoDoc doc, int index, DefinitionMetadata metadata)
        => Calls.Accepted(() => doc.InstanceDefinitions.Modify(
            index, metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription), quiet: true));

    internal static IO<Unit> Described(RhinoDoc doc, InstanceDefinition row, DefinitionMetadata metadata) {
        (int index, DefinitionMetadata prior) = (row.Index, DefinitionMetadata.Of(row));
        return EditTransaction.Recorded(Described(doc, index, metadata), _ => Described(doc, index, prior));
    }

    internal static IO<Seq<ObjectAttributes>> Named(InstanceDefinition row, Seq<ObjectAttributes> attributes)
        => IO.lift(() => PlacedRecord.Names(row)).Bind(names => attributes.MapM(held => names.TryGetValue(held.ObjectId, out Guid first)
            ? Scopes.Retained(held, s_dress.Apply(held, [PlacedRecord.Name.Save<ObjectAttributes>(first)]))
            : IO.pure(held)));

    private static IO<Seq<ObjectAttributes>> Named(RhinoDoc doc, InstanceDefinition row, Vector3d offset, Seq<GeometryBase> geometry, Seq<ObjectAttributes> attributes)
        => from members in IO.lift(() => toHashSet(Conversions.Rows(row.GetObjects()).Map(static member => member.Id)))
           from known in attributes.Exists(held => members.Contains(held.ObjectId))
               ? IO.pure(attributes)
               : (from shapes in geometry.MapM(shape => Offset(shape, offset).Map(Some))
                  from paired in IO.lift(() => Paired(row, shapes, doc.ModelAbsoluteTolerance))
                  from marked in attributes.Zip(paired.Origins).MapM(static pair => pair.Second.Match(
                      Some: origin => use(pair.First.Duplicate).Bind(copy => IO.lift(() => {
                          copy.ObjectId = origin.Id;
                          return copy;
                      })),
                      None: () => IO.pure(pair.First)))
                  select marked)
           from named in Named(row, known)
           select named;

    private static IO<Unit> Replaced(RhinoDoc doc, InstanceDefinition row, Seq<GeometryBase> geometry, Seq<ObjectAttributes> attributes)
        => Named(doc, row, Vector3d.Zero, geometry, attributes).Bind(named => Reshaped(doc, row, Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(row.Index, geometry, named))));

    private static IO<T> Reshaped<T>(RhinoDoc doc, InstanceDefinition row, IO<T> write) {
        int index = row.Index;
        Seq<RhinoObject> parts = Conversions.Rows(row.GetObjects());
        return EditTransaction.Recorded(
            from geometry in Scopes.Acquired(Scopes.Transfer(parts.Map(static part => Calls.Copied(part.Geometry))))
            from attributes in Scopes.Acquired(Scopes.Transfer(parts.Map(static part => Calls.Of(part.Attributes.Duplicate))))
            from named in Named(row, attributes)
            select (Geometry: geometry, Attributes: named),
            write,
            (prior, _) => Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(index, prior.Geometry, prior.Attributes)));
    }

    internal static IO<InstanceDefinition> Defined(RhinoDoc doc, Option<InstanceDefinition> replaced, IO<int> write, object subject)
        => replaced.Match(
                Some: row => {
                    (int index, DefinitionMetadata prior) = (row.Index, DefinitionMetadata.Of(row));
                    return EditTransaction.Recorded(Links.Resourced(doc, row, row.IsLinkedType ? write : Reshaped(doc, row, write)), _ => Described(doc, index, prior));
                },
                None: () => Created(doc, write))
            .Bind(index => At(doc, index, subject));

    internal static IO<InstanceDefinition> Defined(
        RhinoDoc doc, DefinitionMetadata metadata, Point3d basePoint, Seq<GeometryBase> geometry, Seq<ObjectAttributes> attributes, Option<InstanceDefinition> replaced)
        => replaced.Match(Some: row => Named(doc, row, Point3d.Origin - basePoint, geometry, attributes), None: () => IO.pure(attributes))
            .Bind(named => Defined(doc, replaced, IO.lift(() => Conversions.Present(doc.InstanceDefinitions.Add(
                    metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription),
                    basePoint, geometry, named, replaced.IsSome))
                .ToFin(Fault.Of(RhinoReason.Declined, metadata.Name))), metadata.Name));

    private static IO<int> Created(RhinoDoc doc, IO<int> insert)
        => EditTransaction.Created(insert, index => Calls.Accepted(() => doc.InstanceDefinitions.Delete(index, deleteReferences: true, quiet: true)));

    // --- [AUTHORING]

    public static IO<Guid> Add(RhinoDoc doc, DefinitionMetadata metadata, Point3d basePoint, Seq<GeometryPair> members, bool overwrite = false)
        => Commits.Write(doc,
            (from valid in IO.lift(() =>
                 (Fault.Unless(ModelComponent.IsValidComponentName(metadata.Name), RhinoReason.Unqualified, metadata.Name),
                  Fault.Unless(basePoint.IsValid, RhinoReason.Invalid, basePoint),
                  Fault.Unless(!members.IsEmpty, RhinoReason.Missing, metadata.Name))
                     .Apply((_, _, _) => unit).As())
             from replaced in overwrite ? Find(doc, metadata.Name) : IO.pure(Option<InstanceDefinition>.None)
             from added in GeometryPair.WithAttributes(doc.CreateDefaultAttributes, members, (geometry, attributes) => Defined(doc, metadata, basePoint, geometry, attributes, replaced))
             select added.Id).Bracket());

    public static IO<Unit> ModifyMetadata(RhinoDoc doc, Guid definition, DefinitionMetadata metadata)
        => Edit(doc, definition, local => IO.lift(Fault.Unless(ModelComponent.IsValidComponentName(metadata.Name), RhinoReason.Unqualified, metadata.Name))
            >> Described(doc, local, metadata));

    public static IO<Unit> ModifyUserData(RhinoDoc doc, Guid definition, UserData userData)
        => Edit(doc, definition, local => Calls.Accepted(() => doc.InstanceDefinitions.Modify(local.Index, userData, quiet: true)));

    public static IO<Unit> ModifyGeometry(RhinoDoc doc, Guid definition, Seq<GeometryPair> members)
        => Edit(doc, definition, local => IO.lift(Fault.Unless(!members.IsEmpty, RhinoReason.Missing, definition))
            >> GeometryPair.WithAttributes(doc.CreateDefaultAttributes, members, (geometry, attributes) => Replaced(doc, local, geometry, attributes)));

    public static IO<Unit> EditMembers(
        RhinoDoc doc, Guid definition, Func<RhinoObject, Seq<Step<ObjectAttributes>>> editAttributes, Option<Func<RhinoObject, Seq<Step<GeometryBase>>>> editGeometry = default)
        => Edit(doc, definition, local =>
            from parts in IO.lift(() => Conversions.Rows(local.GetObjects()).Map(static part => (Object: part, part.Geometry, part.Attributes)).Strict())
            from geometry in parts.MapM(part => Scopes.Retained(part.Geometry, (EditStage.Geometry<GeometryBase>() with { Unchanged = ComponentContent.Same })
                .Apply(part.Geometry, editGeometry.Map(steps => steps(part.Object)).IfNone([]))))
            from attributes in parts.MapM(part => Scopes.Retained(part.Attributes, s_dress.Apply(part.Attributes, editAttributes(part.Object))))
            let kept = parts.Zip(geometry).ForAll(static row => ReferenceEquals(row.First.Geometry, row.Second))
                && parts.Zip(attributes).ForAll(static row => ReferenceEquals(row.First.Attributes, row.Second))
            from written in unless(kept, Replaced(doc, local, geometry, attributes)).As()
            select written);

    public static IO<Unit> Move(RhinoDoc doc, Guid definition, Plane insertion, bool keepPlaced = true, bool updateNested = true)
        => Edit(doc, definition, local =>
            from valid in IO.lift(Fault.Unless(insertion.IsValid, RhinoReason.Invalid, insertion))
            let origin = Transform.PlaneToPlane(Plane.WorldXY, insertion)
            let placed = keepPlaced ? Conversions.Rows(local.GetReferences(wheretoLook: 0)) : []
            from moves in IO.lift(Calls.Each(placed, (instance, index) =>
                Fault.Unless(instance.InstanceXform.TryGetInverse(out Transform inverse), RhinoReason.Declined, instance.Id, index)
                    .Map(_ => (instance.Id, instance.Attributes, Compensation: instance.InstanceXform * origin * inverse))))
            from containers in keepPlaced && updateNested ? Containers(doc, definition) : IO.pure(Seq<Guid>())
            from names in IO.lift(() => PlacedRecord.Names(local))
            from named in EditMembers(doc, definition, member => [PlacedRecord.Name.Save<ObjectAttributes>(names[member.Id])])
            from moved in Reshaped(doc, local, Calls.Accepted(() => doc.InstanceDefinitions.ModifyInsertionPlane(local.Index, insertion)))
            from compensated in moves.IterM(move => use(move.Attributes.Duplicate).Bind(held => Compensated(doc, move.Id, move.Compensation, held)).Bracket())
            from nested in containers.IterM(container => EditMembers(doc, container, static _ => [], Some<Func<RhinoObject, Seq<Step<GeometryBase>>>>(part =>
                part.Geometry is InstanceReferenceGeometry reference && reference.ParentIdefId == definition
                    ? [Step.Then<GeometryBase>(_ => IO.lift<GeometryBase>(() => new InstanceReferenceGeometry(definition, reference.Xform * origin)))]
                    : [])))
            select unit);

    private static IO<Unit> Compensated(RhinoDoc doc, Guid instance, Transform compensation, ObjectAttributes held)
        => IO.lift(() => Fault.Unless(
            doc.Objects.Transform(instance, compensation, deleteOriginal: true) != Guid.Empty
                && (Optional(doc.Objects.FindId(instance)).Exists(live => ComponentContent.Same(live.Attributes, held)) || doc.Objects.ModifyAttributes(instance, held, quiet: true)),
            RhinoReason.Declined, instance));

    public static IO<Unit> MoveBasePoint(RhinoDoc doc, Guid definition, Point3d basePoint, bool keepPlaced = true, bool updateNested = true)
        => Move(doc, definition, new Plane(basePoint, Vector3d.XAxis, Vector3d.YAxis), keepPlaced, updateNested);

    public static IO<Unit> Export(RhinoDoc doc, Guid definition, FilePath target)
        => Local(doc, definition).Bind(local => Calls.Accepted(() => doc.InstanceDefinitions.Export(local.Index, target.To()))).Bracket().OnMainThread;

    // --- [REMOVALS]

    public static IO<Unit> Remove(RhinoDoc doc, Guid definition, Prune prune, bool deleteReferences = false)
        => Edit(doc, definition, local => {
            int index = local.Index;
            IO<Unit> free = IO.lift(() => Fault.Unless(
                !DefinitionGraph.ArrowUsage(doc).ContainsKey(definition) && (deleteReferences || !(local.InUse(1) || local.InUse(2))), RhinoReason.Taken, definition));
            return free >> Removed(doc, index, prune, deleteReferences);
        });

    internal static IO<Unit> Removed(RhinoDoc doc, int index, Prune prune, bool deleteReferences = false)
        => prune.Switch(
            (Doc: doc, Index: index, References: deleteReferences),
            delete: static state => EditTransaction.Recorded(
                Calls.Accepted(() => state.Doc.InstanceDefinitions.Delete(state.Index, state.References, quiet: true)),
                _ => Calls.Accepted(() => state.Doc.InstanceDefinitions.Undelete(state.Index))),
            purge: static state => Calls.Accepted(() => state.Doc.InstanceDefinitions.Purge(state.Index)));

    public static IO<int> PurgeUnused(RhinoDoc doc) => Commits.Write(doc, IO.lift(doc.InstanceDefinitions.PurgeUnused));

    public static unsafe IO<int> PurgeCyclic(RhinoDoc doc)
        => Native.Available
            ? Commits.Write(doc, IO.lift(() => Native.Value<int>(doc.RuntimeSerialNumber, purged => DocumentNative.rhino_block_purge_cyclic(doc.RuntimeSerialNumber, purged))))
            : IO.fail<int>(Native.Unavailable);

    public static IO<Unit> Undelete(RhinoDoc doc, Guid definition)
        => Edit(doc, definition, local => {
            int index = local.Index;
            return Created(doc, Calls.Accepted(() => doc.InstanceDefinitions.Undelete(index)).Map(_ => index)).Map(static _ => unit);
        }, ignoreDeleted: false);

    public static IO<Unit> Compact(RhinoDoc doc, bool ignoreUndoRecords = false) => Commits.Write(doc, IO.lift(() => doc.InstanceDefinitions.Compact(ignoreUndoRecords)));
}
