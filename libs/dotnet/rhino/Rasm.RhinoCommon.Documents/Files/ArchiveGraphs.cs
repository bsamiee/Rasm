using System.Collections.Generic;
using QuikGraph;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;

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
}

public sealed record ComponentRelation(ComponentIdentity Source, ComponentIdentity Target, RelationKind Kind) : IEdge<ComponentIdentity>;

public sealed record DanglingLink(Guid Source, RelationKind Kind, Either<int, Guid> Reference);

public sealed record DuplicateIndex(ModelComponentType Type, int Index, Guid Kept, Guid Duplicate);

public sealed record ArchiveAssetLink(ComponentIdentity Owner, Option<string> FullPath, Option<string> RelativePath);

public sealed record ArchiveViewSummary(
    string Name, ViewType Type, Option<Guid> NamedViewId, Option<Guid> DisplayModeId, Option<string> Wallpaper, bool Named);

public sealed record ArchiveSnapshotSummary(Guid Id, string Name, int Order);

public sealed record ArchiveDiff(HashSet<ComponentIdentity> Added, HashSet<ComponentIdentity> Removed, HashSet<ComponentRelation> Linked, HashSet<ComponentRelation> Unlinked);

public sealed record ArchiveGraph {
    private static readonly FrozenSet<ModelComponentType> s_targets = RelationKind.Items.Select(static kind => kind.Target).ToFrozenSet();

    private readonly FrozenSet<ComponentIdentity> _vertices;
    private readonly FrozenSet<ComponentRelation> _edges;
    private readonly FrozenSet<ComponentIdentity> _system;
    private readonly Lazy<HashMap<RelationKind, int>> _coverage;
    private readonly Lazy<Seq<ComponentIdentity>> _unreferenced;

    public IBidirectionalGraph<ComponentIdentity, ComponentRelation> Components { get; }

    public Seq<DanglingLink> Dangling { get; }

    public HashMap<Guid, string> Sources { get; }

    public Seq<DuplicateIndex> Duplicates { get; }

    public Seq<ArchiveAssetLink> Assets { get; }

    public Seq<ArchiveViewSummary> Views { get; }

    public Seq<string> ConstructionPlanes { get; }

    public Seq<ArchiveSnapshotSummary> Snapshots { get; }

    public ArchiveGraph(IBidirectionalGraph<ComponentIdentity, ComponentRelation> components, Seq<DanglingLink> dangling, HashMap<Guid, string> sources)
        : this(
            components.ToArrayBidirectionalGraph(),
            components.Vertices.ToFrozenSet(),
            components.Edges.ToFrozenSet(),
            FrozenSet<ComponentIdentity>.Empty,
            dangling.Strict(),
            sources,
            [],
            [],
            [],
            [],
            []) { }

    private ArchiveGraph(
        ArrayBidirectionalGraph<ComponentIdentity, ComponentRelation> components,
        FrozenSet<ComponentIdentity> vertices,
        FrozenSet<ComponentRelation> edges,
        FrozenSet<ComponentIdentity> system,
        Seq<DanglingLink> dangling,
        HashMap<Guid, string> sources,
        Seq<DuplicateIndex> duplicates,
        Seq<ArchiveAssetLink> assets,
        Seq<ArchiveViewSummary> views,
        Seq<string> constructionPlanes,
        Seq<ArchiveSnapshotSummary> snapshots) {
        Components = components;
        _vertices = vertices;
        _edges = edges;
        _system = system;
        Dangling = dangling;
        Sources = sources;
        Duplicates = duplicates;
        Assets = assets;
        Views = views;
        ConstructionPlanes = constructionPlanes;
        Snapshots = snapshots;
        _coverage = new(() => LanguageExt.HashMap.createRange(Components.Edges.CountBy(static edge => edge.Kind)));
        _unreferenced = new(() => toSeq(Components.Vertices.Where(vertex => !_system.Contains(vertex) && s_targets.Contains(vertex.Type) && Components.IsInEdgesEmpty(vertex))).Strict());
    }

    // --- [MEASURES]

    public Seq<ComponentIdentity> Unreferenced => _unreferenced.Value;

    public HashMap<RelationKind, int> Coverage => _coverage.Value;

    public ArchiveDiff Since(ArchiveGraph earlier)
        => new(Delta(_vertices, earlier._vertices), Delta(earlier._vertices, _vertices), Delta(_edges, earlier._edges), Delta(earlier._edges, _edges));

