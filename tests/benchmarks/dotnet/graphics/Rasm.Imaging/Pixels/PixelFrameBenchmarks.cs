using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Benchmarks.Files;
using Rasm.Imaging.Pixels;
using static System.Drawing.Color;

namespace Rasm.Imaging.Benchmarks.Pixels;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Pixels")]
public class PixelFrameBenchmarks {
    private PixelExtent? _extent;
    private GCHandle _source;
    private ulong _digest;

    [ParamsSource(nameof(Layouts))]
    public PixelLayout Layout { get; init; } = PixelLayout.RgbaVector;

    public static Seq<PixelLayout> Layouts => [PixelLayout.Bgra32, PixelLayout.RgbaVector];

    [Params(180, 1_080, 2_160)]
    public int Lines { get; init; }

    [Params(0, 16)]
    public int Padding { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _extent = FilesFixtures.Extent(Lines);
        int stride = _extent.Width + Padding;
        Vector4[] source = ProceduralFixtures.CreateHdrPlate(stride, Lines, 411u);
        _source = GCHandle.Alloc(Layout == PixelLayout.RgbaVector ? source : source.Select(Packed).ToArray(), GCHandleType.Pinned);
        try {
            PixelFrame frame = From();
            _digest = DigestValidator.RequireNonZeroDigest(nameof(From), DigestValidator.HashSpan(frame.Block));
            DigestValidator.Require(nameof(Layout), Range(0, Lines).All(row => {
                Vector4 pixel = source[row * stride + _extent.Width - 1];
                Vector4 actual = MemoryMarshal.Cast<float, Vector4>(frame.Block)[(row + 1) * _extent.Width - 1];
                return Layout == PixelLayout.RgbaVector ? pixel == actual : Packed(pixel) == Packed(actual);
            }));
        } catch {
            _source.Free();
            throw;
        }
    }

    [Benchmark]
    public PixelFrame From() {
        PixelExtent extent = ProceduralFixtures.Required(_extent);
        return PixelFrame.From(_source.AddrOfPinnedObject(), (extent.Width + Padding) * Layout.Bytes, default, extent, extent, Layout, new PixelContent.Values());
    }

    private static int Packed(Vector4 pixel) {
        Vector4 channels = Vector4.Round(Vector4.Clamp(pixel, Vector4.Zero, Vector4.One) * byte.MaxValue);
        return FromArgb((int)channels.W, (int)channels.X, (int)channels.Y, (int)channels.Z).ToArgb();
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(From), _digest, DigestValidator.HashSpan(From().Block));
        } finally {
            _source.Free();
        }
    }
}
