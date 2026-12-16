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
        => Nesting.Components.Rev().Fold((Clear: HashSet<Guid>(), Removed: Seq<Guid>()), (held, component) => {
            HashSet<Guid> reached = held.Clear.AddRange(component);
            bool removed = component.ForAll(id => stale.Contains(id) && !Placements.ContainsKey(id) && Nesting.OutEdges(id).All(edge => reached.Contains(edge.Target)));
            return (removed || component.ForAll(rewritten.Contains) ? reached : held.Clear, removed ? held.Removed + component : held.Removed);
        }).Removed;

    // --- [SOURCES]

    public static IO<DefinitionGraph> Read(RhinoDoc doc)
        => from definitions in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)))
           let known = toHashSet(definitions.Map(static definition => definition.Id))
           let members = (from definition in definitions
                          from member in Conversions.Rows(definition.GetObjects())
                          from placed in member.Geometry is InstanceReferenceGeometry reference ? Seq(reference) : []
                          select new MemberReference(definition.Id, member.Id, placed.ParentIdefId)).ToLookup(member => known.Contains(member.Definition))
           select Of(
               definitions.Map(static definition => definition.Id).Strict(),
               toSeq(members[true]),
               toHashMap(definitions.Map(static definition => (definition.Id, Placed: Conversions.Rows(definition.GetReferences(wheretoLook: 0)).Map(static instance => instance.Id).Strict()))
                   .Filter(static row => !row.Placed.IsEmpty)),
               toHashMap(definitions.Filter(static definition => definition.IsLinkedType && definition.ObjectCount is 0)
                   .Choose(static definition => Conversions.Present(definition.SourceArchive).Map(path => (definition.Id, path)))),
               toSeq(members[false]));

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

        public bool ClippingDrawing => Conversions.Present(definition.GetUserString("SectionTools")).IsSome;

        public IO<UInt128> Key(RhinoDoc doc)
            => from objects in IO.lift(() => Conversions.Rows(definition.GetObjects()))
               from members in objects.MapM(member => Member(doc, member))
               from archive in IO.lift(() => definition.IsLinkedType ? ContentHash.CreateFromFile(definition.SourceArchive).Sha1ContentHash : [])
               let metadata = DefinitionMetadata.Of(definition)
               select ContentKeys.Of("instance-definition", stream => stream
                   .Text(metadata.Name)
                   .Rows(metadata.Description.ToSeq(), static (row, text) => row.Text(text))
                   .Rows(metadata.Url.ToSeq(), static (row, text) => row.Text(text))
                   .Rows(metadata.UrlDescription.ToSeq(), static (row, text) => row.Text(text))
                   .Integer((int)definition.UpdateType)
                   .Integer((int)definition.LayerStyle)
                   .Integer(Convert.ToInt32(definition.SkipNestedLinkedDefinitions))
                   .Integer((int)definition.UnitSystem)
                   .Rows(members, static (row, member) => row.Integer(member.Shape).Text(member.Dress).Rows(member.References, static (held, text) => held.Text(text)))
                   .Bytes(archive));

        public IO<Bitmap> Preview(RhinoDoc doc, Guid displayMode, DefinedViewportProjection projection, IsometricCamera camera, bool decorations, Size pixels)
            => (from id in IO.lift(() => definition.Id)
                from local in use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.FindId(id), subject: id)))
                from image in Products.Of(() => local.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling: true))
                select image).Bracket().OnMainThread;
    }

    // --- [EDITS]

    public static IO<Unit> Move(RhinoDoc doc, Guid definition, Plane insertion, bool keepPlaced = true)
        => (from local in use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.FindId(definition), subject: definition)))
            from placed in IO.lift(() => keepPlaced ? Conversions.Rows(local.GetReferences(wheretoLook: 0)) : [])
            from moved in IO.lift(() => Fault.Unless(doc.InstanceDefinitions.ModifyInsertionPlane(local.Index, insertion), RhinoReason.Declined, definition))
            let origin = Transform.PlaneToPlane(Plane.WorldXY, insertion)
            from kept in placed.MapM(instance => IO.lift(() => Fault.Unless(
                instance.InstanceXform.TryGetInverse(out Transform inverse) && doc.Objects.Transform(instance.Id, instance.InstanceXform * origin * inverse, deleteOriginal: true) != Guid.Empty,
                RhinoReason.Declined, instance.Id)))
            select unit).Bracket();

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
