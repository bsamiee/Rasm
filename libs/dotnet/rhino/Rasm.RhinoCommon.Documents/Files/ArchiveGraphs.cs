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

    public static readonly RelationKind UsesSectionStyle = new(ModelComponentType.SectionStyle);
    public static readonly RelationKind LayerSection = new(ModelComponentType.SectionStyle);
    public static readonly RelationKind SectionHatch = new(ModelComponentType.HatchPattern);
    public static readonly RelationKind SectionBoundary = new(ModelComponentType.LinePattern);
    public static readonly RelationKind ParentStyle = new(ModelComponentType.DimStyle);
    public static readonly RelationKind FirstArrow = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind SecondArrow = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind LeaderArrow = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind InMarkup = new(ModelComponentType.Markup);

    public ModelComponentType Target { get; }
}

public sealed record ComponentRelation(ComponentIdentity Source, ComponentIdentity Target, RelationKind Kind) : IEdge<ComponentIdentity>;

public sealed record DanglingLink(Guid Source, RelationKind Kind, Either<int, Guid> Reference);

public sealed record ArchiveDiff(HashSet<ComponentIdentity> Added, HashSet<ComponentIdentity> Removed, HashSet<ComponentRelation> Linked, HashSet<ComponentRelation> Unlinked);

public sealed record ArchiveGraph {
    private static readonly FrozenSet<ModelComponentType> s_targets = RelationKind.Items.Select(static kind => kind.Target).ToFrozenSet();

    public IBidirectionalGraph<ComponentIdentity, ComponentRelation> Components { get; }

    public Seq<DanglingLink> Dangling { get; }

    public HashMap<Guid, string> Sources { get; }

    public ArchiveGraph(IBidirectionalGraph<ComponentIdentity, ComponentRelation> components, Seq<DanglingLink> dangling, HashMap<Guid, string> sources) {
        Components = components.ToArrayBidirectionalGraph();
        Dangling = dangling.Strict();
        Sources = sources;
        Coverage = LanguageExt.HashMap.createRange(Components.Edges.CountBy(static edge => edge.Kind));
        Unreferenced = toSeq(Components.Vertices.Where(vertex => s_targets.Contains(vertex.Type) && Components.IsInEdgesEmpty(vertex))).Strict();
    }

    // --- [MEASURES]

    public Seq<ComponentIdentity> Unreferenced { get; }

    public HashMap<RelationKind, int> Coverage { get; }

    public ArchiveDiff Since(ArchiveGraph earlier) {
        HashSet<ComponentIdentity> before = toHashSet(earlier.Components.Vertices);
        HashSet<ComponentIdentity> after = toHashSet(Components.Vertices);
        HashSet<ComponentRelation> previous = toHashSet(earlier.Components.Edges);
        HashSet<ComponentRelation> current = toHashSet(Components.Edges);
        return new(after - before, before - after, current - previous, previous - current);
    }

    // --- [READS]

