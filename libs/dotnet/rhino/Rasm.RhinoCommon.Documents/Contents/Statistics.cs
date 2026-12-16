using NodaTime;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Contents;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AuditMode { Inspect, Repair }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentStatistics {
    public HashMap<ObjectType, int> Kinds { get; init; }

    public HashMap<ActiveSpace, int> Spaces { get; init; }

    public HashMap<ObjectMode, int> Modes { get; init; }

    public HashMap<Guid, int> LayerUsage { get; init; }

    public HashMap<Option<Guid>, int> MaterialUsage { get; init; }

    public HashMap<ObjectMaterialSource, int> MaterialSources { get; init; }

    public ulong MemoryEstimate { get; init; }

    public required HashMap<Guid, int> LayerDepths { get; init; }

    public required DefinitionGraph DefinitionGraph { get; init; }

    public Option<long> FileLength { get; init; }

    public required LocalDateTime Created { get; init; }

    public required LocalDateTime Edited { get; init; }

    public required int FileVersion { get; init; }

    public Option<FilePath> Template { get; init; }

    // --- [MEASURES]

    public int ObjectCount => Enumerable.Sum(Kinds.Values);

    public int LayerLevelCount => LayerDepths.Values.Fold(0, static (levels, depth) => int.Max(levels, depth + 1));

    public int PlacementCount => DefinitionGraph.Placements.Values.Sum(static placed => placed.Count);

    // --- [READS]

    public static IO<DocumentStatistics> Read(RhinoDoc doc)
        => (from layers in IO.lift(() => Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted)
                .Map(static layer => (layer.Index, layer.Id, layer.ParentLayerId)).Strict())
            from depths in IO.lift(Depths(layers))
            let indices = layers.ToFrozenDictionary(static layer => layer.Index, static layer => layer.Id)
            from graph in DefinitionGraph.Read(doc)
            let facts = new DocumentStatistics {
                LayerDepths = depths,
                DefinitionGraph = graph,
                FileLength = Conversions.Present(doc.Path).Map(static path => new FileInfo(path)).Filter(static file => file.Exists).Map(static file => file.Length),
                Created = LocalDateTime.FromDateTime(doc.DateCreated),
                Edited = LocalDateTime.FromDateTime(doc.DateLastEdited),
                FileVersion = doc.ReadFileVersion(),
                Template = Conversions.Present(doc.TemplateFileUsed).Bind(static path => FilePath.From(path).ToOption()),
            }
            from objects in ObjectTarget.All.Every(ObjectType.AnyObject).In(doc)
            from counted in IO.lift(() => toSeq(objects.AggregateBy(
                    static found => {
                        ObjectAttributes attributes = found.Attributes;
                        return (Kind: found.ObjectType, attributes.Space, attributes.Mode, attributes.LayerIndex, attributes.MaterialSource,
                            Material: Optional(found.GetMaterial(frontMaterial: true)).Bind(static material => Conversions.Present(material.RenderMaterialInstanceId)));
                    },
                    (Count: 0, Memory: 0UL),
                    static (total, found) => (Count: total.Count + 1, Memory: total.Memory + found.MemoryEstimate())))
                .FoldM(facts, (current, tally) => indices.TryGetValue(tally.Key.LayerIndex, out Guid layer)
                    ? Fin.Succ(current.Add(tally.Key.Kind, tally.Key.Space, tally.Key.Mode, layer, tally.Key.MaterialSource, tally.Key.Material, tally.Value))
                    : Fin.Fail<DocumentStatistics>(Fault.Of(RhinoReason.Missing, tally.Key.LayerIndex))).As())
            select counted).OnMainThread;

    private DocumentStatistics Add(ObjectType kind, ActiveSpace space, ObjectMode mode, Guid layer, ObjectMaterialSource source, Option<Guid> material,
        (int Count, ulong Memory) total) {
        HashMap<TKey, int> Count<TKey>(HashMap<TKey, int> counts, TKey key) where TKey : notnull
            => counts.AddOrUpdate(key, previous => previous + total.Count, total.Count);

        return this with {
            Kinds = Count(Kinds, kind),
            Spaces = Count(Spaces, space),
            Modes = Count(Modes, mode),
            LayerUsage = Count(LayerUsage, layer),
            MaterialUsage = Count(MaterialUsage, material),
            MaterialSources = Count(MaterialSources, source),
            MemoryEstimate = MemoryEstimate + total.Memory,
        };
    }

    private static Fin<HashMap<Guid, int>> Depths(Seq<(int Index, Guid Id, Guid ParentLayerId)> layers) {
        ILookup<Guid, Guid> children = layers.Filter(static layer => layer.Id != Guid.Empty).ToLookup(static layer => layer.ParentLayerId, static layer => layer.Id);
        HashMap<Guid, int> depths = toHashMap(children[Guid.Empty].SelectMany(root => SuperEnumerable.TraverseBreadthFirst(
            (Id: root, Depth: 0), parent => children[parent.Id].Select(child => (Id: child, Depth: parent.Depth + 1)))));
        return depths.Count == layers.Count ? Fin.Succ(depths) : layers.Filter(layer => !depths.ContainsKey(layer.Id)).Strict() switch {
            { IsEmpty: true } => Fault.Of(RhinoReason.Repeated, layers),
            var unresolved => Fault.Of(unresolved.Select(static layer => layer.ParentLayerId).Except(unresolved.Select(static layer => layer.Id)).Any()
                ? RhinoReason.Missing : RhinoReason.Circular, unresolved),
        };
    }

    // --- [MAINTENANCE]

    public static IO<PurgeStatistics> Purge(RhinoDoc doc, PurgeFilter filter = PurgeFilter.All)
        => IO.lift(() => doc.Purge(filter, quiet: true)).OnMainThread;

    public static IO<(bool Sound, string Report)> Audit(RhinoDoc doc, AuditMode mode = AuditMode.Inspect)
        => IO.lift(Conversions.Known(mode))
            .Bind(intent => use(static () => new TextLog())
                .Bind(log => IO.lift(() => (Sound: doc.Audit(log, intent is AuditMode.Repair), Report: log.ToString())))
                .Bracket())
            .OnMainThread;
}
