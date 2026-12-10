using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "OpticalFilter")]
public class OpticalFilterBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly PixelPass s_gaussianEasy = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(3d, WrapMode.Clamp));
    private static readonly PixelPass s_gaussianHard = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Gaussian(24d, WrapMode.Clamp));
    private static readonly PixelPass s_bloomEasy = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Bloom(3));
    private static readonly PixelPass s_bloomHard = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.Bloom(7));
    private static readonly PixelPass s_kuwaharaEasy = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.KuwaharaSectors(4d, 0.5d, 8f, 0.35f));
    private static readonly PixelPass s_kuwaharaHard = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.KuwaharaSectors(12d, 0.5d, 8f, 0.35f));
    private static readonly PixelPass s_localTone = new PixelPass.Filtered(new PixelPass.Frame(), new ImageFilter.LocalTone(0.35f, 0.25f, 0.4f, 64d, 2.5d, Gamut.Acescg));

    private IMTLDevice? _device;
    private PassEncoder? _encoder;
    private MetalTexturePair? _hd;
    private MetalTexturePair? _uhd;

    [GlobalSetup]
    public void PrepareGpu() {
        _device = MetalFixtures.RequireDevice();
        _encoder = PassEncoder.For(_device).Run();
        _hd = new MetalTexturePair(_device, MetalFixtures.FullHd, ProceduralFixtures.CreateHdrPlate(MetalFixtures.FullHd.Width, MetalFixtures.FullHd.Height, seed: 221u));
        _uhd = new MetalTexturePair(_device, MetalFixtures.UltraHd, ProceduralFixtures.CreateHdrPlate(MetalFixtures.UltraHd.Width, MetalFixtures.UltraHd.Height, seed: 222u));

        DigestValidator.RequireNonZeroDigest("Metal.Gaussian.Easy", GaussianFilter(hardRadius: false, ultraHd: false));
        DigestValidator.RequireNonZeroDigest("Metal.Gaussian.Hard", GaussianFilter(hardRadius: true, ultraHd: false));
        DigestValidator.RequireNonZeroDigest("Metal.Bloom.Easy", BloomFilter(hardLevels: false, ultraHd: false));
        DigestValidator.RequireNonZeroDigest("Metal.Kuwahara.Easy", KuwaharaFilter(hardRadius: false));
        DigestValidator.RequireNonZeroDigest("Metal.LocalTone.HD", LocalToneFilter(ultraHd: false));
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
    [Arguments(false, false)]
    [Arguments(true, false)]
    [Arguments(true, true)]
    public ulong GaussianFilter(bool hardRadius, bool ultraHd) =>
        RunFilter(hardRadius ? s_gaussianHard : s_gaussianEasy, ultraHd);

    [Benchmark]
    [Arguments(false, false)]
    [Arguments(true, false)]
    [Arguments(true, true)]
    public ulong BloomFilter(bool hardLevels, bool ultraHd) =>
        RunFilter(hardLevels ? s_bloomHard : s_bloomEasy, ultraHd);

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public ulong KuwaharaFilter(bool hardRadius) =>
        RunFilter(hardRadius ? s_kuwaharaHard : s_kuwaharaEasy, ultraHd: false);

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public ulong LocalToneFilter(bool ultraHd) =>
        RunFilter(s_localTone, ultraHd);

    private ulong RunFilter(PixelPass pass, bool ultraHd) {
        PassEncoder encoder = Optional(_encoder).ToFin(Error.New("PassEncoder not initialized.")).ThrowIfFail();
        MetalTexturePair target = Optional(ultraHd ? _uhd : _hd).ToFin(Error.New("Texture pair not initialized.")).ThrowIfFail();
        MetalFixtures.ExecuteAndWait(encoder, pass, target.Textures);
        return target.SampleOutputDigest();
    }
}
