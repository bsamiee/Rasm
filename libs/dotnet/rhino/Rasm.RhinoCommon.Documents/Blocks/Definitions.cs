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

public sealed record DefinitionGraph {
    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Nesting { get; }

    public HashMap<Guid, Seq<Guid>> Placements { get; }

    public HashMap<Guid, Seq<Guid>> ArrowBlocks { get; }

    public HashMap<Guid, string> EmptyLinked { get; }

    public Seq<(Guid Container, Guid Member, Guid Definition)> Dangling { get; }

    private DefinitionGraph(
        Seq<Guid> definitions, Seq<(Guid Container, Guid Member, Guid Definition)> nested, HashMap<Guid, Seq<Guid>> placements, Seq<(Guid Block, Guid User)> arrows,
        HashMap<Guid, string> emptyLinked, Seq<(Guid Container, Guid Member, Guid Definition)> dangling) {
        ILookup<Guid, SEquatableEdge<Guid>> outEdges = nested.ToLookup(static member => member.Definition, static member => new SEquatableEdge<Guid>(member.Definition, member.Container));
        Nesting = definitions.ToBidirectionalGraph(vertex => outEdges[vertex], allowParallelEdges: false).ToArrayBidirectionalGraph();
        ArrowBlocks = toHashMap(arrows.GroupBy(static pair => pair.Block, static pair => pair.User).Select(static group => (group.Key, toSeq(group.Distinct()).Strict())));
        (Placements, EmptyLinked, Dangling) = (placements, emptyLinked, dangling.Strict());
    }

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

