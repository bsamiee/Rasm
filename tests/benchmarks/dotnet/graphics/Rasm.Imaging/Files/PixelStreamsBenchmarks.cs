using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class PixelStreamsBenchmarks {
    private const int LongSide = 480;

    private PixelStream? _reduced;
    private ulong _expected;

    [ParamsAllValues]
    public PictureSize Size { get; init; }

    [ParamsAllValues]
    public bool Averaged { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelFrame full = Plates.Hdr(Plates.Extent(Size), new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(Gamut.StandardRgb)));
        PixelExtent size = full.Extent.Fitted(PixelExtent.Validated(LongSide, LongSide).ThrowIfFail());
        _reduced = ((PixelStream)full).Reduced(size, Averaged).ThrowIfFail();
        PixelFrame read = Reduced();
        DigestValidator.RequireEqual(nameof(Reduced), size, read.Extent);
        DigestValidator.Require(nameof(Averaged), !Averaged || Vector4.Distance(full.Mean, read.Mean) <= 1e-3f * full.Mean.Length());
        _expected = DigestValidator.HashSpan(read.Block);
    }

    [Benchmark]
    public PixelFrame Reduced() {
        PixelStream stream = DigestValidator.Required(_reduced);
        return stream.Read(stream.Window).Run();
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Reduced), _expected, DigestValidator.HashSpan(Reduced().Block));
}
