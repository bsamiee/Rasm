using System.Drawing;
using QuikGraph;
using Rasm.Data;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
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

    private DefinitionGraph(ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> nesting, HashMap<Guid, Seq<Guid>> placements, HashMap<Guid, string> emptyLinked, Seq<MemberReference> dangling)
        => (Nesting, Placements, EmptyLinked, Dangling) = (nesting, placements, emptyLinked, dangling);

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Nesting { get; }

    public HashMap<Guid, Seq<Guid>> Placements { get; }

    public HashMap<Guid, string> EmptyLinked { get; }

    public Seq<MemberReference> Dangling { get; }

    // --- [ORDER]

    public Seq<Guid> Removable(HashSet<Guid> stale, HashSet<Guid> rewritten)
        => Nesting.Components.All.Rev().Fold((Clear: HashSet<Guid>(), Removed: Seq<Guid>()), (held, component) => {
            HashSet<Guid> reached = held.Clear.AddRange(component);
            bool removed = component.ForAll(id => stale.Contains(id) && !Placements.ContainsKey(id) && Nesting.OutEdges(id).All(edge => reached.Contains(edge.Target)));
            return (removed || component.ForAll(rewritten.Contains) ? reached : held.Clear, removed ? held.Removed + component : held.Removed);
        }).Removed;

    // --- [SOURCES]

    public static IO<DefinitionGraph> Read(RhinoDoc doc) => IO.lift(() => Of(Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)))).OnMainThread;

    internal static DefinitionGraph Of(Seq<InstanceDefinition> definitions) {
        Seq<Guid> ids = definitions.Map(static definition => definition.Id).Strict();
        HashSet<Guid> known = toHashSet(ids);
        ILookup<bool, MemberReference> members = definitions.Bind(static definition => Conversions.Rows(definition.GetObjects())
            .Choose(member => member.Geometry is InstanceReferenceGeometry placed ? Some(new MemberReference(definition.Id, member.Id, placed.ParentIdefId)) : None))
            .ToLookup(member => known.Contains(member.Definition));
        return Of(ids, toSeq(members[true]),
            toHashMap(definitions.Map(static definition => (definition.Id, Placed: Conversions.Rows(definition.GetReferences(wheretoLook: 0)).Map(static instance => instance.Id).Strict()))
                .Filter(static row => !row.Placed.IsEmpty)),
            toHashMap(definitions.Filter(static definition => definition.IsLinkedType && definition.ObjectCount is 0)
                .Choose(static definition => Conversions.Present(definition.SourceArchive).Map(path => (definition.Id, path)))),
            toSeq(members[false]));
    }

    public static DefinitionGraph Of(ArchiveGraph archive) {
        ILookup<RelationKind, ComponentRelation> relations = archive.Components.Edges.ToLookup(static edge => edge.Kind);
        ILookup<Guid, Guid> containers = relations[RelationKind.MemberOf].ToLookup(static edge => edge.Source.Id, static edge => edge.Target.Id);
        ILookup<bool, ComponentRelation> instances = relations[RelationKind.InstanceOf].ToLookup(instance => containers.Contains(instance.Source.Id));
        HashSet<Guid> filled = toHashSet(relations[RelationKind.MemberOf].Select(static edge => edge.Target.Id));
        return Of(
            toSeq(archive.Components.Vertices).Filter(static vertex => vertex.Type is ModelComponentType.InstanceDefinition).Map(static vertex => vertex.Id).Strict(),
            toSeq(from instance in instances[true]
                  from container in containers[instance.Source.Id]
                  select new MemberReference(container, instance.Source.Id, instance.Target.Id)),
            toHashMap(instances[false].GroupBy(static instance => instance.Target.Id, static instance => instance.Source.Id).Select(static placed => (placed.Key, toSeq(placed).Strict()))),
            archive.Sources.Filter((id, _) => !filled.Contains(id)),
            from link in archive.Dangling
            where link.Kind == RelationKind.InstanceOf
            from container in toSeq(containers[link.Source])
            from definition in link.Reference.ToOption().ToSeq()
            select new MemberReference(container, link.Source, definition));
    }

    private static DefinitionGraph Of(Seq<Guid> definitions, Seq<MemberReference> nested, HashMap<Guid, Seq<Guid>> placements, HashMap<Guid, string> emptyLinked, Seq<MemberReference> dangling) {
        ILookup<Guid, SEquatableEdge<Guid>> outEdges = nested.ToLookup(static member => member.Definition, static member => new SEquatableEdge<Guid>(member.Definition, member.Container));
        return new DefinitionGraph(definitions.ToBidirectionalGraph(vertex => outEdges[vertex], allowParallelEdges: false).ToArrayBidirectionalGraph(), placements, emptyLinked, dangling.Strict());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Definitions {

    // --- [FACTS]

    extension(InstanceDefinitionArchiveFileStatus status) {
        public bool Outdated
            => status is InstanceDefinitionArchiveFileStatus.LinkedFileIsNewer or InstanceDefinitionArchiveFileStatus.LinkedFileIsOlder or InstanceDefinitionArchiveFileStatus.LinkedFileIsDifferent;
    }

    extension(InstanceDefinition definition) {
        public bool Hidden => definition.Name.StartsWith('*');

        public unsafe IO<bool> ClippingDrawing
            => IO.lift(() => Native.Available
                ? Native.Value<bool>(definition.Id, drawing => DocumentNative.rhino_definition_clipping_drawing_read(definition.ModelSerialNumber, definition.Id, drawing))
                : !string.IsNullOrEmpty(definition.GetUserString("SectionTools"))).OnMainThread;

        public IO<UInt128> Key(RhinoDoc doc)
            => (from id in IO.lift(() => definition.Id)
                from local in Local(doc, id)
                from members in Conversions.Rows(local.GetObjects()).MapM(member => Member(doc, member))
                let archive = local.IsLinkedType ? ContentHash.CreateFromFile(local.SourceArchive).Sha1ContentHash : []
                let metadata = DefinitionMetadata.Of(local)
                select ContentKeys.Of("instance-definition", stream => stream
                    .Text(metadata.Name)
                    .Rows(metadata.Description.ToSeq(), static (row, text) => row.Text(text))
                    .Rows(metadata.Url.ToSeq(), static (row, text) => row.Text(text))
                    .Rows(metadata.UrlDescription.ToSeq(), static (row, text) => row.Text(text))
                    .Integer((int)local.UpdateType)
                    .Integer((int)local.LayerStyle)
                    .Integer(Convert.ToInt32(local.SkipNestedLinkedDefinitions))
                    .Integer((int)local.UnitSystem)
                    .Rows(members, static (row, member) => row.Integer(member.Shape).Text(member.Dress).Rows(member.References, static (held, text) => held.Text(text)))
                    .Bytes(archive))).Bracket().OnMainThread;

        public IO<Bitmap> Preview(RhinoDoc doc, Guid displayMode, DefinedViewportProjection projection, IsometricCamera camera, bool decorations, Size pixels, bool applyDpiScaling = true)
            => (from id in IO.lift(() => definition.Id)
                from local in Local(doc, id)
                from image in Calls.Of(() => local.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling))
                select image).Bracket().OnMainThread;
    }

    internal static IO<InstanceDefinition> Local(RhinoDoc doc, Guid id)
        => use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true), subject: id)));

    // --- [EDITS]

    public static IO<Unit> Move(RhinoDoc doc, Guid definition, Plane insertion, bool keepPlaced = true)
        => (from local in Local(doc, definition)
            from valid in IO.lift(Fault.Unless(insertion.IsValid, RhinoReason.Invalid, insertion))
            let origin = Transform.PlaneToPlane(Plane.WorldXY, insertion)
            let placed = keepPlaced ? Conversions.Rows(local.GetReferences(wheretoLook: 0)) : []
            from moves in IO.lift(Calls.Each(placed, (instance, index) => {
                Transform placement = instance.InstanceXform;
                return Fault.Unless(placement.TryGetInverse(out Transform inverse), RhinoReason.Declined, instance.Id, index)
                    .Map(_ => (instance.Id, Compensation: placement * origin * inverse));
            }))
            from moved in IO.lift(() => Fault.Unless(doc.InstanceDefinitions.ModifyInsertionPlane(local.Index, insertion), RhinoReason.Declined, definition))
            from kept in moves.MapM(move => IO.lift(() => Fault.Unless(doc.Objects.Transform(move.Id, move.Compensation, deleteOriginal: true) != Guid.Empty, RhinoReason.Declined, move.Id)))
            select unit).Bracket().OnMainThread;

    // --- [MEMBERS]

    private static IO<(uint Shape, string Dress, Seq<string> References)> Member(RhinoDoc doc, RhinoObject member)
        => (from dress in use(() => member.Attributes.Duplicate())
            let references = Seq(
                Conversions.Unset(Optional(doc.Layers.FindIndex(dress.LayerIndex)).Map(static row => row.FullPath)),
                Conversions.Unset(Optional(doc.Linetypes.FindIndex(dress.LinetypeIndex)).Map(static row => row.Name)),
                Conversions.Unset(Optional(doc.Materials.FindIndex(dress.MaterialIndex)).Map(static row => $"{row.Id}")))
            from cleared in IO.lift(() => {
                (dress.ObjectId, dress.LayerIndex, dress.LinetypeIndex, dress.MaterialIndex) = (Guid.Empty, 0, -1, -1);
                dress.RemoveFromAllGroups();
            })
            select (member.Geometry.DataCRC(0u), dress.ToJSON(new SerializationOptions()), references)).Bracket();
}
