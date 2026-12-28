using System.Collections.Generic;
using QuikGraph;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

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
    public static readonly RelationKind RenderMaterial = new(ModelComponentType.RenderContent);
    public static readonly RelationKind ParentContent = new(ModelComponentType.RenderContent);
    public static readonly RelationKind UsesDecal = new(ModelComponentType.RenderContent);
    public static readonly RelationKind ClipsObject = new(ModelComponentType.ModelGeometry);
    public static readonly RelationKind ClipsLayer = new(ModelComponentType.Layer);

    public ModelComponentType Target { get; }

    internal static Seq<(RelationKind Kind, Guid Target)> Arrows(DimensionStyle style)
        => Seq((FirstArrow, style.ArrowType1, style.ArrowBlockId1), (SecondArrow, style.ArrowType2, style.ArrowBlockId2),
                (LeaderArrow, style.LeaderArrowType, style.LeaderArrowBlockId))
            .Choose(static row => Conversions.Present(row.Item2 is DimensionStyle.ArrowType.UserBlock && row.Item3 != Guid.Empty, (row.Item1, row.Item3))).Strict();

    internal static Seq<(RelationKind Kind, Guid Target)> Arrows(AnnotationBase annotation, Func<Guid, DimensionStyle?> styles) {
        using AnnotationBase? copy = annotation.HasPropertyOverrides ? annotation.Duplicate() as AnnotationBase : null;
        using DimensionStyle? style = copy?.GetDimensionStyle(styles(annotation.DimensionStyleId));
        return style is null ? [] : Arrows(style);
    }
}

public sealed record ComponentRelation(ComponentIdentity Source, ComponentIdentity Target, RelationKind Kind) : IEdge<ComponentIdentity>;

public sealed record DanglingLink(Guid Source, RelationKind Kind, Either<int, Guid> Reference);

public sealed record DuplicateIndex(ModelComponentType Type, int Index, Guid Kept, Guid Duplicate);

public sealed record ArchiveDiff(FrozenSet<ComponentIdentity> Added, FrozenSet<ComponentIdentity> Removed, FrozenSet<ComponentRelation> Linked, FrozenSet<ComponentRelation> Unlinked);

public sealed class ArchiveGraph(IBidirectionalGraph<ComponentIdentity, ComponentRelation> components, Seq<DanglingLink> dangling, HashMap<Guid, string> sources) {
    private static readonly FrozenSet<ModelComponentType> s_targets = RelationKind.Items.Select(static kind => kind.Target).ToFrozenSet();

    private FrozenSet<ComponentIdentity> Supplied { get; init; } = [];

    public IBidirectionalGraph<ComponentIdentity, ComponentRelation> Components { get; } = components.ToArrayBidirectionalGraph();

    public Seq<DanglingLink> Dangling { get; } = dangling.Strict();

    public HashMap<Guid, string> Sources { get; } = sources;

    public Seq<DuplicateIndex> Duplicates { get; private init; }

    // --- [MEASURES]

    public Seq<ComponentIdentity> Unreferenced
        => toSeq(Components.Vertices.Where(vertex => !Supplied.Contains(vertex) && s_targets.Contains(vertex.Type) && Components.IsInEdgesEmpty(vertex))).Strict();

    public HashMap<RelationKind, int> Coverage => LanguageExt.HashMap.createRange(Components.Edges.CountBy(static edge => edge.Kind));

    public ArchiveDiff Since(ArchiveGraph earlier)
        => new(
            Components.Vertices.Except(earlier.Components.Vertices).ToFrozenSet(), earlier.Components.Vertices.Except(Components.Vertices).ToFrozenSet(),
            Components.Edges.Except(earlier.Components.Edges).ToFrozenSet(), earlier.Components.Edges.Except(Components.Edges).ToFrozenSet());

    // --- [READS]

    public static IO<ArchiveGraph> Of(File3dm model) => IO.lift(() => Read(model));

