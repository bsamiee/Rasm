using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "ReadBack")]
public class ReadBackBenchmarks {
    private PixelPass? _pass;
    private PixelExtent? _extent;
    private PixelFrame? _last;
    private ulong _expected;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    [GlobalSetup]
    public void PrepareGpu() {
        _extent = MetalFixtures.Extent(Size);
        Vector4[] pixels = ProceduralFixtures.CreateHdrPlate(ProceduralFixtures.Required(_extent).Width, ProceduralFixtures.Required(_extent).Height, seed: 241u);
        _pass = new PixelPass.Point(MetalFixtures.DataPass(pixels, ProceduralFixtures.Required(_extent)), new ColorTransform.PbrNeutral());
        _expected = Digest(ReadBackCachedRenderedFrame());
        DigestValidator.Require("Metal.ReadBack.Changed", _expected != DigestValidator.HashSpan<Vector4>(pixels));
    }

    [Benchmark]
    public PixelFrame ReadBackCachedRenderedFrame() {
        _last = PassEncoder.Rendered(ProceduralFixtures.Required(_pass), ProceduralFixtures.Required(_extent)).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return _last;
    }

    [GlobalCleanup]
    public void Cleanup() =>
        DigestValidator.RequireEqual("Metal.ReadBack.Repeat", _expected, Digest(ProceduralFixtures.Required(_last)));

    private static ulong Digest(PixelFrame frame) => MetalFixtures.FrameDigest(MemoryMarshal.Cast<float, Vector4>(frame.Block));
}

[BenchmarkCategory("Metal", "Bake")]
public class LutBakeBenchmarks {
    private static readonly ColorEncoding s_displayTarget = new(Gamut.DisplayP3, Transfer.Gamma.Srgb);
    private Func<PixelPass, PixelPass>? _chain;
    private ColorTransform? _last;
    private int _sequence;
    private ulong _previous;

    [Params(33, 65)]
    public int Edge { get; init; }

    [GlobalSetup]
    public void PrepareGpu() {
        SelectUncachedGrade();
        _previous = Digest(Bake3dLutOnGpu());
    }

    [IterationSetup]
    public void SelectUncachedGrade() {
        float gain = 1.06f + (0.0005f * ++_sequence);
        ColorTransform grade = ColorTransform.Of([
            new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(gain, 1.0f, 0.95f), new(0.01f), new(1.04f), 1.08f),
            new ColorTransform.PbrNeutral(),
        ]);
        _chain = lattice => new PixelPass.Point(lattice, grade);
    }

    [Benchmark]
    public ColorTransform Bake3dLutOnGpu() {
        _last = PassEncoder.Bake(LutSpace.Filmic, Edge, ProceduralFixtures.Required(_chain), Gamut.Acescg, s_displayTarget).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers(LutSpace.Filmic.Into.Steps.IsEmpty ? 1 : 3);
        return _last;
    }

    [GlobalCleanup]
    public void Cleanup() =>
        DigestValidator.Require("Metal.Bake.GradeChangesData", _previous != Digest(ProceduralFixtures.Required(_last)));

    private ulong Digest(ColorTransform transform) {
        ColorTransform.Cube cube = transform.Steps.OfType<ColorTransform.Cube>().Single();
        ReadOnlySpan<float> samples = cube.Lattice.Data;
        DigestValidator.Require("Metal.Bake.CubeNodes", samples.Length == 3 * Edge * Edge * Edge);
        DigestValidator.Require("Metal.Bake.NonUniform", samples[0] != samples[^1]);
        return DigestValidator.HashSpan<float>(samples);
    }
}