    private static HashSet<T> Delta<T>(FrozenSet<T> source, FrozenSet<T> excluded) => toHashSet(source.Where(item => !excluded.Contains(item)));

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
            .Filter(static item => !item.Row.IsDeleted && (!item.Row.IsSystemComponent || item.Row.Index >= 0 && s_targets.Contains(item.Identity.Type))).Strict();
        Seq<(ComponentIdentity Identity, ModelComponent Row)> active = rows.Filter(static item => !item.Row.IsSystemComponent).Strict();
        FrozenSet<ComponentIdentity> vertices = rows.Select(static item => item.Identity).ToFrozenSet();
        FrozenSet<ComponentIdentity> activeIds = active.Select(static item => item.Identity).ToFrozenSet();
        FrozenSet<ComponentIdentity> system = vertices.Where(id => !activeIds.Contains(id)).ToFrozenSet();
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
            .Bind(item => Relations(item.Identity, item.Row).Map(link => (link, Resolve(item.Identity, link)))).Strict();
        Seq<ComponentRelation> edges = links.Choose(static row => row.Edge).Strict();
        BidirectionalGraph<ComponentIdentity, ComponentRelation> graph = new(allowParallelEdges: true, vertices.Count);
        _ = graph.AddVertexRange(vertices);
        _ = graph.AddEdgeRange(edges);
        return new(
            graph.ToArrayBidirectionalGraph(), vertices, edges.ToFrozenSet(), system,
            links.Filter(static row => row.Edge.IsNone).Map(static row => row.Link).Strict(),
            toHashMap(active.Choose(static item => item.Row is InstanceDefinitionGeometry { IsLinkedType: true } definition
                ? References.LinkedPath(definition).Full.Map(path => (item.Identity.Id, path)) : None)),
            duplicates.Strict(),
            active.Bind(static item => AssetLinks(item.Identity, item.Row)).Strict(),
            ViewSummaries(model.AllViews, named: false) + ViewSummaries(model.AllNamedViews, named: true),
            Conversions.Rows(model.AllNamedConstructionPlanes).Map(static plane => plane.Name).Strict(),
            Conversions.Rows(model.AllNamedSnapshots).Map(static snapshot => new ArchiveSnapshotSummary(snapshot.Id, snapshot.Name, snapshot.Order)).Strict());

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

        static Seq<ArchiveViewSummary> ViewSummaries(IEnumerable<ViewInfo> source, bool named)
            => Conversions.Rows(source).Map(view => {
                using ViewInfo owned = view;
                return new ArchiveViewSummary(owned.Name, owned.ViewType, Conversions.Present(owned.NamedViewId),
                    Conversions.Present(owned.DisplayModeId), Conversions.Present(owned.WallpaperFilename), named);
            }).Strict();
    }

    private static Seq<DanglingLink> Relations(ComponentIdentity identity, ModelComponent component) {
        return component switch {
            File3dmObject item => ObjectRelations(item.Attributes, item.Geometry),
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
                + (shape switch {
                    Hatch hatch => Links((RelationKind.UsesHatchPattern, hatch.PatternIndex)),
                    AnnotationBase annotation => Links((RelationKind.UsesDimensionStyle, annotation.DimensionStyleId)),
                    InstanceReferenceGeometry placed => Links((RelationKind.InstanceOf, placed.ParentIdefId)),
                    ClippingPlaneSurface clipper => Links((RelationKind.UsesDimensionStyle, clipper.DimensionStyleId))
                        + (clipper.ParticipationListsEnabled ? Clipping(clipper) : []),
                    _ => [],
                });
        }

        Seq<DanglingLink> Clipping(ClippingPlaneSurface clipper) {
            clipper.GetClipParticipation(out IEnumerable<Guid>? objects, out IEnumerable<int>? layers, out _);
            return Conversions.Rows(objects).Bind(id => Links((RelationKind.ClipsObject, id)))
                + Conversions.Rows(layers).Bind(index => Links((RelationKind.ClipsLayer, index)));
        }
    }

    private static Seq<ArchiveAssetLink> AssetLinks(ComponentIdentity owner, ModelComponent row)
        => (row switch {
            Material material => References.MaterialPaths(material).Map(static path => (path.Full, path.Relative)),
            InstanceDefinitionGeometry { IsLinkedType: true } definition => Seq(References.LinkedPath(definition)),
            File3dmRenderTexture texture => Seq((Conversions.Present(texture.Filename), Option<string>.None)),
            BitmapEntry bitmap => Seq((Conversions.Present(bitmap.FileName), Option<string>.None)),
            File3dmEmbeddedFile embedded => Seq((Conversions.Present(embedded.Filename), Option<string>.None)),
            _ => [],
        }).Choose(path => Conversions.Present((path.Item1 || path.Item2).IsSome, new ArchiveAssetLink(owner, path.Item1, path.Item2))).Strict();
}
