using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Benchmarks.Effects;

[BenchmarkCategory("Effects")]
public class EffectChainBenchmarks {
    private readonly EffectContext _context = new(PixelExtent.Reference, Gamut.Acescg, DisplayDevice.DisplayP3);
    private readonly EffectFiles _files = EffectFiles.Create();
    private readonly PixelPass.Frame _input = new();
    private EffectChain _chain = EffectChain.Empty;
    private Seq<EffectEdit> _edit;
    private ulong _expected;

    [Params(3, 12)]
    public int Stages { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<EffectKind> kinds = EffectCatalog.Standard.Kinds;
        EffectKind<SceneExposure> exposure = kinds.OfType<EffectKind<SceneExposure>>().Single();
        EffectKind<ContrastGrade> contrast = kinds.OfType<EffectKind<ContrastGrade>>().Single();
        EffectKind<ChannelMixer> mixer = kinds.OfType<EffectKind<ChannelMixer>>().Single();
        (ImmutableArray<Effect> effects, _) = new DeterministicLcg(DeterministicLcg.DefaultSeed).Generate<Effect>(Stages, (random, index) => {
            (double gain, DeterministicLcg next) = random.NextRange(0.02d, 0.15d);
            Guid id = new(index + 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
            float delta = (float)gain;
            Effect effect = (index % 3) switch {
                0 => new Effect<SceneExposure>(id, exposure, new SceneExposure(delta)),
                1 => new Effect<ContrastGrade>(id, contrast, new ContrastGrade(1f + delta)),
                _ => new Effect<ChannelMixer>(id, mixer, new ChannelMixer(new(1f - delta, delta, 0f), Vector3.UnitY, Vector3.UnitZ)),
            };
            return (effect, next);
        });
        _chain = EffectChain.Validated(toSeq(effects)).ThrowIfFail();
        _edit = [new EffectEdit.Replace(effects[^1] with { Mix = 0.5f })];
        _expected = Digest();
    }

    [Benchmark]
    public EffectChain Replace() => _chain.Applied(_edit).ThrowIfFail();

    [Benchmark]
    public EffectGraph Graph() => _chain.Graph(_input, _context, _files).Run();

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(EffectChain), _expected, Digest());

    private ulong Digest() {
        EffectChain edited = Replace();
        EffectGraph graph = Graph();
        DigestValidator.Require(nameof(Replace), edited.Effects.Count == Stages && edited.Effects[Stages - 1].Mix is 0.5f && _chain.Effects[Stages - 1].Mix is 1f);
        DigestValidator.Require(nameof(Graph), graph.Steps.Count == Stages && graph.Context.Exposure > 0d
            && graph.Steps.Map(static step => step.Effect.Id).SequenceEqual(_chain.Effects.Map(static effect => effect.Id)));
        return DigestValidator.HashSpan<double>([.. edited.Effects.Map(static effect => (double)effect.Mix), .. graph.Steps.Map(static step => step.Context.Exposure)]);
    }
}
