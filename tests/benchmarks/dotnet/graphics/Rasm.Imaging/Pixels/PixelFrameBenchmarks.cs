using System.Drawing;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Imaging.Benchmarks.Pixels;

[BenchmarkCategory("Pixels", CpuCounterDiagnoser.ProcessCounters)]
public class PixelFrameBenchmarks {
    private PixelFrame? _frame;
    private Vector4[] _canvas = [];
    private ulong _expected;

    [Params(1, 2)]
    public int Scale { get; init; }

    [ParamsAllValues]
    public bool Cropped { get; init; }

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = PixelExtent.Validated(PixelExtent.Reference.Width * Scale, PixelExtent.Reference.Height * Scale).ThrowIfFail();
        PixelExtent size = Cropped ? PixelExtent.Validated(extent.Width / 2, extent.Height / 2).ThrowIfFail() : extent;
        Point origin = new((extent.Width - size.Width) / 2, (extent.Height - size.Height) / 2);
        Vector4[] pixels = PlateFixtures.CreateHdrPlate(size.Width, size.Height);
        _frame = new PixelFrame(origin, size, extent, new PixelContent.Colors(AlphaConvention.Straight), PixelSamples.Fill(pixels));
        _canvas = new Vector4[extent.Width * extent.Height];
        _canvas.AsSpan().Fill(new Vector4(float.NaN));
        CopyTo();
        DigestValidator.Require(nameof(CopyTo), _canvas.Index().All(entry => {
            (int y, int x) = int.DivRem(entry.Index, extent.Width);
            Vector4 pixel = _frame.Window.Contains(x, y) ? pixels[(y - origin.Y) * size.Width + x - origin.X] : Vector4.Zero;
            return entry.Item == new Vector4(pixel.AsVector3() * pixel.W, pixel.W);
        }));
        _expected = PlateFixtures.HashPixels(nameof(CopyTo), _canvas);
    }

    [Benchmark]
    public Vector4[] CopyTo() {
        DigestValidator.Required(_frame).CopyTo(_canvas, AlphaConvention.Associated);
        return _canvas;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(CopyTo), _expected, DigestValidator.HashSpan<Vector4>(_canvas));
}
