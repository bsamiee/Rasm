using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelSamples {
    public static int Channels => Unsafe.SizeOf<Vector4>() / sizeof(float);

    public static Vector4[] Create(int width, int height, Vector4 value) => [.. Enumerable.Repeat(value, width * height)];

    public static Vector4[] Create(int width, int height, Func<(int X, int Y, int Index), Vector4> sample)
        => [.. Enumerable.Range(0, width * height).Select(index => sample((index % width, index / width, index)))];

    public static Action<Span<float>> Fill(int width, int height, Vector4 value) {
        ArgumentOutOfRangeException.ThrowIfNegative(width);
        ArgumentOutOfRangeException.ThrowIfNegative(height);
        int count = width * height;
        return block => Pixels(block, count).Fill(value);
    }

    public static Action<Span<float>> Fill(int width, int height, Func<(int X, int Y, int Index), Vector4> sample) => Fill(Create(width, height, sample));

    public static Action<Span<float>> Fill(ReadOnlyMemory<Vector4> pixels) => block => pixels.Span.CopyTo(Pixels(block, pixels.Length));

    private static Span<Vector4> Pixels(Span<float> block, int count) {
        ArgumentOutOfRangeException.ThrowIfNotEqual(block.Length, count * Channels, nameof(block));
        return MemoryMarshal.Cast<float, Vector4>(block);
    }
}
