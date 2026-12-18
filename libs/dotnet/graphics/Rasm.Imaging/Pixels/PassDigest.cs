using System.Buffers.Binary;
using System.Drawing;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Wacton.Unicolour;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct PassDigest(UInt128 Value) : IComparable<PassDigest> {
    public static PassDigest Empty => default;

    public bool IsEmpty => Value == UInt128.Zero;

    public static PassDigest Of(Action<XxHash128> write) {
        XxHash128 hash = new();
        write(hash);
        return new(hash.GetCurrentHashAsUInt128());
    }

    public int CompareTo(PassDigest other) => Value.CompareTo(other.Value);

    public override string ToString() => Value.ToString("x32", CultureInfo.InvariantCulture);

    public static bool operator <(PassDigest left, PassDigest right) => left.Value < right.Value;

    public static bool operator <=(PassDigest left, PassDigest right) => left.Value <= right.Value;

    public static bool operator >(PassDigest left, PassDigest right) => left.Value > right.Value;

    public static bool operator >=(PassDigest left, PassDigest right) => left.Value >= right.Value;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DigestBuilder {
    private const uint NegativeZeroSingle = 0x8000_0000u;
    private const ulong NegativeZeroDouble = 0x8000_0000_0000_0000ul;
    private static readonly uint s_canonicalNaNSingle = BitConverter.SingleToUInt32Bits(float.NaN);
    private static readonly ulong s_canonicalNaNDouble = BitConverter.DoubleToUInt64Bits(double.NaN);
    private static readonly ushort s_canonicalNaNHalf = BitConverter.HalfToUInt16Bits(Half.NaN);

    private static uint CanonicalBits(float value)
        => float.IsNaN(value) ? s_canonicalNaNSingle : value is 0f ? 0u : BitConverter.SingleToUInt32Bits(value);

    private static ulong CanonicalBits(double value)
        => double.IsNaN(value) ? s_canonicalNaNDouble : value is 0d ? 0ul : BitConverter.DoubleToUInt64Bits(value);

    extension(XxHash128 hash) {
        public XxHash128 Integer<T>(T value) where T : unmanaged, IBinaryInteger<T> {
            Span<byte> field = stackalloc byte[Unsafe.SizeOf<T>()];
            value.WriteLittleEndian(field);
            hash.Append(field);
            return hash;
        }

        public XxHash128 Flag(bool value) => hash.Integer(value ? (byte)1 : (byte)0);

        public XxHash128 Single(float value) => hash.Integer(CanonicalBits(value));

        public XxHash128 Double(double value) => hash.Integer(CanonicalBits(value));

        public XxHash128 HalfValue(Half value)
            => hash.Integer(Half.IsNaN(value) ? s_canonicalNaNHalf : value == Half.Zero ? (ushort)0 : BitConverter.HalfToUInt16Bits(value));

        public XxHash128 Singles(ReadOnlySpan<float> values) {
            hash.Integer(values.Length);
            if (values.IsEmpty) return hash;

            ReadOnlySpan<uint> raw = MemoryMarshal.Cast<float, uint>(values);
            if (BitConverter.IsLittleEndian && !raw.Contains(NegativeZeroSingle) && !TensorPrimitives.IsNaNAny(values)) {
                hash.Append(MemoryMarshal.AsBytes(values));
                return hash;
            }

            Span<uint> scratch = stackalloc uint[256];
            for (int offset = 0; offset < values.Length; offset += scratch.Length) {
                int count = int.Min(scratch.Length, values.Length - offset);
                for (int i = 0; i < count; i++) scratch[i] = CanonicalBits(values[offset + i]);
                if (!BitConverter.IsLittleEndian) BinaryPrimitives.ReverseEndianness(scratch[..count], scratch[..count]);
                hash.Append(MemoryMarshal.AsBytes(scratch[..count]));
            }

            return hash;
        }

        public XxHash128 Doubles(ReadOnlySpan<double> values) {
            hash.Integer(values.Length);
            if (values.IsEmpty) return hash;

            ReadOnlySpan<ulong> raw = MemoryMarshal.Cast<double, ulong>(values);
            if (BitConverter.IsLittleEndian && !raw.Contains(NegativeZeroDouble) && !TensorPrimitives.IsNaNAny(values)) {
                hash.Append(MemoryMarshal.AsBytes(values));
                return hash;
            }

            Span<ulong> scratch = stackalloc ulong[128];
            for (int offset = 0; offset < values.Length; offset += scratch.Length) {
                int count = int.Min(scratch.Length, values.Length - offset);
                for (int i = 0; i < count; i++) scratch[i] = CanonicalBits(values[offset + i]);
                if (!BitConverter.IsLittleEndian) BinaryPrimitives.ReverseEndianness(scratch[..count], scratch[..count]);
                hash.Append(MemoryMarshal.AsBytes(scratch[..count]));
            }

            return hash;
        }

        public XxHash128 Bytes(ReadOnlySpan<byte> value) {
            hash.Integer(value.Length).Append(value);
            return hash;
        }

        public XxHash128 Text(ReadOnlySpan<char> value) {
            using SpanOwner<byte> utf8 = SpanOwner<byte>.Allocate(Encoding.UTF8.GetByteCount(value));
            Encoding.UTF8.GetBytes(value, utf8.Span);
            return hash.Bytes(utf8.Span);
        }

        public XxHash128 Id(Guid value) {
            Span<byte> bytes = stackalloc byte[Unsafe.SizeOf<Guid>()];
            value.TryWriteBytes(bytes, bigEndian: true, out _);
            return hash.Integer(BinaryPrimitives.ReadUInt128BigEndian(bytes));
        }

        public XxHash128 Vector(Vector2 value) => hash.Single(value.X).Single(value.Y);

        public XxHash128 Vector(Vector3 value) => hash.Single(value.X).Single(value.Y).Single(value.Z);

        public XxHash128 Vector(Vector4 value) => hash.Single(value.X).Single(value.Y).Single(value.Z).Single(value.W);

        public XxHash128 Matrix(Matrix3x2 value)
            => hash.Single(value.M11).Single(value.M12).Single(value.M21).Single(value.M22).Single(value.M31).Single(value.M32);

        public XxHash128 Matrix(Matrix4x4 value)
            => hash.Single(value.M11).Single(value.M12).Single(value.M13).Single(value.M14)
                .Single(value.M21).Single(value.M22).Single(value.M23).Single(value.M24)
                .Single(value.M31).Single(value.M32).Single(value.M33).Single(value.M34)
                .Single(value.M41).Single(value.M42).Single(value.M43).Single(value.M44);

        public XxHash128 Rotation(Quaternion value) => hash.Single(value.X).Single(value.Y).Single(value.Z).Single(value.W);

        public XxHash128 Digest(PassDigest value) => hash.Integer(value.Value);

        public XxHash128 Digest(UInt128 value) => hash.Integer(value);

        public XxHash128 EnumValue<TEnum>(TEnum value) where TEnum : unmanaged, Enum {
            Span<byte> bytes = stackalloc byte[Unsafe.SizeOf<TEnum>()];
            MemoryMarshal.Write(bytes, in value);
            if (!BitConverter.IsLittleEndian) bytes.Reverse();
            hash.Append(bytes);
            return hash;
        }

        public XxHash128 Optional<T>(Option<T> option, Action<XxHash128, T> write) {
            option.Match(
                Some: value => {
                    hash.Flag(value: true);
                    write(hash, value);
                },
                None: () => hash.Flag(value: false));
            return hash;
        }

        public XxHash128 Sequence<T>(Seq<T> items, Action<XxHash128, T> write) {
            hash.Integer(items.Count);
            items.Iter(item => write(hash, item));
            return hash;
        }

        public XxHash128 Unordered<T>(Seq<T> items, Action<XxHash128, T> write) {
            hash.Integer(items.Count);
            if (items.IsEmpty) return hash;

            using SpanOwner<UInt128> entries = SpanOwner<UInt128>.Allocate(items.Count);
            int index = 0;
            items.Iter(item => {
                XxHash128 entry = new();
                write(entry, item);
                entries.Span[index++] = entry.GetCurrentHashAsUInt128();
            });
            entries.Span.Sort();
            foreach (UInt128 entry in entries.Span) hash.Integer(entry);
            return hash;
        }

        public XxHash128 PointValue(Point value) => hash.Integer(value.X).Integer(value.Y);

        public XxHash128 RectValue(Rectangle value) => hash.Integer(value.X).Integer(value.Y).Integer(value.Width).Integer(value.Height);

        public XxHash128 ExtentValue(PixelExtent value) => hash.Integer(value.Width).Integer(value.Height);

        public XxHash128 ColorValue(Unicolour value)
            => hash.Double(value.Xyz.X).Double(value.Xyz.Y).Double(value.Xyz.Z).Double(value.Alpha.A);

        public XxHash128 Grid2D(ReadOnlyMemory2D<float> grid) {
            hash.Integer(grid.Height).Integer(grid.Width);
            ReadOnlySpan2D<float> span = grid.Span;
            for (int row = 0; row < grid.Height; row++) hash.Singles(span.GetRowSpan(row));
            return hash;
        }
    }
}
