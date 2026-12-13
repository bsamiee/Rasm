using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class AlphaBenchmarks {
    private Vector4[] _associated = [];
    private Vector4[] _pixels = [];
    private ulong _expected;

    [Params(1_080, 2_160)]
    public int Lines { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = FilesFixtures.Extent(Lines);
        _associated = ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed: 332u);
        _pixels = GC.AllocateUninitializedArray<Vector4>(_associated.Length);
        _expected = Digest();
    }

    [Benchmark]
    public Vector4[] Unassociated() {
        _associated.CopyTo(_pixels.AsSpan());
        ImageFile.Unassociated(_pixels);
        return _pixels;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Unassociated), _expected, Digest());

    private ulong Digest() => DigestValidator.RequireNonZeroDigest(nameof(Unassociated), DigestValidator.HashSpan<Vector4>(Unassociated()));
}
