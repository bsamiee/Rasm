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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Quantizer {
    public float MaxCode { get; }

    private Quantizer(int levels) => MaxCode = levels - 1;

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
public sealed partial class OutputDepth {
    private readonly unsafe struct Packing(Vector128<float>* codes, byte* packed, int length, int bits) : IAction {
        public void Invoke(int i) {
            Vector128<uint> group = Vector128.ConvertToUInt32(codes[i]);
            ulong word = (((((ulong)group[0] << bits) | group[1]) << bits) | group[2]) << bits | group[3];
            Span<byte> block = stackalloc byte[sizeof(ulong)];
            int stride = Vector128<uint>.Count * bits / 8;
            BinaryPrimitives.WriteUInt64BigEndian(block, word << (8 * (block.Length - stride)));
            int start = i * stride;
            block[..int.Min(stride, length - start)].CopyTo(new Span<byte>(packed, length)[start..]);
        }
    }

    public static readonly OutputDepth Bit = Threshold();
    public static readonly OutputDepth UInt8 = Integer<byte>();
    public static readonly OutputDepth UInt10 = Packed(10);
    public static readonly OutputDepth UInt12 = Packed(12);
    public static readonly OutputDepth UInt14 = Packed(14);
    public static readonly OutputDepth UInt16 = Integer<ushort>();
    public static readonly OutputDepth Float16 = Floating<Half>();
    public static readonly OutputDepth Float32 = Floating<float>();

    public int Bits { get; }
    public Option<Quantizer> Levels { get; }
    internal Predictor Predictor { get; }

    internal int SampleBytes => (Bits + 7) / 8;

    [UseDelegateFromConstructor]
    internal partial void Encode(ReadOnlySpan<float> samples, Span<byte> destination);

    [UseDelegateFromConstructor]
    internal partial Memory<byte> Predicted(Memory<byte> row, int channels, Memory<byte> scratch);

    internal void ToBigEndian(Span<byte> words) {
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
        return destination[..row.Length];
    }

    private static OutputDepth Integer<T>() where T : unmanaged, IBinaryInteger<T>, IUnsignedNumber<T> {
        int bits = 8 * Unsafe.SizeOf<T>();
        Quantizer levels = Quantizer.Validated(1 << bits).ThrowIfFail();
        return new(Named("uint", bits), bits, levels, Predictor.HORIZONTAL, (samples, destination) => {
            using SpanOwner<float> codes = SpanOwner<float>.Allocate(samples.Length);
            levels.Coded(samples, codes.Span);
            TensorPrimitives.ConvertSaturating(codes.Span, MemoryMarshal.Cast<byte, T>(destination));
        }, Differences<T>);
    }

    private static OutputDepth Floating<T>() where T : unmanaged, IFloatingPointIeee754<T> {
        int size = Unsafe.SizeOf<T>();
        int bits = 8 * size;
        return new(Named("float", bits), bits, None, Predictor.FLOATINGPOINT,
            static (samples, destination) => TensorPrimitives.ConvertSaturating(samples, MemoryMarshal.Cast<byte, T>(destination)),
            (row, channels, scratch) => {
                int count = row.Length / size;
                _ = Range(0, size).Iter(at => row.Span.AsSpan2D(count, size).GetColumn(at)
                    .CopyTo(scratch.Span.Slice((size - 1 - at) * count, count)));
                return Differences<byte>(scratch[..row.Length], channels, row);
            });
    }

    private static OutputDepth Threshold() {
        Quantizer levels = Quantizer.Validated(2).ThrowIfFail();
        return new(Named("uint", 1), 1, levels, Predictor.NONE, static (samples, destination) => {
            destination = destination[..((samples.Length + 7) / 8)];
            destination.Clear();
            for (int at = 0; at < samples.Length; at++) {
                if (samples[at] >= 0.5f) destination[at >> 3] |= (byte)(0x80 >> (at & 7));
            }
        }, static (row, _, _) => row);
    }

    private static unsafe OutputDepth Packed(int bits) {
        Quantizer levels = Quantizer.Validated(1 << bits).ThrowIfFail();
        return new(Named("uint", bits), bits, levels, Predictor.NONE, (samples, destination) => {
            int groups = (samples.Length + Vector128<float>.Count - 1) / Vector128<float>.Count;
            int bytes = (int)(((long)samples.Length * bits + 7) / 8);
            using SpanOwner<Vector128<float>> vectors = SpanOwner<Vector128<float>>.Allocate(groups);
            Span<float> codes = MemoryMarshal.Cast<Vector128<float>, float>(vectors.Span);
            levels.Coded(samples, codes);
            codes[samples.Length..].Clear();
            fixed (Vector128<float>* from = vectors.Span)
            fixed (byte* into = destination[..bytes])
                ParallelHelper.For(0, groups, new Packing(from, into, bytes, bits), 1 << 14);
        }, static (row, _, _) => row);
    }
}
