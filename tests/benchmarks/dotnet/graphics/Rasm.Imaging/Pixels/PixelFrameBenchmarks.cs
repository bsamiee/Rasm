using System.Drawing;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Testing;

namespace Rasm.Imaging.Benchmarks.Pixels;

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Pixels", CpuCounterDiagnoser.ProcessCounters)]
public class PixelFrameBenchmarks {

    // --- [FRAME]

    private PixelFrame? _frame;

    [ParamsAllValues]
    public PictureSize Size { get; init; }

    [ParamsAllValues]
    public bool Cropped { get; init; }

    private (PixelExtent Extent, Point Origin, PixelExtent Size, Vector4[] Pixels, PixelFrame Frame) BuildFrame() {
        PixelExtent extent = Plates.Extent(Size);
        PixelExtent size = Cropped ? PixelExtent.Validated(extent.Width / 2, extent.Height / 2).ThrowIfFail() : extent;
        Point origin = new((extent.Width - size.Width) / 2, (extent.Height - size.Height) / 2);
        Vector4[] pixels = Plates.Hdr(size);
        PixelFrame frame = new(origin, size, extent, new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), PixelSamples.Fill(pixels));
        return (extent, origin, size, pixels, frame);
    }

    // --- [CANVAS]

    private Vector4[] _canvas = [];
    private ulong _canvasExpected;

    [GlobalSetup(Target = nameof(Copy))]
    public void PrepareCanvas() {
        (PixelExtent extent, Point origin, PixelExtent size, Vector4[] pixels, PixelFrame frame) = BuildFrame();
        _frame = frame;
        _canvas = new Vector4[extent.Width * extent.Height];
        _canvas.AsSpan().Fill(new Vector4(float.NaN));
        _ = Copy();
        DigestValidator.Require(nameof(Copy), _canvas.Index().All(entry => {
            (int y, int x) = int.DivRem(entry.Index, extent.Width);
            Vector4 pixel = frame.Window.Contains(x, y) ? pixels[(y - origin.Y) * size.Width + x - origin.X] : Vector4.Zero;
            return entry.Item == new Vector4(pixel.AsVector3() * pixel.W, pixel.W);
        }));
        _canvasExpected = Plates.Digest(nameof(Copy), _canvas);
    }

    [Benchmark]
    public Vector4[] Copy() {
        DigestValidator.Required(_frame).CopyTo(_canvas, AlphaConvention.Associated);
        return _canvas;
    }

    [GlobalCleanup(Target = nameof(Copy))]
    public void VerifyCanvas() => DigestValidator.RequireEqual(nameof(Copy), _canvasExpected, DigestValidator.HashSpan<Vector4>(_canvas));

    // --- [SAMPLES]

    private float[] _samples = [];
    private ulong _samplesExpected;

    [GlobalSetup(Target = nameof(Flatten))]
    public void PrepareSamples() {
        (PixelExtent extent, Point origin, PixelExtent size, Vector4[] pixels, PixelFrame frame) = BuildFrame();
        _frame = frame;
        _samples = new float[3 * extent.Width * extent.Height];
        _samples.AsSpan().Fill(float.NaN);
        _ = Flatten();
        (Func<float, float> light, Func<float, float> signal) = ColorEncoding.Srgb.Transfer.Response
            .IfNone(static () => throw new InvalidOperationException("sRGB transfer response is unavailable."));
        DigestValidator.Require(nameof(Flatten), !_samples.AsSpan().ContainsAnyExceptInRange(float.MinValue, float.MaxValue)
            && _samples.AsSpan().ContainsAnyExcept(_samples[0])
            && Enumerable.Range(0, extent.Width * extent.Height).All(index => {
                (int y, int x) = int.DivRem(index, extent.Width);
                Vector4 source = frame.Window.Contains(x, y) ? pixels[(y - origin.Y) * size.Width + x - origin.X] : Vector4.Zero;
                Vector3 expected = source.W is 0f or 1f
                    ? source.AsVector3() * source.W
                    : new(signal(light(source.X) * source.W), signal(light(source.Y) * source.W), signal(light(source.Z) * source.W));
                int offset = 3 * index;
                return _samples[offset] == expected.X && _samples[offset + 1] == expected.Y && _samples[offset + 2] == expected.Z;
            }));
        _samplesExpected = DigestValidator.RequireNonZeroDigest(nameof(Flatten), DigestValidator.HashSpan<float>(_samples));
    }

    [Benchmark]
    public float[] Flatten() {
        PixelFrame frame = DigestValidator.Required(_frame);
        int rowWidth = 3 * frame.Extent.Width;
        _ = Parallel.For(0, frame.Extent.Height, y => frame.Samples(y, _samples.AsSpan(y * rowWidth, rowWidth)));
        return _samples;
    }

    [GlobalCleanup(Target = nameof(Flatten))]
    public void VerifySamples() => DigestValidator.RequireEqual(nameof(Flatten), _samplesExpected, DigestValidator.HashSpan<float>(_samples));
}
