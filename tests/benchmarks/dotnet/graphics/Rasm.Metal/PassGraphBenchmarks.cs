using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PassGraphRegime {
    Fused = 0,
    Filtered = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PassGraph")]
public class PassGraphBenchmarks : FramePassBenchmarks {
    private static readonly Seq<ColorTransform> s_steps = [
        new ColorTransform.Affine(Matrix4x4.CreateScale(1.04f, 0.98f, 1.01f)),
        new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.04f, 1f, 0.97f), new(0.01f), new(1.05f), 1.08f),
        LutFormat.Cube.Decode(ProceduralFixtures.CreateCubeLutBytes(33)).ThrowIfFail(),
        new ColorTransform.PbrNeutral(),
        new ColorTransform.NegativeDesaturation(),
        Transfer.Gamma.Srgb.Encode,
        Transfer.Gamma.Srgb.Decode,
    ];

    private Option<ulong> _allocated;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    [Params(6, 48)]
    public int Stages { get; init; }

    [ParamsAllValues]
    public PassGraphRegime Regime { get; init; }

    [GlobalSetup(Target = nameof(Encode))]
    public void Prepare() => Start(Chained(new PixelPass.Frame()), MetalFixtures.Plates(Size.Extent, [201u, 202u]));

    [GlobalSetup(Target = nameof(EncodeCached))]
    public void PrepareCached() {
        Start(Chained(MetalFixtures.Data(Size.Extent, MetalFixtures.Plate(Size.Extent, 203u))), [MetalFixtures.Frame(MetalFixtures.Texel, [], Size.Extent)]);
        _allocated = (ulong)MetalFixtures.Device.CurrentAllocatedSize;
    }

    [Benchmark]
    [BenchmarkCategory(NativeMemoryDiagnoser.StableFootprint)]
    public MTLCommandBufferStatus EncodeCached() => Ring.Submit();

    private protected override Unit Verified() =>
        _allocated.Iter(static before => DigestValidator.Require("Metal.TexturePool.NoGrowth", (ulong)MetalFixtures.Device.CurrentAllocatedSize <= before));

    private PixelPass Chained(PixelPass input) =>
        toSeq(Enumerable.Range(0, Stages)).Fold(input, (pass, stage) => (Regime, stage % 3) switch {
            (PassGraphRegime.Filtered, 2) => new PixelPass.Filtered(pass, new ImageFilter.Gaussian(1.25d, WrapMode.Clamp)),
            _ => new PixelPass.Point(pass, s_steps[stage % s_steps.Count]),
        });
}
