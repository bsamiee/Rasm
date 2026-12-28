using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal.Pictures;
using Rasm.Metal.Reconstruction;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PictureGraph")]
public class PictureGraphBenchmarks {
    private Picture? _pass;
    private Seq<Picture.Measured> _readings;
    private HashMap<UInt128, UInt128> _contents;
    private GpuSupport? _support;
    private int _expectedNodes;
    private ulong _expectedDigest;

    private const int Stages = 24;

    [Params(false, true)]
    public bool RetainsIntermediates { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _support = MetalRenderer.Default.Run().Support;
        (_pass, _readings) = RetainsIntermediates ? RetainedLook(Stages) : (FusedChain(Stages), []);
        PictureGraph probe = Lower(_pass);
        Seq<(Node Node, bool Required)> identified = probe.Identified();
        DigestValidator.Require(nameof(Compile), identified.Count is 1 && identified[0].Required == RetainsIntermediates);
        _contents = HashMap((identified[0].Node.Digest, (UInt128)DeterministicLcg.DefaultSeed));
        Seq<Node> compiled = probe.Compiled(_contents, static _ => None);
        _expectedNodes = compiled.Count;
        DigestValidator.Require(nameof(Compile), RetainsIntermediates ? _expectedNodes > Stages : _expectedNodes is 2);
        _expectedDigest = DigestValidator.RequireNonZeroDigest(
            nameof(Compile), DigestValidator.HashSpan([.. compiled.Map(static node => node.Digest)]));
    }

    [Benchmark]
    public int Compile() => Compiled().Count;

    [GlobalCleanup]
    public void Verify() {
        Seq<Node> compiled = Compiled();
        DigestValidator.RequireEqual(nameof(Compile), _expectedNodes, compiled.Count);
        DigestValidator.RequireEqual(
            nameof(Compile), _expectedDigest, DigestValidator.HashSpan([.. compiled.Map(static node => node.Digest)]));
    }

    private PictureGraph Lower(Picture root)
        => PictureGraph.Lowered(root, _readings, static source => throw new InvalidOperationException(source.ToString()), DigestValidator.Required(_support)).ThrowIfFail();

    private Seq<Node> Compiled() {
        PictureGraph graph = Lower(DigestValidator.Required(_pass));
        _ = graph.Identified();
        return graph.Compiled(_contents, static _ => None);
    }

    private static Picture FusedChain(int stages) {
        ColorTransform.Cdl correction = new(CdlStyle.FwdNoClamp, new(1.02f, 1f, 0.98f), new(0.01f), new(1.04f), 1.05f);
        ColorTransform.Affine balance = new(Matrix4x4.CreateScale(0.99f, 1f, 1.01f));
        ColorTransform.GamutCompression compression = new(GamutCompression.Reference);
        return toSeq(Range(0, stages)).Fold(new Picture.Frame(), (Picture input, int index) => new Picture.Point(input, (index % 3) switch {
            0 => balance,
            1 => correction,
            _ => compression,
        }));
    }

    private static (Picture Root, Seq<Picture.Measured> Readings) RetainedLook(int stages) {
        EffectContext context = new(PixelExtent.Reference, Gamut.Acescg, DisplayDevice.DisplayP3) { Depth = OutputDepth.UInt8 };
        Picture root = Plates.Look(stages).Graph(new Picture.Frame(), context, EffectFiles.Create()).Run().Root;
        Scope.Histogram histogram = Scope.Histogram.Validated(binsPerStop: 16, topStop: 8, Gamut.Acescg).ThrowIfFail();
        Seq<Picture.Measured> readings = [
            new(root, new Measurement.Luminance(FrameStatistic.MeanColor, Gamut.Acescg)),
            new(root, new Measurement.Percentiles(0.01f, 0.99f, Gamut.Acescg)),
            new(root, new Measurement.Clipping(new LevelRange(0.01f, 0.99f))),
            new(root, new Measurement.Scope(histogram)),
        ];
        return (root, readings);
    }
}
