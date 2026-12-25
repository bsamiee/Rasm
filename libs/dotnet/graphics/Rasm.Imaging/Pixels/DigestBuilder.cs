using System.Buffers.Binary;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Imaging.Pixels;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DigestBuilder {
    extension(XxHash128 hash) {
        public XxHash128 Integer<T>(T value) where T : unmanaged, IBinaryInteger<T> {
            Span<byte> field = stackalloc byte[Unsafe.SizeOf<T>()];
            value.WriteLittleEndian(field);
            hash.Append(field);
            return hash;
        }

        public XxHash128 Flag(bool value) => hash.Integer(value ? (byte)1 : (byte)0);

        public XxHash128 Single(float value) => hash.Integer(BitConverter.SingleToUInt32Bits(value switch { float.NaN => float.NaN, 0f => 0f, _ => value }));

        public XxHash128 Vector(Vector3 value) => hash.Raw(value);

        public XxHash128 Matrix(Matrix4x4 value) => hash.Raw(value);

        private XxHash128 Raw<T>(T value) where T : unmanaged {
            hash.Append(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value)));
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

        public XxHash128 Digest(UInt128 value) => hash.Integer(value);

        public XxHash128 Optional<T>(Option<T> option, Action<XxHash128, T> write) => hash.Sequence(option.ToSeq(), write);

        public XxHash128 Sequence<T>(Seq<T> items, Action<XxHash128, T> write) {
            hash.Integer(items.Count);
            items.Iter(item => write(hash, item));
            return hash;
        }

        public XxHash128 ExtentValue(PixelExtent value) => hash.Integer(value.Width).Integer(value.Height);
    }
}