    private static ArchiveGraph Read(File3dm model) {
        IEnumerable<ModelComponent>[] tables = [
            model.AllLayers, model.AllMaterials, model.AllLinetypes, model.AllHatchPatterns, model.AllDimStyles,
            model.AllGroups, model.AllSectionStyles, model.AllMarkups, model.AllPageViewGroups, model.AllBitmaps,
            model.EmbeddedFiles, model.RenderMaterials, model.RenderEnvironments, model.RenderTextures, model.AllInstanceDefinitions, model.Objects,
        ];
        IEnumerable<ModelComponent> lights = model.AllLights;
        Seq<(ComponentIdentity Identity, ModelComponent Row)> rows =
            (toSeq(tables.SelectMany(static table => Conversions.Rows(table))).Map(static row => (Identity: ComponentIdentity.Of(row), Row: row))
                + Conversions.Rows(lights).Map(static row => (Identity: new ComponentIdentity(row.Id, ModelComponentType.RenderLight), Row: row)))
            .Filter(static item => !item.Row.IsDeleted && (!item.Row.IsSystemComponent || (item.Row.Index >= 0 && s_targets.Contains(item.Identity.Type)))).Strict();
        Seq<(ComponentIdentity Identity, ModelComponent Row)> active = rows.Filter(static item => !item.Row.IsSystemComponent).Strict();
        FrozenSet<ComponentIdentity> vertices = rows.Select(static item => item.Identity).ToFrozenSet();
        FrozenSet<ComponentIdentity> activeIds = active.Select(static item => item.Identity).ToFrozenSet();
        Seq<((ModelComponentType Type, int Index) Key, Seq<(ComponentIdentity Identity, ModelComponent Row)> Rows)> grouped = toSeq(
            from item in rows
            where item.Row.Index >= 0 && s_targets.Contains(item.Identity.Type)
            group item by (item.Identity.Type, item.Row.Index) into slot
            select (slot.Key, toSeq(slot.OrderBy(static item => item.Row.IsSystemComponent)).Strict())).Strict();
        FrozenDictionary<(ModelComponentType Type, int Index), ComponentIdentity> indexed = grouped
            .ToFrozenDictionary(static slot => slot.Key, static slot => slot.Rows[0].Identity);
        Seq<DuplicateIndex> duplicates = grouped.Bind(static slot => {
            Guid first = slot.Rows[0].Identity.Id;
            return slot.Rows.Tail.Filter(item => !item.Row.IsSystemComponent && item.Identity.Id != first)
                .Map(item => new DuplicateIndex(slot.Key.Type, slot.Key.Index, first, item.Identity.Id));
        });
        Seq<(DanglingLink Link, Option<ComponentRelation> Edge)> links = active
            .Bind(item => Relations(item.Identity, item.Row, model.AllDimStyles.FindId).Map(link => (link, Resolve(item.Identity, link)))).Strict();
        BidirectionalGraph<ComponentIdentity, ComponentRelation> graph = new(allowParallelEdges: true, vertices.Count);
        _ = graph.AddVertexRange(vertices);
        _ = graph.AddEdgeRange(links.Choose(static row => row.Edge));
        return new(
            graph,
            links.Filter(static row => row.Edge.IsNone).Map(static row => row.Link),
            toHashMap(active.Choose(static item => item.Row is InstanceDefinitionGeometry { IsLinkedType: true } definition
                ? Conversions.Present(definition.SourceArchive).Map(path => (item.Identity.Id, path)) : None))) {
            Supplied = vertices.Where(id => !activeIds.Contains(id)).ToFrozenSet(),
            Duplicates = duplicates.Strict(),
        };

        Option<ComponentRelation> Resolve(ComponentIdentity origin, DanglingLink link)
            => from source in link.Kind == RelationKind.MemberOf ? Geometry(link.Source) : Some(origin)
               from target in link.Reference.Match(
                   Left: index => Optional(indexed.GetValueOrDefault((link.Kind.Target, index))),
                   Right: id => link.Kind == RelationKind.ClipsObject ? Geometry(id) : Vertex(new ComponentIdentity(id, link.Kind.Target)))
               select new ComponentRelation(source, target, link.Kind);

        Option<ComponentIdentity> Geometry(Guid id)
            => Vertex(new ComponentIdentity(id, ModelComponentType.ModelGeometry)) || Vertex(new ComponentIdentity(id, ModelComponentType.RenderLight));

        Option<ComponentIdentity> Vertex(ComponentIdentity identity)
            => vertices.TryGetValue(identity, out ComponentIdentity? found) ? Some(found) : None;
    }

