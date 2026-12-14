using System.Collections.Generic;
using System.Runtime.CompilerServices;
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
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Effects;
using Rhino;
using Rhino.Render.PostEffects;

namespace Darkroom.Chain;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ChainEntry(Guid Kind, bool On, float Mix) {
    public bool Runs => On && Mix is not 0f;
}

internal sealed record EffectRow<TState>(TState Default, Func<TState, PixelPass, PassContext, Fin<Option<PixelPass>>> Pass) {
    public string Name { get; init; } = typeof(TState).Name;
    public Seq<string> StatePath { get; init; }
    public Seq<(string Name, Func<TState, TState> Look)> Looks { get; init; }
    public Func<TState, Seq<GuideRole>> Guides { get; init; } = static _ => [];
    public Func<TState, Seq<Guid>> Lights { get; init; } = static _ => [];
    public Func<TState, StageFiles> Files { get; init; } = static _ => new();
    public Func<TState, float, PassContext, PassContext> Continued { get; init; } = static (_, _, context) => context;
    public Option<float> Mix { get; init; } = Some(1f);
    public bool Listed { get; init; }

    public Fin<StageBinding> Bound(string owner, PostEffectType stage, ValueSet values)
        => values.State(owner, Default, StatePath).Map(state => new StageBinding(
            stage, Guides(state), Lights(state), Files(state), (input, context) => Pass(state, input, context), (mix, context) => Continued(state, mix, context)));

    public Fin<ValueSet> Looked(string owner, Func<TState, TState> look, ValueSet values)
        => values.State(owner, Default, StatePath).Map(state => ValueSet.Fields(owner, look(state), StatePath));
}

internal sealed record StageBinding(
    PostEffectType Stage, Seq<GuideRole> Guides, Seq<Guid> Lights, StageFiles Files,
    Func<PixelPass, PassContext, Fin<Option<PixelPass>>> Pass, Func<float, PassContext, PassContext> Continued) {
    public Fin<Option<ChainStep>> Step(float mix, PixelPass input, PassContext context)
        => Pass(input, context).Map(found =>
            from pass in found
            from mixed in BlendingMode.Normal.Mixed(input, pass, mix, [])
            select new ChainStep(Stage, input, pass, mix, mixed, Continued(mix, context)));
}

internal sealed record ChainStep(PostEffectType Stage, PixelPass Input, PixelPass Pass, float Mix, PixelPass Mixed, PassContext Context);

internal sealed record ChainGraph(Seq<ChainStep> Steps, PixelPass Root, PassContext Context) {
    public Fin<ChainGraph> Extended(StageBinding stage, float mix, Option<OutputDepth> depth)
        => stage.Step(mix, Root, Context with { Depth = Context.Formed ? depth : None })
            .Map(found => found.Map(step => new ChainGraph(Steps.Add(step), step.Mixed, step.Context)).IfNone(this));
}

internal sealed record EffectKind(
    Guid Id, string Name, PostEffectType Stage, bool Listed, Option<float> Mix,
    Seq<(string Name, Func<ValueSet, Fin<ValueSet>> Look)> Looks,
    Func<ValueSet, Fin<StageBinding>> Bound) {
    public static EffectKind Of<TState>(Guid id, PostEffectType stage, EffectRow<TState> row)
        => new(
            id, row.Name, stage, row.Listed, row.Mix,
            row.Looks.Map(look => (look.Name, (Func<ValueSet, Fin<ValueSet>>)(values => row.Looked(EntryKey.TypeOwner(id), look.Look, values)))),
            values => row.Bound(EntryKey.TypeOwner(id), stage, values));
}

internal sealed record ChainState(Seq<ChainEntry> Entries, ValueSet Values) {

    // --- [FRAME]

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Option<Guid> Frame { get; init; }

    // --- [CATALOG]

    private static readonly Lazy<(HashMap<Guid, EffectKind> Kinds, ChainState Default)> s_declared = new(static () => (
        toHashMap(EffectKinds.Ordered.Map(static kind => (kind.Id, kind))),
        new ChainState([.. EffectKinds.Ordered.Filter(static kind => kind.Listed).Map(static kind => new ChainEntry(kind.Id, On: true, kind.Mix.IfNone(1f)))], ValueSet.Of([]))));

    private static readonly ConditionalWeakTable<ValueSet, Func<Guid, Fin<StageBinding>>> s_bindings = [];

    internal static ChainState Default => s_declared.Value.Default;

    private Func<Guid, Fin<StageBinding>> Bindings
        => s_bindings.GetValue(Values, static values => memoUnsafe<Guid, Fin<StageBinding>>(id =>
            s_declared.Value.Kinds.Find(id).ToFin(Fault.Of(DarkroomReason.Unlisted, id)).Bind(kind => kind.Bound(values))));

    // --- [CHAINS]

    private static readonly FileCache<PixelFrame> s_images = new(static path => ImageDecoding.Read(path));
    private static readonly FileCache<ColorTransform> s_luts = new(LutFormat.Read);

    private Fin<Seq<(StageBinding Stage, float Mix)>> Running
        => Entries.Filter(static entry => entry.Runs).Traverse(entry => Bindings(entry.Kind).Map(stage => (Stage: stage, entry.Mix))).As()
            .Map(static runs => toSeq(runs.OrderBy(static run => run.Stage.Stage)));

    internal Seq<GuideRole> Needs => Wanted(static stage => stage.Guides);

