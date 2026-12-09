using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization;
using Darkroom.Catalog;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Metal;
using Rasm.Rhino.Document;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Render.Effects;
using Rhino;
using Rhino.Render.PostEffects;

namespace Darkroom.Chain;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ChainEntry(Guid Kind, bool On, float Mix);

internal sealed record EffectRow<TState>(TState Default, Func<TState, PixelPass, PassContext, Fin<Option<PixelPass>>> Pass) {
    public string Name { get; init; } = typeof(TState).Name;
    public Seq<string> StatePath { get; init; }
    public Seq<(string Name, Func<TState, TState> Look)> Looks { get; init; }
    public Func<TState, Seq<GuideRole>> Guides { get; init; } = static _ => [];
    public Func<TState, StageFiles> Files { get; init; } = static _ => new();
    public Func<TState, float, PassContext, PassContext> Continued { get; init; } = static (_, _, context) => context;
    public Option<float> Mix { get; init; } = Some(1f);
    public bool Listed { get; init; }
}

internal sealed record ChainStep(PostEffectType Stage, PixelPass Input, PixelPass Pass, float Mix, PixelPass Mixed, PassContext Context);

internal sealed record ChainGraph(Seq<ChainStep> Steps, PixelPass Root, PassContext Context);

internal sealed record EffectKind(
    Guid Id, string Name, PostEffectType Stage, bool Listed, Option<float> Mix,
    Seq<(string Name, Func<ValueSet, Fin<ValueSet>> Look)> Looks,
    Func<ValueSet, float, PixelPass, PassContext, Fin<Option<ChainStep>>> Step,
    Func<ValueSet, Fin<Seq<GuideRole>>> Guides,
    Func<ValueSet, Fin<StageFiles>> Files) {
    public static EffectKind Of<TState>(Guid id, PostEffectType stage, EffectRow<TState> row) =>
        EntryKey.TypeOwner(id) switch {
            var owner => new(
                id, row.Name, stage, row.Listed, row.Mix,
                row.Looks.Map(look => (look.Name, (Func<ValueSet, Fin<ValueSet>>)(values => values.State(owner, row.Default, row.StatePath).Map(state => ValueSet.Fields(owner, look.Look(state), row.StatePath))))),
                (values, mix, input, context) =>
                    from state in values.State(owner, row.Default, row.StatePath)
                    from found in row.Pass(state, input, context)
                    select from pass in found
                           from mixed in BlendingMode.Normal.Mixed(input, pass, mix, [])
                           select new ChainStep(stage, input, pass, mix, mixed, row.Continued(state, mix, context)),
                values => values.State(owner, row.Default, row.StatePath).Map(row.Guides),
                values => values.State(owner, row.Default, row.StatePath).Map(row.Files)),
        };
}

internal sealed record ChainState(Seq<ChainEntry> Entries, ValueSet Values) {

    // --- [FRAME]

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Option<Guid> Frame { get; init; }

    // --- [CATALOG]

    private static readonly Lazy<(HashMap<Guid, EffectKind> Kinds, ChainState Default)> s_declared = new(static () => (
        toHashMap(EffectKinds.Ordered.Map(static kind => (kind.Id, kind))),
        new ChainState([.. EffectKinds.Ordered.Filter(static kind => kind.Listed).Map(static kind => new ChainEntry(kind.Id, On: true, kind.Mix.IfNone(1f)))], ValueSet.Empty)));

    internal static ChainState Default => s_declared.Value.Default;

    // --- [CHAINS]

    private Fin<Seq<(EffectKind Kind, float Mix)>> Running =>
        Entries.Filter(static entry => entry.On).Traverse(static entry =>
                s_declared.Value.Kinds.Find(entry.Kind).ToFin(Fault.Of(DarkroomReason.Unlisted, entry.Kind)).Map(kind => (Kind: kind, entry.Mix))).As()
            .Map(static runs => toSeq(runs.OrderBy(static run => run.Kind.Stage)));

    internal Seq<GuideRole> Needs =>
        Running.Bind(runs => runs.Traverse(run => run.Kind.Guides(Values)).As()).Map(static needs => needs.Flatten().Distinct()).IfFail(static _ => Seq<GuideRole>());

    private static readonly AtomHashMap<string, (DateTime Written, PixelFrame Value)> s_images = AtomHashMap<string, (DateTime Written, PixelFrame Value)>();
    private static readonly AtomHashMap<string, (DateTime Written, ColorTransform Value)> s_luts = AtomHashMap<string, (DateTime Written, ColorTransform Value)>();

    internal IO<ChainGraph> Graph(PixelPass input, PassContext context) =>
        from runs in IO.lift(Running)
        from files in IO.lift(runs.Traverse(run => run.Kind.Files(Values)).As())
        from images in Cached(s_images, files.Bind(static held => held.Images).Distinct(), static path => ImageDecoding.Read(path))
        from luts in Cached(s_luts, files.Bind(static held => held.Luts).Distinct(), LutFormat.Read)
        from graph in IO.lift(runs.FoldM(new ChainGraph([], input, context with { Images = images, Luts = luts }), (graph, run) =>
            run.Kind.Step(Values, run.Mix, graph.Root, graph.Context with { Depth = graph.Context.Formed ? context.Depth : None })
                .Map(found => found.Map(step => new ChainGraph(graph.Steps.Add(step), step.Mixed, step.Context)).IfNone(graph))).As())
        select graph;

