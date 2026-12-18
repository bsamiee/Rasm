using System.Drawing;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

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

    [ParamsAllValues]
    public bool Associated { get; init; }

    private (PixelExtent Extent, Point Origin, PixelExtent Size, PixelFrame Frame) BuildFrame() {
        PixelExtent extent = Plates.Extent(Size);
        PixelExtent size = Cropped ? PixelExtent.Validated(extent.Width / 2, extent.Height / 2).ThrowIfFail() : extent;
        Point origin = new((extent.Width - size.Width) / 3, (extent.Height - size.Height) * 2 / 3);
        PixelContent.Colors content = new(Associated ? AlphaConvention.Associated : AlphaConvention.Straight, ColorEncoding.Srgb);
        PixelFrame frame = Plates.Hdr(size, content, origin: origin, extent: extent);
        DigestValidator.RequireEqual(nameof(BuildFrame), (origin, size, extent), (frame.Origin, frame.Size, frame.Extent));
        return (extent, origin, size, frame);
    }

    private static Vector4 SourceAt(PixelFrame frame, Point origin, PixelExtent size, int x, int y)
        => (uint)(x - origin.X) < (uint)size.Width && (uint)(y - origin.Y) < (uint)size.Height
            ? frame.View.Span[y - origin.Y, x - origin.X]
            : Vector4.Zero;

    // --- [CANVAS]

    private Vector4[] _canvas = [];
    private ulong _canvasExpected;

    [GlobalSetup(Target = nameof(Copy))]
    public void PrepareCanvas() {
        (PixelExtent extent, Point origin, PixelExtent size, PixelFrame frame) = BuildFrame();
        _frame = frame;
        _canvas = new Vector4[extent.Width * extent.Height];
        _canvas.AsSpan().Fill(new Vector4(float.NaN));
        _ = Copy();
        DigestValidator.Require(nameof(Copy), _canvas.Index().All(entry => {
            (int y, int x) = int.DivRem(entry.Index, extent.Width);
            Vector4 pixel = SourceAt(frame, origin, size, x, y);
            return entry.Item == (Associated ? pixel : new Vector4(pixel.AsVector3() * pixel.W, pixel.W));
        }));
        _canvasExpected = Plates.Digest(nameof(Copy), _canvas);
    }

    [Benchmark]
    public Vector4[] Copy() {
        DigestValidator.Required(_frame).CopyTo(_canvas, AlphaConvention.Associated);
        return _canvas;
    }

    [GlobalCleanup(Target = nameof(Copy))]
    public void VerifyCanvas() => DigestValidator.RequireEqual(nameof(Copy), _canvasExpected, DigestValidator.HashSpan(_canvas));

    // --- [SAMPLES]

    private float[] _samples = [];
    private ulong _samplesExpected;

    [GlobalSetup(Target = nameof(Samples))]
    public void PrepareSamples() {
        (PixelExtent extent, Point origin, PixelExtent size, PixelFrame frame) = BuildFrame();
        _frame = frame;
        _samples = new float[3 * extent.Width * extent.Height];
        _samples.AsSpan().Fill(float.NaN);
        _ = Samples();
        (Func<float, float> light, Func<float, float> signal) = ColorEncoding.Srgb.Transfer.Response
            .IfNone(static () => throw new InvalidOperationException("sRGB transfer response is unavailable."));
        DigestValidator.Require(nameof(Samples), !_samples.AsSpan().ContainsAnyExceptInRange(float.MinValue, float.MaxValue)
            && _samples.AsSpan().ContainsAnyExcept(_samples[0])
            && Enumerable.Range(0, extent.Width * extent.Height).All(index => {
                (int y, int x) = int.DivRem(index, extent.Width);
                Vector4 source = SourceAt(frame, origin, size, x, y);
                Vector3 rgb = Associated && source.W is > 0f and < 1f ? source.AsVector3() / source.W : source.AsVector3();
                Vector3 expected = source.W is 0f or 1f
                    ? rgb * source.W
                    : new(signal(light(rgb.X) * source.W), signal(light(rgb.Y) * source.W), signal(light(rgb.Z) * source.W));
                int offset = 3 * index;
                return _samples[offset] == expected.X && _samples[offset + 1] == expected.Y && _samples[offset + 2] == expected.Z;
            }));
        _samplesExpected = DigestValidator.RequireNonZeroDigest(nameof(Samples), DigestValidator.HashSpan(_samples));
    }

    [Benchmark]
    public float[] Samples() {
        PixelFrame frame = DigestValidator.Required(_frame);
        int rowWidth = 3 * frame.Extent.Width;
        _ = Range(0, frame.Extent.Height).Iter(y => frame.Samples(y, _samples.AsSpan(y * rowWidth, rowWidth)));
        return _samples;
    }

    [GlobalCleanup(Target = nameof(Samples))]
    public void VerifySamples() => DigestValidator.RequireEqual(nameof(Samples), _samplesExpected, DigestValidator.HashSpan(_samples));
}
