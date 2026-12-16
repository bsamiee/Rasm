using System.Numerics;
using System.Runtime.InteropServices;

namespace Rasm.Testing;

public static class PixelSamples {
    public static Vector4[] Create(int width, int height, Func<(int X, int Y, int Index), Vector4> sample) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        return [.. Enumerable.Range(0, checked(width * height)).Select(index => sample((index % width, index / width, index)))];
    }

    public static Action<Span<float>> Fill(ReadOnlyMemory<Vector4> pixels)
        => block => {
            ReadOnlySpan<float> channels = MemoryMarshal.Cast<Vector4, float>(pixels.Span);
            ArgumentOutOfRangeException.ThrowIfNotEqual(block.Length, channels.Length, nameof(block));
            channels.CopyTo(block);
        };
}
