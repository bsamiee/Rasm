using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "PassGraph")]
public class PassGraphBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly PixelPass s_graph5 = BuildChain(stages: 5);
    private static readonly PixelPass s_graph40 = BuildChain(stages: 40);

    private IMTLDevice? _device;
    private PassEncoder? _encoder;
    private MetalTexturePair? _hd;
    private MetalTexturePair? _uhd;

    [GlobalSetup]
    public void PrepareGpu() {
        _device = MetalFixtures.RequireDevice();
        _encoder = PassEncoder.For(_device).Run();
        _hd = new MetalTexturePair(_device, MetalFixtures.FullHd, ProceduralFixtures.CreateHdrPlate(MetalFixtures.FullHd.Width, MetalFixtures.FullHd.Height, seed: 201u));
        _uhd = new MetalTexturePair(_device, MetalFixtures.UltraHd, ProceduralFixtures.CreateHdrPlate(MetalFixtures.UltraHd.Width, MetalFixtures.UltraHd.Height, seed: 202u));

        ulong hd5 = EncodeAndRunDag(stageCount: 5, ultraHd: false);
        ulong hd40 = EncodeAndRunDag(stageCount: 40, ultraHd: false);
        ulong uhd40 = EncodeAndRunDag(stageCount: 40, ultraHd: true);
        DigestValidator.RequireNonZeroDigest("Metal.PassGraph.HD5", hd5);
        DigestValidator.RequireNonZeroDigest("Metal.PassGraph.HD40", hd40);
        DigestValidator.RequireNonZeroDigest("Metal.PassGraph.UHD40", uhd40);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _uhd?.Dispose();
        _hd?.Dispose();
        _encoder?.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(5, false)]
    [Arguments(40, false)]
    [Arguments(40, true)]
    public ulong EncodeAndRunDag(int stageCount, bool ultraHd) {
        PassEncoder encoder = Optional(_encoder).ToFin(Error.New("PassEncoder not initialized.")).ThrowIfFail();
        MetalTexturePair target = Optional(ultraHd ? _uhd : _hd).ToFin(Error.New("Metal texture pair not initialized.")).ThrowIfFail();
        PixelPass pass = stageCount > 5 ? s_graph40 : s_graph5;
        MetalFixtures.ExecuteAndWait(encoder, pass, target.Textures);
        return target.SampleOutputDigest();
    }

    // --- [GENERATORS]

    private static PixelPass BuildChain(int stages) {
        PixelPass current = new PixelPass.Frame();
        for (int index = 0; index < stages; index++) {
            float gain = 1.0f + (index % 5 * 0.015f);
            ColorTransform step = (index % 3) switch {
                0 => new ColorTransform.Affine(Matrix4x4.CreateScale(gain, 1.0f / gain, 1.01f)),
                1 => new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(gain, 1f, 0.99f), new(0.002f), Vector3.One, 1.02f),
                _ => new ColorTransform.NegativeDesaturation(),
            };
            current = new PixelPass.Point(current, step);
            if (index % 10 is 9)
                current = new PixelPass.Filtered(current, new ImageFilter.Gaussian(1.25d, WrapMode.Clamp));
        }
        return current;
    }
}