    public static IO<ArchiveGraph> Of(File3dm model)
        => IO.lift(() => {
            (ComponentIdentity Identity, int Index, Seq<DanglingLink> Links, Option<string> Archive)[] rows =
                [.. Seq<System.Collections.Generic.IEnumerable<ModelComponent>>(
                    model.AllLayers, model.AllMaterials, model.AllLinetypes, model.AllHatchPatterns, model.AllDimStyles, model.AllGroups,
                    model.AllSectionStyles, model.AllMarkups, model.AllInstanceDefinitions, model.Objects)
                    .SelectMany(static table => table)
                    .Where(static row => row is { IsSystemComponent: false })
                    .Select(static row => {
                        ComponentIdentity identity = ComponentIdentity.Of(row);
                        return (identity, row.Index, Links(row, identity.Id),
                            row is InstanceDefinitionGeometry { IsLinkedType: true } linked ? Conversions.Present(linked.SourceArchive) : Option<string>.None);
                    }),
                    .. model.AllLights.Where(static light => light is { IsSystemComponent: false })
                        .Select(static light => (new ComponentIdentity(light.Id, ModelComponentType.RenderLight), light.Index, Links(light, light.Id), Option<string>.None))];
            FrozenSet<ComponentIdentity> vertices = rows.Select(static row => row.Identity).ToFrozenSet();
            FrozenDictionary<(ModelComponentType, int), ComponentIdentity> indices = rows.Where(static row => row.Index >= 0 && s_targets.Contains(row.Identity.Type))
                .ToFrozenDictionary(static row => (row.Identity.Type, row.Index), static row => row.Identity);

            Either<DanglingLink, ComponentRelation> Resolve(ComponentIdentity origin, DanglingLink link) {
                ComponentIdentity source = link.Kind == RelationKind.MemberOf ? new(link.Source, ModelComponentType.ModelGeometry) : origin;
                Option<ComponentIdentity> target = link.Reference.Match(
                    Left: index => indices.TryGetValue((link.Kind.Target, index), out ComponentIdentity? found) ? Some(found) : Option<ComponentIdentity>.None,
                    Right: id => vertices.TryGetValue(new(id, link.Kind.Target), out ComponentIdentity? found) ? Some(found) : Option<ComponentIdentity>.None);
                return target.Filter(_ => link.Kind != RelationKind.MemberOf || vertices.Contains(source)).Map(held => new ComponentRelation(source, held, link.Kind)).ToEither(link);
            }

            (Seq<DanglingLink> dangling, Seq<ComponentRelation> edges) = toSeq(rows)
                .Bind(row => row.Links.Map(link => Resolve(row.Identity, link))).Strict().PartitionSequence();
            ILookup<ComponentIdentity, ComponentRelation> outgoing = edges.ToLookup(static edge => edge.Source);
            return new ArchiveGraph(
                rows.Select(static row => row.Identity).ToBidirectionalGraph(vertex => outgoing[vertex], allowParallelEdges: true),
                dangling,
                toHashMap(toSeq(rows).Choose(static row => row.Archive.Map(path => (row.Identity.Id, path)))));
        });

    private static Seq<DanglingLink> Links(ModelComponent component, Guid id)
        => component switch {
            File3dmObject { Attributes: var held, Geometry: var geometry } => Seq(
                Link(id, RelationKind.OnLayer, held.LayerIndex),
                held.MaterialSource is ObjectMaterialSource.MaterialFromObject ? Link(id, RelationKind.UsesMaterial, held.MaterialIndex) : None,
                held.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject ? Link(id, RelationKind.UsesLinetype, held.LinetypeIndex) : None,
                held.SectionAttributesSource is ObjectSectionAttributesSource.FromObject ? Link(id, RelationKind.UsesSectionStyle, held.SectionStyleIndex) : None,
                Link(id, RelationKind.InMarkup, held.MarkupId),
                geometry switch {
                    Hatch hatch => Link(id, RelationKind.UsesHatchPattern, hatch.PatternIndex),
                    AnnotationBase annotation => Link(id, RelationKind.UsesDimensionStyle, annotation.DimensionStyleId),
                    InstanceReferenceGeometry placed => Link(id, RelationKind.InstanceOf, placed.ParentIdefId),
                    _ => None,
                }).Somes() + Conversions.Rows(held.GetGroupList()).Choose(group => Link(id, RelationKind.InGroup, group)),
            Layer layer => Seq(
                Link(id, RelationKind.ChildOf, layer.ParentLayerId),
                Link(id, RelationKind.LayerMaterial, layer.RenderMaterialIndex),
                Link(id, RelationKind.LayerLinetype, layer.LinetypeIndex),
                Link(id, RelationKind.LayerSection, layer.SectionStyleIndex)).Somes(),
            DimensionStyle style => Seq(
                Link(id, RelationKind.ParentStyle, style.ParentId),
                style.ArrowType1 is DimensionStyle.ArrowType.UserBlock ? Link(id, RelationKind.FirstArrow, style.ArrowBlockId1) : None,
                style.ArrowType2 is DimensionStyle.ArrowType.UserBlock ? Link(id, RelationKind.SecondArrow, style.ArrowBlockId2) : None,
                style.LeaderArrowType is DimensionStyle.ArrowType.UserBlock ? Link(id, RelationKind.LeaderArrow, style.LeaderArrowBlockId) : None).Somes(),
            SectionStyle style => Seq(
                Link(id, RelationKind.SectionHatch, style.HatchIndex),
                Link(id, RelationKind.SectionBoundary, style.BoundaryLinetypeIndex)).Somes(),
            InstanceDefinitionGeometry definition => Conversions.Rows(definition.GetObjectIds()).Choose(member => Link(member, RelationKind.MemberOf, id)),
            _ => [],
        };

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, int index) => Conversions.Present(index).Map(held => new DanglingLink(source, kind, held));

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, Guid id) => Conversions.Present(id).Map(held => new DanglingLink(source, kind, held));
}
