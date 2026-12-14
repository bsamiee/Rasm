using System.Buffers.Binary;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;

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
public abstract partial class OutputDepth {
    public static readonly OutputDepth UInt8 = new Integer<byte>(Kept);
    public static readonly OutputDepth UInt10 = new Packed(10);
    public static readonly OutputDepth UInt12 = new Packed(12);
    public static readonly OutputDepth UInt14 = new Packed(14);
    public static readonly OutputDepth UInt16 = new Integer<ushort>(Reversed16);
    public static readonly OutputDepth Float16 = new Floating<Half>(Reversed16);
    public static readonly OutputDepth Float32 = new Floating<float>(Reversed32);

    internal int Bits { get; }
    public Option<Quantizer> Levels { get; }

    internal int SampleBytes => (Bits + 7) / 8;

    internal abstract void Encode(ReadOnlySpan<float> samples, Span<byte> destination);

    [UseDelegateFromConstructor]
    internal partial void ToBigEndian(Span<byte> words);

    private static string Named(string kind, int bits) => string.Create(CultureInfo.InvariantCulture, $"{kind}{bits}");

    private static void Kept(Span<byte> words) { }

    private static void Reversed16(Span<byte> words) => BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, ushort>(words), MemoryMarshal.Cast<byte, ushort>(words));

    private static void Reversed32(Span<byte> words) => BinaryPrimitives.ReverseEndianness(MemoryMarshal.Cast<byte, uint>(words), MemoryMarshal.Cast<byte, uint>(words));

    private sealed class Integer<T>(Action<Span<byte>> reversed) : OutputDepth(Named("uint", s_bits), s_bits, s_levels, reversed) where T : unmanaged, IBinaryInteger<T>, IUnsignedNumber<T> {
        private static readonly int s_bits = 8 * Unsafe.SizeOf<T>();
        private static readonly Quantizer s_levels = Quantizer.Validated(1 << s_bits).ThrowIfFail();

        internal override void Encode(ReadOnlySpan<float> samples, Span<byte> destination) {
            using SpanOwner<float> codes = SpanOwner<float>.Allocate(samples.Length);
            s_levels.Coded(samples, codes.Span);
            TensorPrimitives.ConvertSaturating(codes.Span, MemoryMarshal.Cast<byte, T>(destination));
        }
    }

    private sealed class Floating<T>(Action<Span<byte>> reversed) : OutputDepth(Named("float", 8 * Unsafe.SizeOf<T>()), 8 * Unsafe.SizeOf<T>(), None, reversed) where T : unmanaged, IFloatingPointIeee754<T> {
        internal override void Encode(ReadOnlySpan<float> samples, Span<byte> destination) => TensorPrimitives.ConvertSaturating(samples, MemoryMarshal.Cast<byte, T>(destination));
    }

    private sealed class Packed : OutputDepth {
        private readonly Quantizer _levels;

        public Packed(int bits) : this(bits, Quantizer.Validated(1 << bits).ThrowIfFail()) { }

        private Packed(int bits, Quantizer levels) : base(Named("uint", bits), bits, levels, Kept) => _levels = levels;

        internal override unsafe void Encode(ReadOnlySpan<float> samples, Span<byte> destination) {
            int groups = (samples.Length + 3) / 4;
            using SpanOwner<float> codes = SpanOwner<float>.Allocate(4 * groups);
            using SpanOwner<byte> packed = SpanOwner<byte>.Allocate((groups * Bits / 2) + sizeof(ulong));
            codes.Span[samples.Length..].Clear();
            _levels.Coded(samples, codes.Span);
            fixed (float* from = codes.Span)
            fixed (byte* into = packed.Span)
                ParallelHelper.For(0, groups, new Packing((Vector128<float>*)from, into, Bits), int.MaxValue);
            packed.Span[..(((samples.Length * Bits) + 7) / 8)].CopyTo(destination);
        }

        private readonly unsafe struct Packing(Vector128<float>* codes, byte* packed, int bits) : IAction {
            public void Invoke(int i) {
                Vector128<uint> group = Vector128.ConvertToUInt32(codes[i]);
                BinaryPrimitives.WriteUInt64BigEndian(
                    new Span<byte>(packed + (i * bits / 2), sizeof(ulong)),
                    (((((((ulong)group[0] << bits) | group[1]) << bits) | group[2]) << bits) | group[3]) << (64 - (4 * bits)));
            }
        }
    }
}
