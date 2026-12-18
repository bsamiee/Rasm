using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PassGraphRegime {
    Fused,
    RetainedLook,
}

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Metal", "PassGraph")]
public class PassGraphBenchmarks {
    private PixelPass? _pass;
    private Seq<PixelPass.Measured> _readings;
    private HashMap<UInt128, UInt128> _contents;
    private int _expectedNodes;
    private ulong _expectedDigest;

    [Params(4, 12, 24)]
    public int Stages { get; init; }

    [ParamsAllValues]
    public PassGraphRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_pass, _readings) = Regime switch {
            PassGraphRegime.Fused => (FusedChain(Stages), Seq<PixelPass.Measured>()),
            PassGraphRegime.RetainedLook => RetainedLook(Stages),
        };
        PassGraph probe = new(static source => throw new InvalidOperationException(source.ToString()), None);
        Seq<(Node Node, bool Required)> identified = probe.Identified(_pass, _readings).ThrowIfFail();
        DigestValidator.Require(nameof(Compile), identified.Count is 1 && identified[0].Required == (Regime is PassGraphRegime.RetainedLook));
        _contents = HashMap((identified[0].Node.Digest, (UInt128)DeterministicLcg.DefaultSeed));
        Seq<Node> compiled = probe.Compiled(_pass, _contents, static _ => None, _readings).ThrowIfFail();
        _expectedNodes = compiled.Count;
        DigestValidator.Require(nameof(Compile), Regime switch {
            PassGraphRegime.Fused => _expectedNodes is 2,
            PassGraphRegime.RetainedLook => _expectedNodes > Stages,
        });
        _expectedDigest = DigestValidator.RequireNonZeroDigest(
            nameof(Compile), DigestValidator.HashSpan<UInt128>([.. compiled.Map(static node => node.Digest)]));
    }

    [Benchmark]
    public int Compile() {
        PassGraph graph = new(static source => throw new InvalidOperationException(source.ToString()), None);
        _ = graph.Identified(DigestValidator.Required(_pass), _readings).ThrowIfFail();
        return graph.Compiled(DigestValidator.Required(_pass), _contents, static _ => None, _readings).ThrowIfFail().Count;
    }

    [GlobalCleanup]
    public void Verify() {
        PassGraph graph = new(static source => throw new InvalidOperationException(source.ToString()), None);
        _ = graph.Identified(DigestValidator.Required(_pass), _readings).ThrowIfFail();
        Seq<Node> compiled = graph.Compiled(DigestValidator.Required(_pass), _contents, static _ => None, _readings).ThrowIfFail();
        DigestValidator.RequireEqual(nameof(Compile), _expectedNodes, compiled.Count);
        DigestValidator.RequireEqual(
            nameof(Compile), _expectedDigest, DigestValidator.HashSpan<UInt128>([.. compiled.Map(static node => node.Digest)]));
    }

    private static PixelPass FusedChain(int stages) {
        ColorTransform.Cdl correction = new(CdlStyle.FwdNoClamp, new(1.02f, 1f, 0.98f), new(0.01f), new(1.04f), 1.05f);
        ColorTransform.Affine balance = new(Matrix4x4.CreateScale(0.99f, 1f, 1.01f));
        ColorTransform.GamutCompression compression = new(GamutCompression.Reference);
        return toSeq(Range(0, stages)).Fold(new PixelPass.Frame(), (PixelPass input, int index) => new PixelPass.Point(input, (index % 3) switch {
            0 => balance,
            1 => correction,
            _ => compression,
        }));
    }

    private static (PixelPass Root, Seq<PixelPass.Measured> Readings) RetainedLook(int stages) {
        EffectContext context = new(PixelExtent.Reference, Gamut.Acescg, DisplayDevice.DisplayP3) { Depth = OutputDepth.UInt8 };
        PixelPass root = Plates.Look(stages).Graph(new PixelPass.Frame(), context, EffectFiles.Create()).Run().Root;
        Scope.Histogram histogram = Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail();
        Seq<PixelPass.Measured> readings = [
            new(root, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.Acescg)),
            new(root, new Measurement.Percentiles(0.01f, 0.99f, Gamut.Acescg)),
            new(root, new Measurement.Clipping(new LevelRange(0.01f, 0.99f))),
            new(root, new Measurement.Scope(histogram)),
        ];
        return (root, readings);
    }
}
