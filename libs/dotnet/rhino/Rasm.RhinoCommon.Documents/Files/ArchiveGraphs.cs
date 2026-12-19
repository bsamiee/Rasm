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
            [],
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

    private static HashSet<T> Delta<T>(FrozenSet<T> source, FrozenSet<T> excluded) {
        System.Collections.Generic.List<T> diff = [];
        foreach (T item in source)
            if (!excluded.Contains(item))
                diff.Add(item);
        return toHashSet(diff);
    }

    // --- [READS]

    public static IO<ArchiveGraph> Of(File3dm model)
        => IO.lift(() => {
            System.Collections.Generic.HashSet<ComponentIdentity> vertexSet = [];
            System.Collections.Generic.HashSet<ComponentIdentity> systemSet = [];
            System.Collections.Generic.Dictionary<(ModelComponentType, int), ComponentIdentity> indices = [];
            System.Collections.Generic.List<DuplicateIndex> duplicates = [];
            System.Collections.Generic.List<(ComponentIdentity Origin, DanglingLink Link)> pending = [];
            System.Collections.Generic.List<(Guid Id, string Path)> sourceEntries = [];
            System.Collections.Generic.List<ArchiveAssetLink> assets = [];
            System.Collections.Generic.List<ArchiveViewSummary> views = [];
            System.Collections.Generic.List<string> constructionPlanes = [];
            System.Collections.Generic.List<ArchiveSnapshotSummary> snapshots = [];

            void RegisterIndex(ComponentIdentity identity, int index, bool system) {
                if (index < 0 || !s_targets.Contains(identity.Type)) return;
                (ModelComponentType, int) key = (identity.Type, index);
                if (!indices.TryGetValue(key, out ComponentIdentity? existing)) {
                    indices[key] = identity;
                    return;
                }

                if (system) return;
                if (systemSet.Contains(existing)) {
                    indices[key] = identity;
                    return;
                }

                if (existing.Id != identity.Id)
                    duplicates.Add(new DuplicateIndex(identity.Type, index, existing.Id, identity.Id));
            }

            void AddAsset(ComponentIdentity origin, Option<string> full, Option<string> relative) {
                if ((full || relative).IsSome)
                    assets.Add(new ArchiveAssetLink(origin, full, relative));
            }

            void AddIndex(ComponentIdentity origin, Guid source, RelationKind kind, int index) {
                if (index >= 0)
                    pending.Add((origin, new DanglingLink(source, kind, index)));
            }

            void AddGuid(ComponentIdentity origin, Guid source, RelationKind kind, Guid target) {
                if (target != Guid.Empty)
                    pending.Add((origin, new DanglingLink(source, kind, target)));
            }

            void CollectLinks(ComponentIdentity origin, ModelComponent component) {
                Guid id = origin.Id;
                switch (component) {
                    case File3dmObject { Attributes: var held, Geometry: var geometry }:
                        AddIndex(origin, id, RelationKind.OnLayer, held.LayerIndex);
                        if (held.MaterialSource is ObjectMaterialSource.MaterialFromObject)
                            AddIndex(origin, id, RelationKind.UsesMaterial, held.MaterialIndex);
                        if (held.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject) {
                            using Linetype? customLinetype = held.GetCustomLinetype();
                            if (customLinetype is null)
                                AddIndex(origin, id, RelationKind.UsesLinetype, held.LinetypeIndex);
                        }

                        if (held.SectionAttributesSource is ObjectSectionAttributesSource.FromObject) {
                            using SectionStyle? customSection = held.GetCustomSectionStyle();
                            if (customSection is not null) {
                                AddIndex(origin, id, RelationKind.SectionHatch, customSection.HatchIndex);
                                AddIndex(origin, id, RelationKind.SectionBoundary, customSection.BoundaryLinetypeIndex);
                            } else
                                AddIndex(origin, id, RelationKind.UsesSectionStyle, held.SectionStyleIndex);
                        }

                        AddGuid(origin, id, RelationKind.InMarkup, held.MarkupId);
                        if (held.GetGroupList() is { } groups)
                            foreach (int group in groups)
                                AddIndex(origin, id, RelationKind.InGroup, group);
                        foreach (Decal decal in held.Decals)
                            using (decal)
                                AddGuid(origin, id, RelationKind.UsesDecal, decal.TextureInstanceId);
                        switch (geometry) {
                            case Hatch hatch:
                                AddIndex(origin, id, RelationKind.UsesHatchPattern, hatch.PatternIndex);
                                return;
                            case AnnotationBase annotation:
                                AddGuid(origin, id, RelationKind.UsesDimensionStyle, annotation.DimensionStyleId);
                                return;
                            case InstanceReferenceGeometry placed:
                                AddGuid(origin, id, RelationKind.InstanceOf, placed.ParentIdefId);
                                return;
                            case ClippingPlaneSurface clipper:
                                AddGuid(origin, id, RelationKind.UsesDimensionStyle, clipper.DimensionStyleId);
                                if (clipper.ParticipationListsEnabled) {
                                    clipper.GetClipParticipation(
                                        out System.Collections.Generic.IEnumerable<Guid>? clipObjects,
                                        out System.Collections.Generic.IEnumerable<int>? clipLayers,
                                        out _);
                                    if (clipObjects is not null)
                                        foreach (Guid clipped in clipObjects)
                                            AddGuid(origin, id, RelationKind.ClipsObject, clipped);
                                    if (clipLayers is not null)
                                        foreach (int clipped in clipLayers)
                                            AddIndex(origin, id, RelationKind.ClipsLayer, clipped);
                                }

                                return;
                            default:
                                return;
                        }
                    case Layer layer:
                        AddGuid(origin, id, RelationKind.ChildOf, layer.ParentLayerId);
                        AddIndex(origin, id, RelationKind.LayerMaterial, layer.RenderMaterialIndex);
                        AddIndex(origin, id, RelationKind.LayerLinetype, layer.LinetypeIndex);
                        AddIndex(origin, id, RelationKind.LayerSection, layer.SectionStyleIndex);
                        return;
                    case Material material:
                        AddGuid(origin, id, RelationKind.RenderMaterial, material.RenderMaterialInstanceId);
                        Texture[] textures = material.GetTextures();
                        try {
                            foreach (Texture texture in textures)
                                if (texture is not null) {
                                    using FileReference reference = texture.FileReference;
                                    AddAsset(origin, Conversions.Present(reference.FullPath) || Conversions.Present(texture.FileName), Conversions.Present(reference.RelativePath));
                                }
                        } finally {
                            System.Array.ForEach(textures, static texture => texture?.Dispose());
                        }

                        return;
                    case File3dmRenderContent content:
                        if (content.Parent is { } parent)
                            AddGuid(origin, id, RelationKind.ParentContent, parent.Id);
                        if (content is File3dmRenderTexture renderTexture)
                            AddAsset(origin, Conversions.Present(renderTexture.Filename), None);
                        return;
                    case BitmapEntry bitmap:
                        AddAsset(origin, Conversions.Present(bitmap.FileName), None);
                        return;
                    case File3dmEmbeddedFile embedded:
                        AddAsset(origin, Conversions.Present(embedded.Filename), None);
                        return;
                    case DimensionStyle style:
                        AddGuid(origin, id, RelationKind.ParentStyle, style.ParentId);
                        if (style.ArrowType1 is DimensionStyle.ArrowType.UserBlock)
                            AddGuid(origin, id, RelationKind.FirstArrow, style.ArrowBlockId1);
                        if (style.ArrowType2 is DimensionStyle.ArrowType.UserBlock)
                            AddGuid(origin, id, RelationKind.SecondArrow, style.ArrowBlockId2);
                        if (style.LeaderArrowType is DimensionStyle.ArrowType.UserBlock)
                            AddGuid(origin, id, RelationKind.LeaderArrow, style.LeaderArrowBlockId);
                        return;
                    case SectionStyle style:
                        AddIndex(origin, id, RelationKind.SectionHatch, style.HatchIndex);
                        AddIndex(origin, id, RelationKind.SectionBoundary, style.BoundaryLinetypeIndex);
                        return;
                    case InstanceDefinitionGeometry definition:
                        if (definition.GetObjectIds() is { } members)
                            foreach (Guid member in members)
                                AddGuid(origin, member, RelationKind.MemberOf, id);
                        if (definition.IsLinkedType) {
                            Option<string> full = Conversions.Present(definition.SourceArchive);
                            Option<string> relative = Conversions.Present(definition.SourceArchiveRelativePath);
                            _ = full.Iter(path => sourceEntries.Add((id, path)));
                            AddAsset(origin, full, relative);
                        }

                        return;
                    default:
                        return;
                }
            }

            void Scan(System.Collections.Generic.IEnumerable<ModelComponent> table, ModelComponentType? overrideType = null) {
                foreach (ModelComponent row in table) {
                    if (row?.IsDeleted is not false) continue;
                    ComponentIdentity identity = overrideType is { } forced ? new(row.Id, forced) : ComponentIdentity.Of(row);
                    if (row.IsSystemComponent) {
                        if (row.Index >= 0 && s_targets.Contains(identity.Type)) {
                            if (vertexSet.Add(identity))
                                _ = systemSet.Add(identity);
                            RegisterIndex(identity, row.Index, system: true);
                        }

                        continue;
                    }

                    _ = vertexSet.Add(identity);
                    _ = systemSet.Remove(identity);
                    RegisterIndex(identity, row.Index, system: false);
                    CollectLinks(identity, row);
                }
            }

            Scan(model.AllLayers);
            Scan(model.AllMaterials);
            Scan(model.AllLinetypes);
            Scan(model.AllHatchPatterns);
            Scan(model.AllDimStyles);
            Scan(model.AllGroups);
            Scan(model.AllSectionStyles);
            Scan(model.AllMarkups);
            Scan(model.AllPageViewGroups);
            Scan(model.AllBitmaps);
            Scan(model.EmbeddedFiles);
            Scan(model.RenderMaterials);
            Scan(model.RenderEnvironments);
            Scan(model.RenderTextures);
            Scan(model.AllInstanceDefinitions);
            Scan(model.Objects);
            Scan(model.AllLights, ModelComponentType.RenderLight);

            void AddViews(System.Collections.Generic.IEnumerable<ViewInfo> source, bool named) {
                foreach (ViewInfo view in source)
                    using (view)
                        views.Add(new ArchiveViewSummary(
                            view.Name,
                            view.ViewType,
                            Conversions.Present(view.NamedViewId),
                            Conversions.Present(view.DisplayModeId),
                            Conversions.Present(view.WallpaperFilename),
                            named));
            }

            AddViews(model.AllViews, named: false);
            AddViews(model.AllNamedViews, named: true);
            foreach (ConstructionPlane cplane in model.AllNamedConstructionPlanes)
                constructionPlanes.Add(cplane.Name);
            foreach (File3dmNamedSnapshot snapshot in model.AllNamedSnapshots)
                snapshots.Add(new ArchiveSnapshotSummary(snapshot.Id, snapshot.Name, snapshot.Order));

            BidirectionalGraph<ComponentIdentity, ComponentRelation> graph = new(allowParallelEdges: true, vertexSet.Count);
            _ = graph.AddVertexRange(vertexSet);
            System.Collections.Generic.HashSet<ComponentRelation> edgeSet = [];
            System.Collections.Generic.List<DanglingLink> dangling = [];

            foreach ((ComponentIdentity origin, DanglingLink link) in pending) {
                ComponentIdentity? source = origin;
                if (link.Kind == RelationKind.MemberOf) {
                    ComponentIdentity geometry = new(link.Source, ModelComponentType.ModelGeometry);
                    ComponentIdentity light = new(link.Source, ModelComponentType.RenderLight);
                    source = vertexSet.Contains(geometry) ? geometry : vertexSet.Contains(light) ? light : null;
                }

                ComponentIdentity? target = source is null
                    ? null
                    : link.Reference.Match(
                        Left: index => indices.TryGetValue((link.Kind.Target, index), out ComponentIdentity? found) ? found : null,
                        Right: id => link.Kind == RelationKind.ClipsObject
                            ? vertexSet.TryGetValue(new(id, ModelComponentType.ModelGeometry), out ComponentIdentity? geometry)
                                ? geometry
                                : vertexSet.TryGetValue(new(id, ModelComponentType.RenderLight), out ComponentIdentity? light)
                                    ? light
                                    : null
                            : vertexSet.TryGetValue(new(id, link.Kind.Target), out ComponentIdentity? found)
                                ? found
                                : null);

                if (source is not null && target is not null) {
                    ComponentRelation edge = new(source, target, link.Kind);
                    _ = graph.AddEdge(edge);
                    _ = edgeSet.Add(edge);
                } else
                    dangling.Add(link);
            }

            return new ArchiveGraph(
                graph.ToArrayBidirectionalGraph(),
                vertexSet.ToFrozenSet(),
                edgeSet.ToFrozenSet(),
                systemSet.ToFrozenSet(),
                toSeq(dangling).Strict(),
                LanguageExt.HashMap.createRange(sourceEntries),
                toSeq(duplicates).Strict(),
                toSeq(assets).Strict(),
                toSeq(views).Strict(),
                toSeq(constructionPlanes).Strict(),
                toSeq(snapshots).Strict());
        });
}
