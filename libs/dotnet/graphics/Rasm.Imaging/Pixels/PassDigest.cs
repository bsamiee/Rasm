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

// --- [TYPES] ---------------------------------------------------------------------------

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
    private static TBits CanonicalBits<T, TBits>(T value) where T : unmanaged, IFloatingPointIeee754<T> where TBits : unmanaged, IBinaryInteger<TBits>
        => Unsafe.BitCast<T, TBits>(T.IsNaN(value) ? T.NaN : T.IsZero(value) ? T.Zero : value);

    extension(XxHash128 hash) {
        public XxHash128 Integer<T>(T value) where T : unmanaged, IBinaryInteger<T> {
            Span<byte> field = stackalloc byte[Unsafe.SizeOf<T>()];
            value.WriteLittleEndian(field);
            hash.Append(field);
            return hash;
        }

        public XxHash128 Flag(bool value) => hash.Integer(value ? (byte)1 : (byte)0);

        public XxHash128 Single(float value) => hash.Integer(CanonicalBits<float, uint>(value));

        public XxHash128 Double(double value) => hash.Integer(CanonicalBits<double, ulong>(value));

        public XxHash128 HalfValue(Half value) => hash.Integer(CanonicalBits<Half, ushort>(value));

        public XxHash128 Singles(ReadOnlySpan<float> values) => hash.Floating<float, uint>(values);

        public XxHash128 Doubles(ReadOnlySpan<double> values) => hash.Floating<double, ulong>(values);

        private XxHash128 Floating<T, TBits>(ReadOnlySpan<T> values) where T : unmanaged, IFloatingPointIeee754<T> where TBits : unmanaged, IBinaryInteger<TBits>
            => values.IsEmpty || (BitConverter.IsLittleEndian &&
                !MemoryMarshal.Cast<T, TBits>(values).Contains(Unsafe.BitCast<T, TBits>(T.NegativeZero)) &&
                !TensorPrimitives.IsNaNAny(values))
                ? hash.BytesWithCount(values.Length, MemoryMarshal.AsBytes(values))
                : hash.Integer(values.Length).Canonical<T, TBits>(values);

        private XxHash128 Canonical<T, TBits>(ReadOnlySpan<T> values) where T : unmanaged, IFloatingPointIeee754<T> where TBits : unmanaged, IBinaryInteger<TBits> {
            int size = Unsafe.SizeOf<TBits>();
            Span<byte> scratch = stackalloc byte[1024];
            int capacity = scratch.Length / size;
            for (int offset = 0; offset < values.Length;) {
                int count = int.Min(capacity, values.Length - offset);
                for (int index = 0; index < count; index++)
                    CanonicalBits<T, TBits>(values[offset + index]).WriteLittleEndian(scratch.Slice(index * size, size));
                hash.Append(scratch[..(count * size)]);
                offset += count;
            }

            return hash;
        }

        public XxHash128 Bytes(ReadOnlySpan<byte> value) => hash.BytesWithCount(value.Length, value);

        private XxHash128 BytesWithCount(int count, ReadOnlySpan<byte> value) {
            hash.Integer(count).Append(value);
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
            UInt128[] entries = [.. items.Map(item => PassDigest.Of(seed => write(seed, item)).Value)];
            entries.AsSpan().Sort();
            hash.Integer(entries.Length);
            System.Array.ForEach(entries, entry => hash.Integer(entry));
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

        internal void Rows(ReadOnlySpan2D<byte> rows) {
            for (int row = 0; row < rows.Height; row++)
                hash.Append(rows.GetRowSpan(row));
        }
    }
}