    internal static DefinitionGraph Of(RhinoDoc doc, Seq<InstanceDefinition> definitions) {
        Seq<Guid> ids = definitions.Map(static definition => definition.Id).Strict();
        HashSet<Guid> known = toHashSet(ids);
        ILookup<bool, (Guid Container, Guid Member, Guid Definition)> members = definitions.Bind(static definition => Conversions.Rows(definition.GetObjects())
            .Choose(member => member.Geometry is InstanceReferenceGeometry placed ? Some((Container: definition.Id, Member: member.Id, Definition: placed.ParentIdefId)) : None))
            .ToLookup(member => known.Contains(member.Definition));
        return new(ids, toSeq(members[true]),
            toHashMap(definitions.Map(static definition => (definition.Id, Placed: Conversions.Rows(definition.GetReferences(wheretoLook: 0)).Map(static instance => instance.Id).Strict()))
                .Filter(static row => !row.Placed.IsEmpty)),
            Arrows(doc),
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
        return new(
            toSeq(archive.Components.Vertices).Filter(static vertex => vertex.Type is ModelComponentType.InstanceDefinition).Map(static vertex => vertex.Id).Strict(),
            toSeq(from instance in instances[true]
                  from container in containers[instance.Source.Id]
                  select (Container: container, Member: instance.Source.Id, Definition: instance.Target.Id)),
            toHashMap(instances[false].GroupBy(static instance => instance.Target.Id, static instance => instance.Source.Id).Select(static placed => (placed.Key, toSeq(placed).Strict()))),
            arrows,
            archive.Sources.Filter((id, _) => !filled.Contains(id)),
            from link in archive.Dangling
            where link.Kind == RelationKind.InstanceOf
            from container in toSeq(containers[link.Source])
            from definition in link.Reference.ToOption().ToSeq()
            select (Container: container, Member: link.Source, Definition: definition));
    }

    internal static Seq<(Guid Block, Guid User)> Arrows(RhinoDoc doc)
        => DimensionStyles.Table.Live(doc).Bind(static style => RelationKind.Arrows(style).Map(arrow => (Block: arrow.Target, User: style.Id)))
            + Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
                ObjectTypeFilter = ObjectType.Annotation,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
                IdefObjects = true,
                ReferenceObjects = true,
                IncludeMarkups = true,
            })).Bind(drawn => (drawn.Geometry is AnnotationBase annotation ? RelationKind.Arrows(annotation, id => doc.DimStyles.Find(id, ignoreDeleted: false)) : [])
                .Map(arrow => (Block: arrow.Target, User: drawn.Id)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Definitions {
    private static readonly System.Collections.Generic.IEqualityComparer<string> s_names = ComponentRef.Names<InstanceDefinition>();

    private static readonly EditStage<ObjectAttributes> s_dress = new(
        Copy: static held => Calls.Of(held.Duplicate), Unchanged: ComponentContent.Same, Commit: static (_, staged) => IO.pure(staged));

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "IsDrawing")]
    private static extern bool IsClippingDrawing([UnsafeAccessorType("Rhino.Geometry.ClippingDrawingTags, RhinoCommon")] object? owner, InstanceDefinitionGeometry instanceDefinition);

    // --- [FACTS]

    extension(InstanceDefinitionArchiveFileStatus status) {
        public bool Outdated
            => status is InstanceDefinitionArchiveFileStatus.LinkedFileIsNewer or InstanceDefinitionArchiveFileStatus.LinkedFileIsOlder or InstanceDefinitionArchiveFileStatus.LinkedFileIsDifferent;
    }

    extension(InstanceDefinitionGeometry definition) {
        public bool HasRelativePath => Conversions.Present(definition.SourceArchiveRelativePath).IsSome;
    }

    extension(InstanceDefinition definition) {
        public bool Hidden => definition.Name.StartsWith('*');

        public IO<bool> ClippingDrawing => IO.lift(() => IsClippingDrawing(owner: null, definition)).OnMainThread;

        public IO<UInt128> Key(RhinoDoc doc)
            => (from id in IO.lift(() => definition.Id)
                from local in Local(doc, id)
                from members in Conversions.Rows(local.GetObjects()).MapM(member => Member(doc, member))
                let archive = Conversions.Present(local.IsLinkedType, local.SourceArchive).Bind(path => References.Resolve(Conversions.Present(path), host: Links.Holder(doc)))
                    .Map(static path => ContentHash.CreateFromFile(path.To()).Sha1ContentHash).IfNone([])
                let metadata = DefinitionMetadata.Of(local)
                let userStrings = toSeq(UserText.Of(local.GetUserStrings()).AsEnumerable<(string Key, string Value)>().OrderBy(static pair => pair.Key, StringComparer.Ordinal))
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

    public static IO<Option<InstanceDefinition>> Find(RhinoDoc doc, ComponentRef<InstanceDefinition> address, bool deleted = false)
        => Scopes.Acquired(address.TryFind(doc.InstanceDefinitions, deleted)).OnMainThread;

    public static IO<Seq<InstanceDefinition>> Live(RhinoDoc doc)
        => Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)))).OnMainThread;

    public static IO<string> GetUnusedName(RhinoDoc doc, Option<string> prefix = default)
        => IO.lift(() => prefix.Match(
            Some: value => doc.InstanceDefinitions.GetUnusedInstanceDefinitionName(value),
            None: doc.InstanceDefinitions.GetUnusedInstanceDefinitionName)).OnMainThread;

    public static IO<(int Total, int TopLevel, int Nested)> UseCount(RhinoDoc doc, Guid definition)
        => Local(doc, definition).Map(static local => (Total: local.UseCount(out int top, out int nested), TopLevel: top, Nested: nested)).Bracket().OnMainThread;

    public static IO<Seq<Guid>> Containers(RhinoDoc doc, Guid definition)
        => (from local in Local(doc, definition)
            from rows in Scopes.Acquired(IO.lift(() => Conversions.Rows(local.GetContainers())))
            select rows.Map(static row => row.Id).Strict()).Bracket().OnMainThread;

    public static IO<int> Uses(RhinoDoc doc, Guid definition, Guid candidate)
        => (from local in Local(doc, definition)
            from target in Local(doc, candidate)
            select local.UsesDefinition(target.Index)).Bracket().OnMainThread;

    public static IO<bool> IsArrowBlock(RhinoDoc doc, Guid definition)
        => IO.lift(() => DefinitionGraph.Arrows(doc).Exists(arrow => arrow.Block == definition)).OnMainThread;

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

    public static IO<Unit> Export(RhinoDoc doc, Guid definition, FilePath target)
        => Local(doc, definition).Bind(local => Calls.Accepted(() => doc.InstanceDefinitions.Export(local.Index, target.To()))).Bracket().OnMainThread;

    // --- [REMOVALS]

    public static IO<Unit> Remove(RhinoDoc doc, Guid definition, Prune prune, bool deleteReferences = false)
        => Edit(doc, definition, local => {
            int index = local.Index;
            IO<Unit> free = IO.lift(() => Fault.Unless(
                !DefinitionGraph.Arrows(doc).Exists(arrow => arrow.Block == definition) && (deleteReferences || !(local.InUse(1) || local.InUse(2))), RhinoReason.Taken, definition));
            return free >> Removed(doc, index, prune, deleteReferences);
        });

    internal static IO<Unit> Removed(RhinoDoc doc, int index, Prune prune, bool deleteReferences = false)
        => prune.Switch(
            (Doc: doc, Index: index, References: deleteReferences),
            delete: static state => EditTransaction.Recorded(
                Calls.Accepted(() => state.Doc.InstanceDefinitions.Delete(state.Index, state.References, quiet: true)),
                _ => Calls.Accepted(() => state.Doc.InstanceDefinitions.Undelete(state.Index))),
            purge: static state => Calls.Accepted(() => state.Doc.InstanceDefinitions.Purge(state.Index)));

    public static unsafe IO<int> PurgeCyclic(RhinoDoc doc)
        => Native.Available
            ? Commits.Write(doc, IO.lift(() => Native.Value<int>(doc.RuntimeSerialNumber, purged => DocumentNative.rhino_block_cyclic_purge(doc.RuntimeSerialNumber, purged))))
            : IO.fail<int>(Native.Unavailable);

    public static IO<Unit> Undelete(RhinoDoc doc, Guid definition)
        => Edit(doc, definition, local => {
            int index = local.Index;
            return Created(doc, Calls.Accepted(() => doc.InstanceDefinitions.Undelete(index)).Map(_ => index)).Map(static _ => unit);
        }, ignoreDeleted: false);

    public static IO<Unit> Compact(RhinoDoc doc, bool ignoreUndoRecords = false) => Commits.Write(doc, IO.lift(() => doc.InstanceDefinitions.Compact(ignoreUndoRecords)));

    // --- [PLANNING]

    public static IO<Seq<RowPlan<InstanceDefinition, PlannedDefinition>>> Plan(RhinoDoc doc, Seq<PlannedDefinition> definitions, Option<Prune> prune = default)
        => (from rows in Live(doc)
            from unique in IO.lift(Conversions.Unique(definitions, static spec => spec.Metadata.Name, s_names))
            let references = unique.ToDictionary(static spec => spec.Metadata.Name, static spec => spec.Nested, s_names)
            from ordered in IO.lift(RowPlan.Ordered(unique, static spec => spec.Metadata.Name, spec => references[spec.Metadata.Name], s_names))
            let available = rows.Map(static row => row.Name).Concat(references.Keys).ToHashSet(s_names)
            from valid in IO.lift(ordered.Traverse(spec => spec switch {
                PlannedDefinition.Embedded embedded => Calls.Each(embedded.Members, (member, index) => member.Valid(available, index)).Map(static _ => unit),
                PlannedDefinition.FromFile source => Links.Beside(doc, source.Path, source.Relative).Map(static _ => unit),
            }).As())
            from steps in RowPlan.Of(rows.Filter(static row => !row.IsReference), ordered, static row => row.Name, static spec => spec.Metadata.Name, s_names, prune,
                (row, spec) => Stored(doc, row, spec).Map(stored => stored.Same && DefinitionMetadata.Of(row) == spec.Metadata))
            let pending = steps.Filter(static step => step is not RowPlan<InstanceDefinition, PlannedDefinition>.Remove).Strict()
            let removed = prune.ToSeq().Bind(mode => {
                System.Collections.Generic.HashSet<string> placed = references.Values.SelectMany(static nested => nested).ToHashSet(s_names);
                HashSet<Guid> retained = toHashSet(ordered.OfType<PlannedDefinition.Embedded>().SelectMany(static spec => spec.Members)
                    .OfType<PlannedMember.Shape>().Select(static member => member.Geometry).OfType<InstanceReferenceGeometry>().Select(static geometry => geometry.ParentIdefId));
                HashMap<Guid, RowPlan<InstanceDefinition, PlannedDefinition>.Remove> stale = toHashMap(steps.OfType<RowPlan<InstanceDefinition, PlannedDefinition>.Remove>()
                    .Where(remove => !placed.Contains(remove.Row.Name) && !retained.Contains(remove.Row.Id)).Select(static remove => (remove.Row.Id, remove)));
                HashSet<Guid> rewritten = mode == Prune.Purge ? [] : toHashSet(pending.OfType<RowPlan<InstanceDefinition, PlannedDefinition>.Change>()
                    .Where(static change => change.Spec is PlannedDefinition.Embedded).Select(static change => change.Row.Id));
                return stale.IsEmpty
                    ? Seq<RowPlan<InstanceDefinition, PlannedDefinition>.Remove>()
                    : DefinitionGraph.Of(doc, rows).Removable(toHashSet(stale.Keys), rewritten).Choose(stale.Find);
            })
            select (pending + removed.Map<RowPlan<InstanceDefinition, PlannedDefinition>>(static remove => remove)).Strict()).Bracket().OnMainThread;

    // --- [CHANGES]

    public static IO<RowChanges> Apply(RhinoDoc doc, Seq<RowPlan<InstanceDefinition, PlannedDefinition>> plan)
        => RowPlan.Apply(doc, plan,
            create: spec => Put(doc, None, spec, []).Map(static row => ComponentIdentity.Of(row)),
            change: (row, spec) =>
                from live in Local(doc, row.Id)
                from stored in Stored(doc, live, spec)
                from written in stored.Same ? IO.pure(live) : Put(doc, Some(live), spec, stored.Origins)
                from described in unless(DefinitionMetadata.Of(written) == spec.Metadata, Described(doc, written, spec.Metadata)).As()
                select Some(ComponentIdentity.Of(written)),
            remove: (row, prune) =>
                from live in Local(doc, row.Id)
                let identity = ComponentIdentity.Of(live)
                from removed in Removed(doc, live.Index, prune)
                select Some(identity)).OnMainThread;

    public static IO<RowChanges> Reconcile(RhinoDoc doc, Seq<PlannedDefinition> definitions, Option<Prune> prune = default)
        => Commits.Write(doc, Plan(doc, definitions, prune).Bind(plan => Apply(doc, plan)));

    private static IO<InstanceDefinition> Put(RhinoDoc doc, Option<InstanceDefinition> live, PlannedDefinition planned, Seq<Option<RhinoObject>> origins) {
        Option<InstanceDefinition> linked = live.Filter(static row => row.IsLinkedType);
        return planned switch {
            PlannedDefinition.Embedded embedded =>
                (from members in embedded.Members.Map((member, index) => member.In(doc, index, embedded.Offset, origins.At(index).Bind(identity))).MapM(identity)
                 from freed in linked.Traverse(row => Links.Own(doc, row)).As()
                 from row in Defined(doc, embedded.Metadata, embedded.BasePoint,
                     members.Map(static member => member.Geometry), members.Map(static member => member.Attributes), live)
                 select row).Bracket(),
            PlannedDefinition.FromFile source => linked.Filter(row => row.SkipNestedLinkedDefinitions == source.SkipNested).Match(
                Some: row => {
                    bool loaded = source.Loads(row);
                    return from relinked in unless(loaded && row.HasRelativePath == source.Relative,
                               Links.Relink(doc, row, source.Path, source.Update, source.Layers, source.Relative)).As()
                           from reloaded in unless(loaded && !row.ArchiveFileStatus.Outdated, Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(row))).As()
                           select row;
                },
                None: () =>
                    from made in Links.Load(doc, source, live, live.IsSome ? InstanceDefinitionNameConflictResolution.Redefine : InstanceDefinitionNameConflictResolution.KeepCurrent)
                    from named in IO.lift(Fault.Unless(s_names.Equals(made.Name, source.Metadata.Name), RhinoReason.Taken, (source.Path, made.Name)))
                    select made),
        };
    }

    // --- [COMPARISON]

    private static IO<(bool Same, Seq<Option<RhinoObject>> Origins)> Stored(RhinoDoc doc, InstanceDefinition live, PlannedDefinition planned)
        => planned switch {
            PlannedDefinition.Embedded embedded =>
                from shapes in embedded.Members.MapM(member => member.Shaped(doc)
                    .Bind(shaped => shaped.Traverse(shape => Offset(shape, embedded.Offset)).As()))
                from paired in IO.lift(() => Paired(live, shapes, doc.ModelAbsoluteTolerance))
                from same in paired.Whole && !live.IsLinkedType
                    ? embedded.Members.Zip(paired.Origins.Somes()).ForAllM(pair => pair.First.Wears(doc, embedded.Offset, pair.Second))
                    : IO.pure(value: false)
                select (same, paired.Origins),
            PlannedDefinition.FromFile source => IO.lift(() => (source.Loads(live)
                && live.SkipNestedLinkedDefinitions == source.SkipNested
                && (!live.IsLinkedType || live.HasRelativePath == source.Relative)
                && !live.ArchiveFileStatus.Outdated, Seq<Option<RhinoObject>>())),
        };
}
