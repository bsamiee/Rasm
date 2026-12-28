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
               let ids = layers.ToFrozenDictionary(static layer => layer.Index, static layer => layer.Id)
               from definitions in Definitions.Live(doc)
               from standing in ObjectTarget.All.InSpace(ActiveSpace.None).In(doc)
               let rows = (standing + definitions.Bind(static definition => Conversions.Rows(definition.GetObjects()))).Map(found => {
                   ObjectAttributes attributes = found.Attributes;
                   using Material? material = found.GetMaterial(frontMaterial: true);
                   return (Kind: found.ObjectType, attributes.Space, attributes.Mode, Layer: ids.TryGetValue(attributes.LayerIndex, out Guid layer) ? Some(layer) : None,
                       attributes.MaterialSource, Material: Optional(material).Bind(static held => Conversions.Present(held.RenderMaterialInstanceId)), Memory: found.MemoryEstimate());
               }).Strict()
               select new DocumentStatistics {
                   Kinds = Counted(rows, static row => row.Kind),
                   Spaces = Counted(rows, static row => row.Space),
                   Modes = Counted(rows, static row => row.Mode),
                   LayerUsage = Counted(rows.Choose(static row => row.Layer), static id => id),
                   MaterialUsage = Counted(rows, static row => row.Material),
                   MaterialSources = Counted(rows, static row => row.MaterialSource),
                   MemoryEstimate = rows.Fold(0UL, static (total, row) => total + row.Memory),
                   OrphanedLayerCount = rows.Filter(static row => row.Layer.IsNone).Count,
                   LayerDepths = depths,
                   DefinitionGraph = DefinitionGraph.Of(doc, definitions),
                   Created = Conversions.PresentUtc(doc.DateCreated).IfNone(Instant.MinValue),
                   Edited = Conversions.PresentUtc(doc.DateLastEdited).IfNone(Instant.MinValue),
                   FileVersion = doc.ReadFileVersion(),
                   Template = Conversions.Present(doc.TemplateFileUsed).Bind(static used => FilePath.From(used).ToOption()),
               }).Bracket().OnMainThread
           from file in DocumentFileMetrics.Read(doc)
           select counted with { FileLength = file.FileLength };

    private static HashMap<TKey, int> Counted<T, TKey>(Seq<T> rows, Func<T, TKey> key) where TKey : notnull => LanguageExt.HashMap.createRange(rows.CountBy(key));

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
