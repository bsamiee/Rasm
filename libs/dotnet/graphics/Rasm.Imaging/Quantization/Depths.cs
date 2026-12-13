using System.Buffers.Binary;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Imaging.Quantization;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Quantizer {
    private Quantizer(int levels) => MaxCode = levels - 1;

    public float MaxCode { get; }

    public static Fin<Quantizer> Validated(int levels) => Fault.Unless(levels >= 2, ImagingReason.Range, levels).Map(_ => new Quantizer(levels));

    internal void Coded(ReadOnlySpan<float> values, Span<float> codes) {
        TensorPrimitives.Clamp(values, 0f, 1f, codes);
        TensorPrimitives.Multiply(codes, MaxCode, codes);
        TensorPrimitives.Round(codes, MidpointRounding.AwayFromZero, codes);
    }
}

[SmartEnum<string>]
public sealed partial class OutputDepth {
    public static readonly OutputDepth UInt8 = Integer<byte>(8);
    public static readonly OutputDepth UInt10 = Integer<ushort>(10);
    public static readonly OutputDepth UInt12 = Integer<ushort>(12);
    public static readonly OutputDepth UInt14 = Integer<ushort>(14);
    public static readonly OutputDepth UInt16 = Integer<ushort>(16);
    public static readonly OutputDepth Float16 = Floating<Half>();
    public static readonly OutputDepth Float32 = Floating<float>();

    internal int Bits { get; }

    public Option<Quantizer> Levels { get; }

    internal int SampleBytes => (Bits + 7) / 8;

    [UseDelegateFromConstructor]
    internal partial void Encode(ReadOnlySpan<float> samples, Span<byte> destination);

    internal void ToBigEndian(Span<byte> words) {
        if (Bits is 16)
            BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(words), MemoryMarshal.Cast<byte, ushort>(words));
        else if (Bits is 32)
            BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, uint>(words), MemoryMarshal.Cast<byte, uint>(words));
    }

    private static OutputDepth Integer<T>(int bits) where T : unmanaged, IBinaryInteger<T>, IUnsignedNumber<T> {
        Quantizer levels = Quantizer.Validated(1 << bits).ThrowIfFail();
        Action<ReadOnlySpan<float>, Span<byte>> store = bits == 8 * Unsafe.SizeOf<T>()
            ? static (codes, destination) => TensorPrimitives.ConvertSaturating(codes, MemoryMarshal.Cast<byte, T>(destination))
            : (codes, destination) => Packed(codes, destination, bits);
        return new(string.Create(CultureInfo.InvariantCulture, $"uint{bits}"), bits, levels, (samples, destination) => {
            using SpanOwner<float> codes = SpanOwner<float>.Allocate(samples.Length);
            levels.Coded(samples, codes.Span);
            store(codes.Span, destination);
        });
    }

    private static OutputDepth Floating<T>() where T : unmanaged, IFloatingPointIeee754<T>
        => new(string.Create(CultureInfo.InvariantCulture, $"float{8 * Unsafe.SizeOf<T>()}"), 8 * Unsafe.SizeOf<T>(), None,
            static (samples, destination) => TensorPrimitives.ConvertSaturating(samples, MemoryMarshal.Cast<byte, T>(destination)));

    private static void Packed(ReadOnlySpan<float> codes, Span<byte> destination, int bits) {
        (ulong held, int filled, int at) = (0UL, 0, 0);
        foreach (float code in codes)
        {
            (ulong word, int pending) = ((held << bits) | ulong.CreateSaturating(code), filled + bits);
            BinaryPrimitives.WriteUInt16BigEndian(destination[at..], (ushort)(((word << 16) >> pending) & ushort.MaxValue));
            (held, filled, at) = (word, pending & 7, at + (pending >> 3));
        }

        destination.Slice(at, (filled + 7) >> 3).Fill((byte)((held << (8 - filled)) & byte.MaxValue));
    }
}