    private static IO<HashMap<string, T>> Cached<T>(AtomHashMap<string, (DateTime Written, T Value)> cache, Seq<string> paths, Func<string, IO<T>> read) where T : notnull =>
        from values in paths.TraverseM(path => Lookup(cache, path, read).Map(value => (path, value))).As()
        from evicted in IO.lift(() => cache.FilterInPlace((path, _) => paths.Exists(requested => string.Equals(requested, path, StringComparison.Ordinal))))
        select toHashMap(values);

    private static IO<T> Lookup<T>(AtomHashMap<string, (DateTime Written, T Value)> cache, string path, Func<string, IO<T>> read) where T : notnull =>
        from written in IO.lift(() => File.GetLastWriteTimeUtc(path))
        from value in cache.Find(path).Filter(kept => kept.Written == written).Match(
            Some: static kept => IO.pure(kept.Value),
            None: () => read(path).Map(fresh => {
                _ = cache.AddOrUpdate(path, (written, fresh));
                return fresh;
            }))
        select value;

    // --- [DOCUMENTS]

    internal static IO<ChainState> Read(RhinoDoc doc) =>
        EffectList.State<DarkroomEffect, ChainState>(new EffectSource.Document(doc)).Map(static state => state with { Frame = None });

    internal IO<ChainState> Restored(RhinoDoc doc) =>
        from prior in Read(doc)
        from committed in when(this != prior, Commits.Commit(doc, nameof(Restored), new RedrawPolicy.AllViews(Deferred: true),
            EffectList.Tune<DarkroomEffect, ChainState>(new EffectSource.Document(doc), this)).Map(static _ => unit)).As()
        select this;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectRow {
    public static EffectRow<TState> Of<TState>() where TState : IPixelStage<TState> =>
        new(TState.Default, TState.Pass) { Looks = TState.Looks, Guides = TState.Guides, Files = TState.Files, Continued = TState.Continued };
}

internal static class StoredStates {
    private const string Discriminator = "$type";

    private static readonly Seq<string> s_wrapped = Seq(nameof(NoiseBasis.Voronoi), nameof(NoiseBasis.Perlin), nameof(NoiseBasis.Wave), nameof(NoiseBasis.Gabor)).Map(Text);

    private static readonly FrozenDictionary<(Type State, string Field), Func<string, Option<string>>> s_retyped = new Dictionary<(Type State, string Field), Func<string, Option<string>>> {
        [(typeof(SceneExposure), "Meter")] = static _ => None,
        [(typeof(Denoise), nameof(Denoise.Quality))] = Renamed<object>([
            (0, nameof(DenoiseQuality.High)), ("Default", nameof(DenoiseQuality.High)), (4, nameof(DenoiseQuality.Fast)), (5, nameof(DenoiseQuality.Balanced)), (6, nameof(DenoiseQuality.High))]),
        [(typeof(OutputDither), nameof(OutputDither.Method))] = Renamed([("bayer", Dither.Bayer8.Key)]),
        [(typeof(GlyphCells), nameof(GlyphCells.Font))] = Renamed([
            ("simplex", GlyphFont.Menlo.Key), ("plain", GlyphFont.Menlo.Key), ("duplex", GlyphFont.Menlo.Key),
            ("complex", GlyphFont.TimesNewRoman.Key), ("triplex", GlyphFont.TimesNewRoman.Key), ("complex-small", GlyphFont.TimesNewRoman.Key),
            ("script-simplex", GlyphFont.SnellRoundhand.Key), ("script-complex", GlyphFont.Zapfino.Key)]),
    }.ToFrozenDictionary();

    extension(ValueSet values) {
        public Fin<TState> State<TState>(string owner, TState @default, Seq<string> prefix = default) =>
            toHashMap(values.Entries.AsIterable().Filter(entry => string.Equals(entry.Key.Owner, owner, StringComparison.Ordinal))) switch {
                { IsEmpty: true } => @default,
                var stored => ValueSet.Fields(owner, @default, prefix).Entries.AddOrUpdateRange(stored.AsIterable()) switch {
                    var leaves => new ValueSet(toHashMap(
                        from entry in toSeq(stored.AsIterable())
                        let key = Placed(entry.Key, leaves)
                        where key == entry.Key || !stored.ContainsKey(key)
                        from text in key.Path.Skip(prefix.Count).Head
                            .Bind(static field => Optional(s_retyped.GetValueOrDefault((typeof(TState), field))))
                            .Match(Some: retype => retype(entry.Value), None: () => Some(entry.Value)).ToSeq()
                        select (key, text))).Recalled(owner, @default, prefix),
                },
            };
    }

    private static EntryKey Placed(EntryKey key, HashMap<EntryKey, string> leaves) =>
        toSeq(Range(0, key.Path.Count))
            .Find(depth => key.Path[depth] is not (Discriminator or nameof(NoiseBasis.Voronoi.Noise))
                && leaves.Find(new EntryKey(key.Owner, key.Path.Take(depth).Add(Discriminator))).Exists(static type => s_wrapped.Exists(wrapped => string.Equals(type, wrapped, StringComparison.Ordinal))))
            .Map(depth => key with { Path = key.Path.Take(depth) + nameof(NoiseBasis.Voronoi.Noise).Cons(key.Path.Skip(depth)) })
            .IfNone(key);

    private static Func<string, Option<string>> Renamed<T>(Seq<(T Stored, string Key)> keys) =>
        toHashMap(keys.Map(static key => (Text(key.Stored), Text(key.Key)))) switch {
            var texts => text => texts.Find(text) | Some(text),
        };

    private static string Text<T>(T key) => JsonSerializer.Serialize(key);
}
