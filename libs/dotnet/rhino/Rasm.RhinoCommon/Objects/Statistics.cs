using System.Collections.Generic;
using Rasm.RhinoCommon.Blocks;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentStatistics {
    public required HashMap<ObjectType, int> Kinds { get; init; }

    public required HashMap<ActiveSpace, int> Spaces { get; init; }

    public required HashMap<ObjectMode, int> Modes { get; init; }

    public required HashMap<Guid, int> LayerUsage { get; init; }

    public required HashMap<Option<Guid>, int> MaterialUsage { get; init; }

    public required HashMap<ObjectMaterialSource, int> MaterialSources { get; init; }

    public required ulong MemoryEstimate { get; init; }

    public required HashMap<Guid, int> LayerDepths { get; init; }

    public required DefinitionGraph DefinitionGraph { get; init; }

    public Option<long> FileLength { get; init; }

    // --- [MEASURES]

    public int ObjectCount => Enumerable.Sum(Kinds.Values);

    public int LayerLevelCount => LayerDepths.Values.Fold(0, static (levels, depth) => int.Max(levels, depth + 1));

    public int PlacementCount => DefinitionGraph.Placements.Values.Sum(static placed => placed.Count);

    // --- [READS]

    public static IO<DocumentStatistics> Read(RhinoDoc doc)
        => from groups in IO.lift(() => toSeq(ObjectTarget.All(doc.Objects, ObjectType.AnyObject).AggregateBy(
               static found => (
                   Kind: found.ObjectType, found.Attributes.Space, found.Attributes.Mode, Layer: found.Attributes.LayerIndex,
                   Material: Optional(found.GetMaterial(frontMaterial: true)).Bind(static material => Conversions.Present(material.RenderMaterialInstanceId)),
                   found.Attributes.MaterialSource),
               (Count: 0, Memory: 0UL),
               static (total, found) => (Count: total.Count + 1, Memory: total.Memory + found.MemoryEstimate()))).Strict())
           from usage in IO.lift(() => Counted(groups, row => doc.Layers[row.Layer].Id))
           from depths in IO.lift(() => toHashMap(Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted)
               .Map(static layer => (layer.Id, Depth: layer.FullPath.AsSpan().Count(ModelComponent.NamePathSeparator)))))
           from graph in DefinitionGraph.Read(doc)
           from length in IO.lift(() => Conversions.Present(doc.Path).Map(static path => new FileInfo(path)).Filter(static file => file.Exists).Map(static file => file.Length))
           select new DocumentStatistics {
               Kinds = Counted(groups, static row => row.Kind),
               Spaces = Counted(groups, static row => row.Space),
               Modes = Counted(groups, static row => row.Mode),
               LayerUsage = usage,
               MaterialUsage = Counted(groups, static row => row.Material),
               MaterialSources = Counted(groups, static row => row.MaterialSource),
               MemoryEstimate = groups.Fold(0UL, static (total, held) => total + held.Value.Memory),
               LayerDepths = depths,
               DefinitionGraph = graph,
               FileLength = length,
           };

    private static HashMap<TKey, int> Counted<TRow, TKey>(Seq<KeyValuePair<TRow, (int Count, ulong Memory)>> groups, Func<TRow, TKey> key) where TKey : notnull
        => LanguageExt.HashMap.createRange(groups.AggregateBy(held => key(held.Key), 0, static (total, held) => total + held.Value.Count));
}