    internal static Seq<DanglingLink> Relations(ComponentIdentity identity, ModelComponent component, Func<Guid, DimensionStyle?> styles) {
        return component switch {
            File3dmObject item => ObjectRelations(item.Attributes, item.Geometry),
            RhinoObject item => ObjectRelations(item.Attributes, item.Geometry),
            Layer layer => LayerRelations(layer),
            Material material => Links((RelationKind.RenderMaterial, material.RenderMaterialInstanceId)),
            File3dmRenderContent { Parent: { } parent } => Links((RelationKind.ParentContent, parent.Id)),
            DimensionStyle style => Links((RelationKind.ParentStyle, style.ParentId))
                + RelationKind.Arrows(style).Map(row => new DanglingLink(identity.Id, row.Kind, row.Target)),
            SectionStyle style => SectionLinks(style),
            InstanceDefinitionGeometry definition => Conversions.Rows(definition.GetObjectIds())
                .Map(member => new DanglingLink(member, RelationKind.MemberOf, identity.Id)).Strict(),
            _ => [],
        };

        Seq<DanglingLink> Links(params Seq<(RelationKind Kind, Either<int, Guid> Reference)> links)
            => links.Filter(static link => link.Reference.Match(Left: static index => index >= 0, Right: static id => id != Guid.Empty))
                .Map(link => new DanglingLink(identity.Id, link.Kind, link.Reference)).Strict();

        Seq<DanglingLink> SectionLinks(SectionStyle style) => Links((RelationKind.SectionHatch, style.HatchIndex), (RelationKind.SectionBoundary, style.BoundaryLinetypeIndex));

        Seq<DanglingLink> LayerRelations(Layer layer) {
            using SectionStyle? section = layer.GetCustomSectionStyle();
            return Links((RelationKind.ChildOf, layer.ParentLayerId), (RelationKind.LayerMaterial, layer.RenderMaterialIndex),
                (RelationKind.LayerLinetype, layer.LinetypeIndex))
                + (section is null ? Links((RelationKind.LayerSection, layer.SectionStyleIndex)) : SectionLinks(section));
        }

        Seq<DanglingLink> ObjectRelations(ObjectAttributes held, GeometryBase shape) {
            using Linetype? line = held.GetCustomLinetype();
            using SectionStyle? section = held.SectionAttributesSource is ObjectSectionAttributesSource.FromObject ? held.GetCustomSectionStyle() : null;
            Seq<DanglingLink> styled = held.SectionAttributesSource is not ObjectSectionAttributesSource.FromObject ? []
                : section is null ? Links((RelationKind.UsesSectionStyle, held.SectionStyleIndex)) : SectionLinks(section);
            Seq<DanglingLink> decals = toSeq(held.Decals).Bind(decal => {
                using Decal owned = decal;
                return Links((RelationKind.UsesDecal, owned.TextureInstanceId));
            }).Strict();
            return Links((RelationKind.OnLayer, held.LayerIndex), (RelationKind.InMarkup, held.MarkupId),
                    (RelationKind.UsesMaterial, held.MaterialSource is ObjectMaterialSource.MaterialFromObject ? held.MaterialIndex : -1),
                    (RelationKind.UsesLinetype, held.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject && line is null ? held.LinetypeIndex : -1))
                + styled + Conversions.Rows(held.GetGroupList()).Bind(group => Links((RelationKind.InGroup, group))) + decals
                + shape switch {
                    Hatch hatch => Links((RelationKind.UsesHatchPattern, hatch.PatternIndex)),
                    AnnotationBase annotation => Links((RelationKind.UsesDimensionStyle, annotation.DimensionStyleId))
                        + RelationKind.Arrows(annotation, styles).Map(row => new DanglingLink(identity.Id, row.Kind, row.Target)),
                    InstanceReferenceGeometry placed => Links((RelationKind.InstanceOf, placed.ParentIdefId)),
                    ClippingPlaneSurface clipper => Links((RelationKind.UsesDimensionStyle, clipper.DimensionStyleId))
                        + (clipper.ParticipationListsEnabled ? Clipping(clipper) : []),
                    _ => [],
                };
        }

        Seq<DanglingLink> Clipping(ClippingPlaneSurface clipper) {
            clipper.GetClipParticipation(out IEnumerable<Guid>? objects, out IEnumerable<int>? layers, out _);
            return Conversions.Rows(objects).Bind(id => Links((RelationKind.ClipsObject, id)))
                + Conversions.Rows(layers).Bind(index => Links((RelationKind.ClipsLayer, index)));
        }
    }
}
