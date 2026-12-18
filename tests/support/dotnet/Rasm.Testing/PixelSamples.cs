using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Rasm.Testing;

public static class PixelSamples {
    public static Vector4[] Create(int width, int height, Vector4 value) {
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(SampleCount(width, height));
        pixels.AsSpan().Fill(value);
        return pixels;
    }

    public static Vector4[] Create(int width, int height, Func<(int X, int Y, int Index), Vector4> sample) {
        ArgumentNullException.ThrowIfNull(sample);
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(SampleCount(width, height));
        Write(pixels, width, sample);
        return pixels;
    }

    public static Action<Span<float>> Fill(int width, int height, Vector4 value) {
        int channels = ChannelCount(SampleCount(width, height));
        return block => Destination(block, channels).Fill(value);
    }

    public static Action<Span<float>> Fill(int width, int height, Func<(int X, int Y, int Index), Vector4> sample) {
        ArgumentNullException.ThrowIfNull(sample);
        int channels = ChannelCount(SampleCount(width, height));
        return block => Write(Destination(block, channels), width, sample);
    }

    public static Action<Span<float>> Fill(ReadOnlyMemory<Vector4> pixels) {
        int channels = ChannelCount(pixels.Length);
        return block => {
            Span<Vector4> destination = Destination(block, channels);
            pixels.Span.CopyTo(destination);
        };
    }

    private static int ChannelCount(int pixels) => checked(pixels * (Unsafe.SizeOf<Vector4>() / sizeof(float)));

    private static Span<Vector4> Destination(Span<float> block, int channels) {
        ArgumentOutOfRangeException.ThrowIfNotEqual(block.Length, channels, nameof(block));
        return MemoryMarshal.Cast<float, Vector4>(block);
    }

    private static int SampleCount(int width, int height) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        return checked(width * height);
    }

    private static void Write(Span<Vector4> pixels, int width, Func<(int X, int Y, int Index), Vector4> sample) {
        for (int start = 0, y = 0; start < pixels.Length; start += width, y++) {
            Span<Vector4> row = pixels.Slice(start, width);
            for (int x = 0; x < row.Length; x++)
                row[x] = sample((x, y, start + x));
        }
    }
}
