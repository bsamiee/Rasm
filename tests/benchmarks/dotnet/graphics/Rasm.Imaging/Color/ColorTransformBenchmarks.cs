using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Benchmarks.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Color")]
public class ColorTransformBenchmarks {
    private ColorTransform? _chain;

    [Params(2, 16, 64)]
    public int Stages { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<ColorTransform> grade = [
            new ColorTransform.Affine(Matrix4x4.CreateScale(1.04f, 0.98f, 1.01f)),
            new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.04f, 1f, 0.97f), new(0.01f), new(1.05f), 1.08f),
            Transfer.Gamma.Srgb.Encode,
            Transfer.Gamma.Srgb.Decode,
        ];
        _chain = ColorTransform.Of(toSeq(Range(0, Stages)).Map(index => grade[index % grade.Count]).Strict());
        Verify();
    }

    [Benchmark]
    public ColorTransform Inverse() => ProceduralFixtures.Required(_chain).Inverse().ThrowIfFail();

    [GlobalCleanup]
    public void Verify() {
        ColorTransform inverse = Inverse();
        DigestValidator.RequireEqual(nameof(Stages), Stages, inverse.Steps.Count);
        DigestValidator.Require(nameof(Inverse), inverse.Steps.Last.Exists(static step => step is ColorTransform.Affine { Matrix.M11: > 0.96f and < 0.97f }));
    }
}
