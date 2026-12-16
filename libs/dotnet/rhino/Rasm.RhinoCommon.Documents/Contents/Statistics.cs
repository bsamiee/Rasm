using System.Collections.Generic;
using NodaTime;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Contents;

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
        => (from objects in ObjectTarget.All.Every(ObjectType.AnyObject).In(doc)
            from groups in IO.lift(() => toSeq(objects.AggregateBy(
                    static found => (
                        Kind: found.ObjectType, found.Attributes.Space, found.Attributes.Mode, Layer: found.Attributes.LayerIndex,
                        Material: Optional(found.GetMaterial(frontMaterial: true)).Bind(static material => Conversions.Present(material.RenderMaterialInstanceId)),
                        found.Attributes.MaterialSource),
                    (Count: 0, Memory: 0UL),
                    static (total, found) => (Count: total.Count + 1, Memory: total.Memory + found.MemoryEstimate())))
                .Strict())
            from usage in IO.lift(() => Counted(groups, row => doc.Layers[row.Layer].Id))
            from layers in IO.lift(() => Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Strict())
            let parents = toHashMap(layers.Map(static layer => (layer.Id, layer.ParentLayerId)))
            from graph in DefinitionGraph.Read(doc)
            from facts in IO.lift(() => (
                Length: Conversions.Present(doc.Path).Map(static path => new FileInfo(path)).Filter(static file => file.Exists).Map(static file => file.Length),
                Created: LocalDateTime.FromDateTime(doc.DateCreated),
                Edited: LocalDateTime.FromDateTime(doc.DateLastEdited),
                Version: doc.ReadFileVersion(),
                Template: Conversions.Present(doc.TemplateFileUsed).Bind(static path => FilePath.From(path).ToOption())))
            select new DocumentStatistics {
                Kinds = Counted(groups, static row => row.Kind),
                Spaces = Counted(groups, static row => row.Space),
                Modes = Counted(groups, static row => row.Mode),
                LayerUsage = usage,
                MaterialUsage = Counted(groups, static row => row.Material),
                MaterialSources = Counted(groups, static row => row.MaterialSource),
                MemoryEstimate = groups.Fold(0UL, static (total, held) => total + held.Value.Memory),
                LayerDepths = toHashMap(layers.Map(layer => (layer.Id, Depth: LanguageExt.List.unfold(
                    layer.ParentLayerId,
                    parent => parents.Find(parent).Map(grand => (parent, grand))).Count()))),
                DefinitionGraph = graph,
                FileLength = facts.Length,
                Created = facts.Created,
                Edited = facts.Edited,
                FileVersion = facts.Version,
                Template = facts.Template,
            }).OnMainThread;

    // --- [MAINTENANCE]

    public static IO<PurgeStatistics> Purge(RhinoDoc doc, PurgeFilter filter = PurgeFilter.All) => IO.lift(() => doc.Purge(filter, quiet: true)).OnMainThread;

    public static IO<(bool Sound, string Report)> Audit(RhinoDoc doc, bool repair = false)
        => use(static () => new TextLog()).Bind(log => IO.lift(() => (Sound: doc.Audit(log, repair), Report: log.ToString()))).Bracket().OnMainThread;

    private static HashMap<TKey, int> Counted<TRow, TKey>(Seq<KeyValuePair<TRow, (int Count, ulong Memory)>> groups, Func<TRow, TKey> key) where TKey : notnull
        => LanguageExt.HashMap.createRange(groups.AggregateBy(held => key(held.Key), 0, static (total, held) => total + held.Value.Count));
}
