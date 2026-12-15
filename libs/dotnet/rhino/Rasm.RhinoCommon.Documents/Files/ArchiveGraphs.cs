using QuikGraph;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RelationKind {
    public static readonly RelationKind OnLayer = new(ModelComponentType.Layer);
    public static readonly RelationKind UsesMaterial = new(ModelComponentType.Material);
    public static readonly RelationKind UsesLinetype = new(ModelComponentType.LinePattern);
    public static readonly RelationKind UsesHatchPattern = new(ModelComponentType.HatchPattern);
    public static readonly RelationKind UsesDimensionStyle = new(ModelComponentType.DimStyle);
    public static readonly RelationKind InGroup = new(ModelComponentType.Group);
    public static readonly RelationKind InstanceOf = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind MemberOf = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind ChildOf = new(ModelComponentType.Layer);
    public static readonly RelationKind LayerMaterial = new(ModelComponentType.Material);
    public static readonly RelationKind LayerLinetype = new(ModelComponentType.LinePattern);

    public ModelComponentType Target { get; }
}

public sealed record ComponentRelation(ComponentIdentity Source, ComponentIdentity Target, RelationKind Kind) : IEdge<ComponentIdentity>;

public sealed record DanglingLink(Guid Source, RelationKind Kind, Either<int, Guid> Reference);

public sealed record ArchiveDiff(HashSet<ComponentIdentity> Added, HashSet<ComponentIdentity> Removed, HashSet<ComponentRelation> Linked, HashSet<ComponentRelation> Unlinked);

public sealed record ArchiveGraph(IBidirectionalGraph<ComponentIdentity, ComponentRelation> Components, Seq<DanglingLink> Dangling, HashMap<Guid, string> Sources) {
    private static readonly FrozenSet<ModelComponentType> s_targets = RelationKind.Items.Select(static kind => kind.Target).ToFrozenSet();

    // --- [MEASURES]

    public Seq<ComponentIdentity> Unreferenced => toSeq(Components.Vertices.Where(vertex => s_targets.Contains(vertex.Type) && Components.IsInEdgesEmpty(vertex))).Strict();

    public HashMap<RelationKind, int> Coverage => LanguageExt.HashMap.createRange(Components.Edges.CountBy(static edge => edge.Kind));

    public ArchiveDiff Since(ArchiveGraph earlier)
        => new(
            toHashSet(Components.Vertices.Where(vertex => !earlier.Components.ContainsVertex(vertex))),
            toHashSet(earlier.Components.Vertices.Where(vertex => !Components.ContainsVertex(vertex))),
            toHashSet(Components.Edges.Where(edge => !earlier.Components.ContainsEdge(edge))),
            toHashSet(earlier.Components.Edges.Where(edge => !Components.ContainsEdge(edge))));

    // --- [READS]

    public static IO<ArchiveGraph> Of(File3dm model)
        => from rows in IO.lift(() => Seq<System.Collections.Generic.IEnumerable<ModelComponent>>(
                   model.AllLayers, model.AllMaterials, model.AllLinetypes, model.AllHatchPatterns, model.AllDimStyles, model.AllGroups, model.AllInstanceDefinitions, model.Objects)
               .SelectMany(static table => Conversions.Rows(table))
               .Select(static row => (Identity: ComponentIdentity.Of(row), row.Index, row.IsSystemComponent, Links: Links(row), Source: Source(row)))
               .ToArray())
           let vertices = rows.Where(static row => !row.IsSystemComponent).ToArray()
           let byId = vertices.ToLookup(static row => row.Identity.Id, static row => row.Identity)
           let byIndex = vertices.ToLookup(static row => (row.Identity.Type, row.Index), static row => row.Identity)
           let links = toSeq(rows.SelectMany(static row => row.Links).Select(link => (
                   from source in Optional(byId[link.Source].FirstOrDefault())
                   from target in Optional(link.Reference.Match(
                       Left: index => byIndex[(link.Kind.Target, index)].FirstOrDefault(),
                       Right: id => byId[id].FirstOrDefault(found => found.Type == link.Kind.Target)))
                   select new ComponentRelation(source, target, link.Kind)).ToEither(link)).ToArray()).PartitionSequence()
           let edges = links.Rights.ToLookup(static edge => edge.Source)
           select new ArchiveGraph(
               vertices.Select(static row => row.Identity).ToBidirectionalGraph(vertex => edges[vertex], allowParallelEdges: true),
               links.Lefts,
               toHashMap(toSeq(rows).Choose(static row => row.Source)));

    private static Seq<DanglingLink> Links(ModelComponent component)
        => component switch {
            File3dmObject { Id: var id, Attributes: var held, Geometry: var geometry } => Seq(
                    Link(id, RelationKind.OnLayer, held.LayerIndex),
                    Link(id, RelationKind.UsesMaterial, Conversions.Present(held.MaterialSource is ObjectMaterialSource.MaterialFromObject, held.MaterialIndex).Bind(Conversions.Present)),
                    Link(id, RelationKind.UsesLinetype, Conversions.Present(held.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject, held.LinetypeIndex).Bind(Conversions.Present)),
                    geometry switch {
                        Hatch hatch => Link(id, RelationKind.UsesHatchPattern, hatch.PatternIndex),
                        AnnotationBase annotation => Link(id, RelationKind.UsesDimensionStyle, annotation.DimensionStyleId),
                        InstanceReferenceGeometry placed => Link(id, RelationKind.InstanceOf, placed.ParentIdefId),
                        _ => None,
                    }).Somes() + Conversions.Rows(held.GetGroupList()).Choose(group => Link(id, RelationKind.InGroup, group)).Strict(),
            Layer layer => Seq(
                Link(layer.Id, RelationKind.ChildOf, layer.ParentLayerId),
                Link(layer.Id, RelationKind.LayerMaterial, layer.RenderMaterialIndex),
                Link(layer.Id, RelationKind.LayerLinetype, layer.LinetypeIndex)).Somes(),
            InstanceDefinitionGeometry definition => Conversions.Rows(definition.GetObjectIds()).Choose(member => Link(member, RelationKind.MemberOf, definition.Id)).Strict(),
            _ => [],
        };

    private static Option<(Guid Id, string Archive)> Source(ModelComponent component)
        => component is InstanceDefinitionGeometry { IsLinkedType: true } definition ? Some((definition.Id, definition.SourceArchive)) : None;

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, int index) => Link(source, kind, Conversions.Present(index));

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, Option<int> index) => index.Map(held => new DanglingLink(source, kind, held));

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, Guid id) => Conversions.Present(id).Map(held => new DanglingLink(source, kind, held));
}
