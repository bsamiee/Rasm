using NodaTime;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DocumentFileMetrics(Option<FilePath> Path, Option<long> FileLength, bool Modified) {
    public static IO<DocumentFileMetrics> Read(RhinoDoc doc)
        => from stored in IO.lift(() => (Path: Conversions.Present(doc.Path), doc.Modified)).OnMainThread
           from length in stored.Path.Traverse(static path => IO.liftAsync(env => Task.Run(
               Option<long> () => new FileInfo(path) switch { { Exists: true } file => Some(file.Length), _ => None }, env.Token))).As().Map(static size => size.Flatten())
           select new DocumentFileMetrics(stored.Path.Bind(static path => FilePath.From(path).ToOption()), length, stored.Modified);
}

public sealed record DocumentStatistics {
    public HashMap<ObjectType, int> Kinds { get; init; }

    public HashMap<ActiveSpace, int> Spaces { get; init; }

    public HashMap<ObjectMode, int> Modes { get; init; }

    public HashMap<Guid, int> LayerUsage { get; init; }

    public HashMap<Option<Guid>, int> MaterialUsage { get; init; }

    public HashMap<ObjectMaterialSource, int> MaterialSources { get; init; }

    public ulong MemoryEstimate { get; init; }

    public int OrphanedLayerCount { get; init; }

    public required HashMap<Guid, int> LayerDepths { get; init; }

    public required DefinitionGraph DefinitionGraph { get; init; }

    public Option<long> FileLength { get; init; }

    public required Instant Created { get; init; }

    public required Instant Edited { get; init; }

    public required int FileVersion { get; init; }

    public Option<FilePath> Template { get; init; }

    public int ObjectCount => Enumerable.Sum(Kinds.Values);

    public int LayerLevelCount => LayerDepths.Values.Fold(0, static (levels, depth) => int.Max(levels, depth + 1));

    public int PlacementCount => DefinitionGraph.Placements.Values.Sum(static placed => placed.Count);

    // --- [READS]

    public static IO<DocumentStatistics> Read(RhinoDoc doc)
        => from counted in (
               from layers in IO.lift(() => Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted)
                   .Map(static layer => (layer.Index, layer.Id, layer.ParentLayerId)).Strict())
               from depths in IO.lift(Depths(layers))
               let indices = layers.ToFrozenDictionary(static layer => layer.Index, static layer => layer.Id)
               from definitions in Definitions.Live(doc)
               let facts = new DocumentStatistics {
                   LayerDepths = depths,
                   DefinitionGraph = DefinitionGraph.Of(doc, definitions),
                   Created = Conversions.PresentUtc(doc.DateCreated).IfNone(Instant.MinValue),
                   Edited = Conversions.PresentUtc(doc.DateLastEdited).IfNone(Instant.MinValue),
                   FileVersion = doc.ReadFileVersion(),
                   Template = Conversions.Present(doc.TemplateFileUsed).Bind(static used => FilePath.From(used).ToOption()),
               }
               from standing in ObjectTarget.All.InSpace(ActiveSpace.None).In(doc)
               select (standing + definitions.Bind(static definition => Conversions.Rows(definition.GetObjects()))).AggregateBy(
                       static found => {
                           ObjectAttributes attributes = found.Attributes;
                           using Material? material = found.GetMaterial(frontMaterial: true);
                           return (Kind: found.ObjectType, attributes.Space, attributes.Mode, attributes.LayerIndex, attributes.MaterialSource,
                               Material: Optional(material).Bind(static held => Conversions.Present(held.RenderMaterialInstanceId)));
                       },
                       (Count: 0, Memory: 0UL),
                       static (total, found) => (Count: total.Count + 1, Memory: total.Memory + found.MemoryEstimate()))
                   .Aggregate(facts, (current, tally) => current.Add(
                       tally.Key.Kind, tally.Key.Space, tally.Key.Mode,
                       indices.TryGetValue(tally.Key.LayerIndex, out Guid layer) ? Some(layer) : None,
                       tally.Key.MaterialSource, tally.Key.Material, tally.Value))).Bracket().OnMainThread
           from file in DocumentFileMetrics.Read(doc)
           select counted with { FileLength = file.FileLength };

    private DocumentStatistics Add(
        ObjectType kind, ActiveSpace space, ObjectMode mode, Option<Guid> layer, ObjectMaterialSource source, Option<Guid> material,
        (int Count, ulong Memory) total) {
        HashMap<TKey, int> Count<TKey>(HashMap<TKey, int> counts, TKey key) where TKey : notnull => counts.AddOrUpdate(key, previous => previous + total.Count, total.Count);

        return this with {
            Kinds = Count(Kinds, kind),
            Spaces = Count(Spaces, space),
            Modes = Count(Modes, mode),
            LayerUsage = layer.Match(Some: id => Count(LayerUsage, id), None: () => LayerUsage),
            MaterialUsage = Count(MaterialUsage, material),
            MaterialSources = Count(MaterialSources, source),
            MemoryEstimate = MemoryEstimate + total.Memory,
            OrphanedLayerCount = OrphanedLayerCount + (layer.IsNone ? total.Count : 0),
        };
    }

    private static Fin<HashMap<Guid, int>> Depths(Seq<(int Index, Guid Id, Guid ParentLayerId)> layers) {
        ILookup<Guid, Guid> children = layers.Filter(static layer => layer.Id != Guid.Empty).ToLookup(static layer => layer.ParentLayerId, static layer => layer.Id);
        HashMap<Guid, int> depths = toHashMap(children[Guid.Empty].SelectMany(root => SuperEnumerable.TraverseBreadthFirst(
            (Id: root, Depth: 0), parent => children[parent.Id].Select(child => (Id: child, Depth: parent.Depth + 1)))));
        return depths.Count == layers.Count ? depths : layers.Filter(layer => !depths.ContainsKey(layer.Id)).Strict() switch {
            { IsEmpty: true } => Fault.Of(RhinoReason.Repeated, layers),
            var unresolved => Fault.Of(unresolved.Select(static layer => layer.ParentLayerId).Except(unresolved.Select(static layer => layer.Id)).Any()
                ? RhinoReason.Missing : RhinoReason.Circular, unresolved),
        };
    }

    // --- [INTEGRITY]

    public static IO<(bool Sound, string Report)> Audit(RhinoDoc doc, bool attemptRepair = false)
        => use(static () => new TextLog())
            .Bind(log => IO.lift(() => (Sound: doc.Audit(log, attemptRepair), Report: log.ToString())))
            .Bracket()
            .OnMainThread;
}
