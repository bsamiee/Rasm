using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "ReadBackAndBake")]
public class ReadBackAndBakeBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly ColorEncoding s_displayTarget = new(Gamut.DisplayP3, Transfer.Gamma.Srgb);

    private IMTLDevice? _device;
    private PassEncoder? _encoder;
    private PixelPass? _hdPass;
    private PixelPass? _uhdPass;

    [GlobalSetup]
    public void PrepareGpu() {
        _device = MetalFixtures.RequireDevice();
        _encoder = PassEncoder.For(_device).Run();
        _hdPass = new PixelPass.Point(
            MetalFixtures.DataPass(ProceduralFixtures.CreateHdrPlate(MetalFixtures.FullHd.Width, MetalFixtures.FullHd.Height, seed: 241u), MetalFixtures.FullHd),
            new ColorTransform.PbrNeutral());
        _uhdPass = new PixelPass.Point(
            MetalFixtures.DataPass(ProceduralFixtures.CreateHdrPlate(MetalFixtures.UltraHd.Width, MetalFixtures.UltraHd.Height, seed: 242u), MetalFixtures.UltraHd),
            new ColorTransform.PbrNeutral());

        DigestValidator.RequireNonZeroDigest("Metal.ReadBack.HD", ReadBackRenderedFrame(ultraHd: false));
        DigestValidator.Require("Metal.Bake.Lut33Vs65", Bake3dLutOnGpu(edge: 65) > Bake3dLutOnGpu(edge: 33));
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
    [Arguments(false)]
    [Arguments(true)]
    public ulong ReadBackRenderedFrame(bool ultraHd) {
        PixelExtent extent = ultraHd ? MetalFixtures.UltraHd : MetalFixtures.FullHd;
        PixelPass pass = Optional(ultraHd ? _uhdPass : _hdPass).ToFin(Error.New("Readback pass not initialized.")).ThrowIfFail();
        PixelFrame rendered = PassEncoder.Rendered(pass, extent).Run();
        ReadOnlySpan<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block);
        return DigestValidator.HashVectors(pixels[..int.Min(2_048, pixels.Length)]);
    }

    [Benchmark]
    [Arguments(33)]
    [Arguments(65)]
    public int Bake3dLutOnGpu(int edge) {
        ColorTransform baked = PassEncoder.Bake(
            LutSpace.Filmic,
            edge,
            static lattice => new PixelPass.Point(lattice, ColorTransform.Of([
                new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.06f, 1.0f, 0.95f), new(0.01f), new(1.04f), 1.08f),
                new ColorTransform.PbrNeutral(),
            ])),
            Gamut.Acescg,
            s_displayTarget).Run();
        return baked.Steps.Choose(static step => step is ColorTransform.Cube cube ? Some(cube.Lattice.Data.Length) : None).Fold(0, static (sum, len) => sum + len);
    }
}
