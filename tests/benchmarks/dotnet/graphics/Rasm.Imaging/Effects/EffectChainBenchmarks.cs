using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Benchmarks.Effects;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Effects")]
public class EffectChainBenchmarks {
    private readonly EffectContext _context = new(PixelExtent.Reference, Gamut.Acescg, DisplayDevice.DisplayP3) { Depth = OutputDepth.UInt8 };
    private readonly EffectFiles _files = EffectFiles.Create();
    private readonly PixelPass.Frame _input = new();
    private EffectChain _chain = EffectChain.Empty;
    private Guid _selected;
    private Seq<Effect> _replacement;
    private byte[] _json = [];
    private ulong _expected;

    [Params(4, 12, 24)]
    public int Stages { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _chain = Plates.Look(Stages);
        Effect selected = _chain.Effects[Stages - 3];
        (_selected, _replacement) = (selected.Id, [selected with { Mix = 0.5f }]);
        _json = JsonSerializer.SerializeToUtf8Bytes(_chain, EffectCatalog.Standard.Info);
        _expected = Digest();
    }

    [Benchmark]
    public EffectChain Apply() => _chain.Edited(effect => effect.Id == _selected, _replacement).ThrowIfFail();

    [Benchmark]
    public EffectGraph Lower() => _chain.Graph(_input, _context, _files).Run();

    [Benchmark]
    public EffectChain Deserialize() => JsonSerializer.Deserialize(_json, EffectCatalog.Standard.Info) ?? throw new InvalidDataException("Decoded look chain was null.");

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(EffectChain), _expected, Digest());

    private ulong Digest() {
        EffectChain edited = Apply();
        EffectGraph graph = Lower();
        EffectChain decoded = Deserialize();
        int sceneIndex = Stages - 3;
        double exposure = _context.Exposure + _chain.Effects.OfType<Effect<SceneExposure>>().Sum(static effect => (double)effect.State.Stops);
        double rounding = Stages * (double.BitIncrement(1d) - 1d);
        DigestValidator.Require(nameof(Apply), edited.Effects.Count == Stages && _chain.Effects[sceneIndex].Mix is 1f
            && edited.Effects.Zip(_chain.Effects).Index().All(entry =>
                entry.Item.First == (entry.Index == sceneIndex ? entry.Item.Second with { Mix = 0.5f } : entry.Item.Second)));
        DigestValidator.Require(nameof(Lower), graph.Steps.Count == Stages && graph.Context.Formed
            && graph.Steps.Map(static step => step.Effect.Id).SequenceEqual(_chain.Effects.Map(static effect => effect.Id)));
        DigestValidator.RequireFiniteInRange($"{nameof(Lower)} exposure in stops", graph.Context.Exposure, exposure - rounding, exposure + rounding);
        DigestValidator.Require(nameof(Deserialize), decoded.Unread.IsEmpty && decoded.Effects.Count == Stages
            && decoded.Effects.Map(static effect => effect.Id).SequenceEqual(_chain.Effects.Map(static effect => effect.Id))
            && JsonSerializer.SerializeToUtf8Bytes(decoded, EffectCatalog.Standard.Info).AsSpan().SequenceEqual(_json));
        return DigestValidator.RequireNonZeroDigest(nameof(EffectChain), DigestValidator.HashSpan([
            .. edited.Effects.Map(static effect => (double)effect.Mix),
            .. graph.Steps.Map(static step => step.Context.Exposure),
            .. decoded.Effects.Map(static effect => (double)effect.Kind.Stage.Key),
        ]));
    }
}
