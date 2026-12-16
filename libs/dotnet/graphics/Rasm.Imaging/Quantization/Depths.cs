using System.Buffers.Binary;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;

namespace Rasm.Imaging.Quantization;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Quantizer {
    private Quantizer(int levels) => MaxCode = levels - 1;

    public float MaxCode { get; }

    [MethodShape]
    public static Fin<Quantizer> Validated(int levels) => Fault.Unless(levels >= 2, ImagingReason.Range, levels).Map(_ => new Quantizer(levels));

    internal void Coded(ReadOnlySpan<float> values, Span<float> codes) {
        codes = codes[..values.Length];
        TensorPrimitives.Clamp(values, 0f, 1f, codes);
        TensorPrimitives.Multiply(codes, MaxCode, codes);
        TensorPrimitives.Round(codes, MidpointRounding.AwayFromZero, codes);
    }
}

[SmartEnum<string>]
public abstract partial class OutputDepth {
    public static readonly OutputDepth UInt8 = new Integer<byte>();
    public static readonly OutputDepth UInt10 = new Packed(10);
    public static readonly OutputDepth UInt12 = new Packed(12);
    public static readonly OutputDepth UInt14 = new Packed(14);
    public static readonly OutputDepth UInt16 = new Integer<ushort>();
    public static readonly OutputDepth Float16 = new Floating<Half>();
    public static readonly OutputDepth Float32 = new Floating<float>();

    public int Bits { get; }
    public Option<Quantizer> Levels { get; }
    internal Predictor Predictor { get; }

    internal int SampleBytes => (Bits + 7) / 8;

    internal abstract void Encode(ReadOnlySpan<float> samples, Span<byte> destination);

    internal abstract Memory<byte> Predicted(Memory<byte> row, int channels, Memory<byte> scratch);

    internal void ToBigEndian(Span<byte> words) => Reversed(BitConverter.IsLittleEndian ? words : []);

    internal void ToLittleEndian(Span<byte> words) => Reversed(BitConverter.IsLittleEndian ? [] : words);

    private void Reversed(Span<byte> words) {
        Span<ushort> shorts = MemoryMarshal.Cast<byte, ushort>(Bits is 16 ? words : []);
        Span<uint> longs = MemoryMarshal.Cast<byte, uint>(Bits is 32 ? words : []);
        BinaryPrimitives.ReverseEndianness(shorts, shorts);
        BinaryPrimitives.ReverseEndianness(longs, longs);
    }

    private static string Named(string kind, int bits) => string.Create(CultureInfo.InvariantCulture, $"{kind}{bits}");

    private static Memory<byte> Differences<T>(Memory<byte> row, int channels, Memory<byte> destination) where T : unmanaged, INumberBase<T> {
        ReadOnlySpan<T> samples = MemoryMarshal.Cast<byte, T>(row.Span);
        Span<T> differences = MemoryMarshal.Cast<byte, T>(destination.Span);
        samples[..channels].CopyTo(differences);
        TensorPrimitives.Subtract(samples[channels..], samples[..^channels], differences[channels..]);
        return destination;
    }

    private sealed class Integer<T>() : OutputDepth(Named("uint", s_bits), s_bits, s_levels, Predictor.HORIZONTAL) where T : unmanaged, IBinaryInteger<T>, IUnsignedNumber<T> {
        private static readonly int s_bits = 8 * Unsafe.SizeOf<T>();
        private static readonly Quantizer s_levels = Quantizer.Validated(1 << s_bits).ThrowIfFail();

        internal override void Encode(ReadOnlySpan<float> samples, Span<byte> destination) {
            using SpanOwner<float> codes = SpanOwner<float>.Allocate(samples.Length);
            s_levels.Coded(samples, codes.Span);
            TensorPrimitives.ConvertSaturating(codes.Span, MemoryMarshal.Cast<byte, T>(destination));
        }

        internal override Memory<byte> Predicted(Memory<byte> row, int channels, Memory<byte> scratch) => Differences<T>(row, channels, scratch);
    }

    private sealed class Floating<T>() : OutputDepth(Named("float", s_bits), s_bits, None, Predictor.FLOATINGPOINT) where T : unmanaged, IFloatingPointIeee754<T> {
        private static readonly int s_bits = 8 * Unsafe.SizeOf<T>();

        internal override void Encode(ReadOnlySpan<float> samples, Span<byte> destination) => TensorPrimitives.ConvertSaturating(samples, MemoryMarshal.Cast<byte, T>(destination));

        internal override Memory<byte> Predicted(Memory<byte> row, int channels, Memory<byte> scratch) {
            (int size, int count) = (Unsafe.SizeOf<T>(), row.Length / Unsafe.SizeOf<T>());
            _ = Range(0, size).Iter(at => row.Span.AsSpan2D(count, size).GetColumn(at)
                .CopyTo(scratch.Span.Slice((BitConverter.IsLittleEndian ? size - 1 - at : at) * count, count)));
            return Differences<byte>(scratch, channels, row);
        }
    }

    private sealed class Packed : OutputDepth {
        private readonly Quantizer _levels;

        public Packed(int bits) : this(bits, Quantizer.Validated(1 << bits).ThrowIfFail()) { }

        private Packed(int bits, Quantizer levels) : base(Named("uint", bits), bits, levels, Predictor.NONE) => _levels = levels;

        internal override Memory<byte> Predicted(Memory<byte> row, int channels, Memory<byte> scratch) => row;

        internal override unsafe void Encode(ReadOnlySpan<float> samples, Span<byte> destination) {
            int groups = (samples.Length + 3) / 4;
            int bytes = (int)(((long)samples.Length * Bits + 7) / 8);
            using SpanOwner<float> codes = SpanOwner<float>.Allocate(4 * groups);
            _levels.Coded(samples, codes.Span);
            codes.Span[samples.Length..].Clear();
            fixed (float* from = codes.Span)
            fixed (byte* into = destination[..bytes])
                ParallelHelper.For(0, groups, new Packing((Vector128<float>*)from, into, bytes, Bits), 1 << 14);
        }

        private readonly unsafe struct Packing(Vector128<float>* codes, byte* packed, int length, int bits) : IAction {
            public void Invoke(int i) {
                Vector128<uint> group = Vector128.ConvertToUInt32(codes[i]);
                ulong word = (((((ulong)group[0] << bits) | group[1]) << bits) | group[2]) << bits | group[3];
                Span<byte> block = stackalloc byte[sizeof(ulong)];
                BinaryPrimitives.WriteUInt64BigEndian(block, word << (64 - 4 * bits));
                int stride = bits / 2;
                int start = i * stride;
                block[..int.Min(stride, length - start)].CopyTo(new Span<byte>(packed, length)[start..]);
            }
        }
    }
}
