using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Digests;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[TypeShape(Marshaler = typeof(KeyMarshaler<DigestKind, string, ValidationError>))]
public sealed partial class DigestKind {
    public static readonly DigestKind Xxh128 = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Xxh128)),
        Unsafe.SizeOf<UInt128>(),
        static data => XxHash128.Hash(data),
        static async (stream, token) => {
            XxHash128 hash = new();
            await hash.AppendAsync(stream, token).ConfigureAwait(false);
            return hash.GetCurrentHash();
        },
        static () => Incremental(new XxHash128()));

    public static readonly DigestKind Sha256 = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Sha256)),
        SHA256.HashSizeInBytes,
        static data => SHA256.HashData(data),
        static (stream, token) => SHA256.HashDataAsync(stream, token),
        static () => Incremental(IncrementalHash.CreateHash(HashAlgorithmName.SHA256)));

    internal int Size { get; }

    [UseDelegateFromConstructor]
    internal partial byte[] Hash(ReadOnlySpan<byte> data);

    [UseDelegateFromConstructor]
    internal partial ValueTask<byte[]> HashAsync(Stream stream, CancellationToken cancellationToken);

    [UseDelegateFromConstructor]
    internal partial (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, IDisposable Release) Start();

    private static (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, IDisposable Release) Incremental(XxHash128 hash) => (hash.Append, hash.GetCurrentHash, Thinktecture.Empty.Disposable());
    private static (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, IDisposable Release) Incremental(IncrementalHash hash) => (hash.AppendData, hash.GetCurrentHash, hash);
}

[ComplexValueObject(SkipFactoryMethods = true)]
[ValidationError<Fault<StorageReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[TypeShape(Marshaler = typeof(KeyMarshaler<ContentDigest, string, Fault<StorageReason>>))]
public sealed partial class ContentDigest {
    private const char Separator = ':';

    [MemberEqualityComparer<ComparerAccessors.Default<DigestKind>, DigestKind>]
    public DigestKind Kind { get; }

    [MemberEqualityComparer<ByteSequence, ImmutableArray<byte>>]
    public ImmutableArray<byte> Bytes { get; }

    public string Hex => Convert.ToHexStringLower(Bytes.AsSpan());

    public static Fin<ContentDigest> From(DigestKind kind, ReadOnlySpan<byte> bytes)
        => bytes.Length == kind.Size ? new ContentDigest(kind, [.. bytes]) : Fault.Of(StorageReason.Corrupt, (Kind: kind, bytes.Length));

    public static ContentDigest Compute(DigestKind kind, ReadOnlySpan<byte> data) => Hashed(kind, kind.Hash(data));
    public static IO<ContentDigest> Compute(DigestKind kind, Stream stream) => IO.liftVAsync(env => kind.HashAsync(stream, env.Token)).Map(bytes => Hashed(kind, bytes));

    public static IO<ContentDigest> Compute(DigestKind kind, Stream stream, long exactLength)
        => IO.lift(() => new DigestStream(stream, kind, leaveOpen: true, expectedLength: exactLength)).Using(static hashing => hashing.Drain());

    public static Fault<StorageReason>? Validate(string? value, IFormatProvider? provider, out ContentDigest? item) {
        (Fault<StorageReason>? rejection, item) = Fault.Validate(value, Parsed, StorageReason.Corrupt);
        return rejection;
    }

    private static Fin<ContentDigest> Parsed(string text)
        => text.IndexOf(Separator, StringComparison.Ordinal) is >= 0 and var separator
            && DigestKind.TryGet(text.AsSpan(0, separator), out DigestKind? kind)
            ? text.AsSpan(separator + 1) is var hex && hex.Length == kind.Size * 2
                && new byte[kind.Size] is var bytes
                && Convert.FromHexString(hex, bytes, out _, out int written) is OperationStatus.Done && written == bytes.Length
                ? Hashed(kind, bytes)
                : Fault.Of(StorageReason.Corrupt, (Kind: kind, Text: text))
            : Fault.Of(StorageReason.Corrupt, text);

    public string ToValue() => $"{Kind.Key}{Separator}{Hex}";

    internal static ContentDigest Hashed(DigestKind kind, byte[] hash) => new(kind, ImmutableCollectionsMarshal.AsImmutableArray(hash));
}

internal sealed class ByteSequence : IEqualityComparerAccessor<ImmutableArray<byte>> {
    public static IEqualityComparer<ImmutableArray<byte>> EqualityComparer { get; } = EqualityComparer<ImmutableArray<byte>>.Create(
        static (left, right) => left.AsSpan().SequenceEqual(right.AsSpan()),
        static bytes => bytes.AsSpan().GetDjb2HashCode());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentKeys {
    public static UInt128 Of(string scope, Func<XxHash128, XxHash128> fields) => fields(new XxHash128().Text(scope)).GetCurrentHashAsUInt128();
    public static UInt128 Of(string scope, ReadOnlySpan<byte> bytes) => new XxHash128().Text(scope).Bytes(bytes).GetCurrentHashAsUInt128();

    extension(UInt128 value) {
        public Guid Id {
            get {
                Span<byte> bytes = stackalloc byte[Unsafe.SizeOf<Guid>()];
                BinaryPrimitives.WriteUInt128BigEndian(bytes, value);
                return new Guid(bytes, bigEndian: true);
            }
        }
    }

    extension<THash>(THash hash) where THash : NonCryptographicHashAlgorithm {
        public THash Integer<TInt>(TInt value) where TInt : unmanaged, IBinaryInteger<TInt> {
            Span<byte> field = stackalloc byte[value.GetByteCount()];
            value.WriteLittleEndian(field);
            hash.Append(field);
            return hash;
        }

        public THash Bytes(ReadOnlySpan<byte> value) {
            hash.Integer(value.Length).Append(value);
            return hash;
        }

        public THash Text(string value) {
            using SpanOwner<byte> field = SpanOwner<byte>.Allocate(Encoding.UTF8.GetByteCount(value));
            Encoding.UTF8.GetBytes(value, field.Span);
            return hash.Bytes(field.Span);
        }
    }

    extension(XxHash128 hash) {
        public XxHash128 Id(Guid value) {
            Span<byte> field = stackalloc byte[Unsafe.SizeOf<Guid>()];
            value.TryWriteBytes(field, bigEndian: true, out _);
            return hash.Integer(BinaryPrimitives.ReadUInt128BigEndian(field));
        }

        public XxHash128 Number(double value) => hash.Integer(BitConverter.DoubleToInt64Bits(value switch { double.NaN => double.NaN, 0d => 0d, _ => value }));
        public XxHash128 Single(float value) => hash.Integer(BitConverter.SingleToUInt32Bits(value switch { float.NaN => float.NaN, 0f => 0f, _ => value }));
        public XxHash128 Flag(bool value) => hash.Integer(value ? (byte)1 : (byte)0);
        public XxHash128 Vector(Vector3 value) => hash.Raw(value);
        public XxHash128 Matrix(Matrix4x4 value) => hash.Raw(value);

        private XxHash128 Raw<T>(T value) where T : unmanaged {
            hash.Append(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value)));
            return hash;
        }

        public XxHash128 Optional<T>(Option<T> option, Func<XxHash128, T, XxHash128> row) => hash.Rows(option.ToSeq(), row);
        public XxHash128 Rows<TRow>(Seq<TRow> rows, Func<XxHash128, TRow, XxHash128> row) => rows.Fold(hash.Integer(rows.Count), row);
    }
}