    internal Seq<Guid> Lights => Wanted(static stage => stage.Lights);

    private Seq<T> Wanted<T>(Func<StageBinding, Seq<T>> parts) => Running.Map(runs => runs.Bind(run => parts(run.Stage)).Distinct()).IfFail(static _ => Seq<T>());

    internal IO<ChainGraph> Graph(PixelPass input, PassContext context)
        => from runs in IO.lift(Running)
           from images in s_images.Held(Values, runs.Bind(static run => run.Stage.Files.Images))
           from luts in s_luts.Held(Values, runs.Bind(static run => run.Stage.Files.Luts))
           from graph in IO.lift(runs.FoldM(
               new ChainGraph([], input, context with { Images = images, Luts = luts }), (graph, run) => graph.Extended(run.Stage, run.Mix, context.Depth)).As())
           select graph;

    // --- [DOCUMENTS]

    internal static IO<ChainState> Read(RhinoDoc doc)
        => EffectList.State<DarkroomEffect, ChainState>(doc).Map(static state => state with { Frame = None });

    internal IO<ChainState> Restored(RhinoDoc doc)
        => from prior in Read(doc)
           from committed in when(this != prior, Commits.Commit(doc, nameof(Restored), new RedrawPolicy.AllViews(Deferred: true),
               EffectList.Tune<DarkroomEffect, ChainState>(doc, this)).Map(static _ => unit)).As()
           select this;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FileCache<T>(Func<string, IO<T>> read) where T : class {
    private readonly AtomHashMap<string, (DateTime Written, WeakReference<T> Value)> _files = AtomHashMap<string, (DateTime Written, WeakReference<T> Value)>();
    private readonly ConditionalWeakTable<ValueSet, object> _holders = [];

    public IO<HashMap<string, T>> Held(ValueSet owner, Seq<string> paths)
        => from loaded in paths.Distinct().Traverse(path => Loaded(path).Map(value => (path, value))).As()
           let files = toHashMap(loaded)
           from held in IO.lift(() => _holders.AddOrUpdate(owner, files))
           select files;

    private IO<T> Loaded(string path)
        => IO.lift(() => File.GetLastWriteTimeUtc(path)).Bind(written =>
            _files.Find(path).Filter(kept => kept.Written == written).Bind(static kept => kept.Value.TryGetTarget(out T? held) ? Some(held) : None)
                .Match(Some: IO.pure, None: () => Read(path, written)));

    private IO<T> Read(string path, DateTime written)
        => from value in read(path)
           from kept in IO.lift(() => _files.AddOrUpdate(path, (written, new WeakReference<T>(value))))
           select value;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectRow {
    public static EffectRow<TState> Of<TState>() where TState : IPixelStage<TState>
        => new(TState.Default, TState.Pass) { Looks = TState.Looks, Guides = TState.Guides, Lights = TState.Lights, Files = TState.Files, Continued = TState.Continued };
}

internal static class StoredStates {
    private const string Discriminator = "$type";

    private static readonly FrozenSet<string> s_wrapped =
        Seq(nameof(NoiseBasis.Voronoi), nameof(NoiseBasis.Perlin), nameof(NoiseBasis.Wave), nameof(NoiseBasis.Gabor)).Map(Text).ToFrozenSet(StringComparer.Ordinal);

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
        public Fin<TState> State<TState>(string owner, TState @default, Seq<string> prefix = default)
            => toHashMap(values.Entries.AsIterable().Filter(entry => string.Equals(entry.Key.Owner, owner, StringComparison.Ordinal))) switch {
                { IsEmpty: true } => @default,
                var stored => Migrated<TState>(stored, ValueSet.Fields(owner, @default, prefix).Entries.AddOrUpdateRange(stored.AsIterable()), prefix.Count)
                    .Recalled(owner, @default, prefix),
            };
    }

    private static ValueSet Migrated<TState>(HashMap<EntryKey, string> stored, HashMap<EntryKey, string> leaves, int depth)
        => new(toHashMap(
            from entry in toSeq(stored.AsIterable())
            let key = Placed(entry.Key, leaves)
            where key == entry.Key || !stored.ContainsKey(key)
            from text in key.Path.At(depth).Bind(static field => Optional(s_retyped.GetValueOrDefault((typeof(TState), field))))
                .Match(Some: retype => retype(entry.Value), None: () => Some(entry.Value)).ToSeq()
            select (key, text)));

    private static EntryKey Placed(EntryKey key, HashMap<EntryKey, string> leaves)
        => toSeq(Range(0, key.Path.Count))
            .Find(depth => key.Path[depth] is not (Discriminator or nameof(NoiseBasis.Voronoi.Noise))
                && leaves.Find(new EntryKey(key.Owner, key.Path.Take(depth).Add(Discriminator))).Exists(s_wrapped.Contains))
            .Map(depth => key with { Path = key.Path.Take(depth) + nameof(NoiseBasis.Voronoi.Noise).Cons(key.Path.Skip(depth)) })
            .IfNone(key);

    private static Func<string, Option<string>> Renamed<T>(Seq<(T Stored, string Key)> keys) => Replaced(toHashMap(keys.Map(static key => (Text(key.Stored), Text(key.Key)))));

    private static Func<string, Option<string>> Replaced(HashMap<string, string> texts) => text => texts.Find(text).IfNone(text);

    private static string Text<T>(T key) => JsonSerializer.Serialize(key);
}
