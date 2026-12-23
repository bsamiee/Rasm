using System.Buffers;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelSamples {
    public static int Channels => Unsafe.SizeOf<Vector4>() / sizeof(float);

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

    public static Action<Span<float>> Fill(int width, int height, Vector4 value)
        => Fill(SampleCount(width, height), value, static (pixels, color) => pixels.Fill(color));

    public static Action<Span<float>> Fill(int width, int height, Func<(int X, int Y, int Index), Vector4> sample) {
        ArgumentNullException.ThrowIfNull(sample);
        return Fill(SampleCount(width, height), (width, sample), static (pixels, source) => Write(pixels, source.width, source.sample));
    }

    public static Action<Span<float>> Fill(ReadOnlyMemory<Vector4> pixels)
        => Fill(pixels.Length, pixels, static (destination, source) => source.Span.CopyTo(destination));

    private static Action<Span<float>> Fill<T>(int count, T source, SpanAction<Vector4, T> write) {
        int channels = checked(count * Channels);
        return block => {
            ArgumentOutOfRangeException.ThrowIfNotEqual(block.Length, channels, nameof(block));
            write(MemoryMarshal.Cast<float, Vector4>(block), source);
        };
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
