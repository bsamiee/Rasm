using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "Denoiser")]
public class DenoiserBenchmarks : IDisposable {

    // --- [FIXTURES]

    private IMTLDevice? _device;
    private PassEncoder? _encoder;
    private PixelPass? _hdFast;
    private PixelPass? _hdHigh;
    private PixelPass? _uhdFast;

    [GlobalSetup]
    public void PrepareAovs() {
        _device = MetalFixtures.RequireDevice();
        _encoder = PassEncoder.For(_device).Run();

        NoisyAovBuffers hdAovs = ProceduralFixtures.CreateNoisyAovSet(MetalFixtures.FullHd.Width, MetalFixtures.FullHd.Height, seed: 231u);
        PixelPass.Data hdColor = MetalFixtures.DataPass(hdAovs.Color.AsSpan(), MetalFixtures.FullHd);
        DenoiseGuides hdGuides = new(MetalFixtures.DataPass(hdAovs.Albedo.AsSpan(), MetalFixtures.FullHd), Some<PixelPass>(MetalFixtures.DataPass(hdAovs.Normal.AsSpan(), MetalFixtures.FullHd)), Clean: true);
        _hdFast = new PixelPass.Denoised(hdColor, new DenoiseFilter.Beauty(Some(hdGuides)), DenoiseQuality.Fast);
        _hdHigh = new PixelPass.Denoised(hdColor, new DenoiseFilter.Beauty(Some(hdGuides)), DenoiseQuality.High);

        NoisyAovBuffers uhdAovs = ProceduralFixtures.CreateNoisyAovSet(MetalFixtures.UltraHd.Width, MetalFixtures.UltraHd.Height, seed: 232u);
        PixelPass.Data uhdColor = MetalFixtures.DataPass(uhdAovs.Color.AsSpan(), MetalFixtures.UltraHd);
        DenoiseGuides uhdGuides = new(MetalFixtures.DataPass(uhdAovs.Albedo.AsSpan(), MetalFixtures.UltraHd), Some<PixelPass>(MetalFixtures.DataPass(uhdAovs.Normal.AsSpan(), MetalFixtures.UltraHd)), Clean: true);
        _uhdFast = new PixelPass.Denoised(uhdColor, new DenoiseFilter.Beauty(Some(uhdGuides)), DenoiseQuality.Fast);

        ulong hdFastDigest = DenoiseGuidedHdr(highQuality: false, ultraHd: false);
        DigestValidator.RequireNonZeroDigest("Metal.Denoiser.HdFast", hdFastDigest);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            _encoder?.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(false, false)]
    [Arguments(true, false)]
    [Arguments(false, true)]
    public ulong DenoiseGuidedHdr(bool highQuality, bool ultraHd) {
        PixelExtent extent = ultraHd ? MetalFixtures.UltraHd : MetalFixtures.FullHd;
        PixelPass pass = Optional(ultraHd ? _uhdFast : highQuality ? _hdHigh : _hdFast).ToFin(Error.New("Denoiser pass not initialized.")).ThrowIfFail();
        PixelFrame denoised = PassEncoder.Rendered(pass, extent).Run();
        ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(denoised.Block);
        DigestValidator.Require("Metal.Denoiser.HdrRetained", pixels[0].X > 0.5f && pixels[^1].X > 1.0f);
        return DigestValidator.HashVectors(pixels[..int.Min(1_024, pixels.Length)]);
    }
}
