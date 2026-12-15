using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Data;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DigestKind {
    XxHash128,
    Sha256,
}

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
[ValidationError<Fault<DataReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
public sealed partial class ContentDigest {
    private const char Separator = ':';

    [MemberEqualityComparer<ComparerAccessors.Default<DigestKind>, DigestKind>]
    public DigestKind Kind { get; }

    [MemberEqualityComparer<ByteSequence, ImmutableArray<byte>>]
    public ImmutableArray<byte> Bytes { get; }

    public string Hex => Convert.ToHexStringLower(Bytes.AsSpan());

    public static Fin<ContentDigest> From(DigestKind kind, ReadOnlySpan<byte> bytes)
        => bytes.Length == kind switch {
            DigestKind.XxHash128 => Unsafe.SizeOf<UInt128>(),
            DigestKind.Sha256 => SHA256.HashSizeInBytes,
        }
            ? new ContentDigest(kind, [.. bytes])
            : Fault.Of(DataReason.Corrupt, (Kind: kind, Length: bytes.Length));

    public static ContentDigest Compute(DigestKind kind, ReadOnlySpan<byte> data)
        => kind switch {
            DigestKind.XxHash128 => new ContentDigest(kind, [.. XxHash128.Hash(data)]),
            DigestKind.Sha256 => new ContentDigest(kind, [.. SHA256.HashData(data)]),
        };

    public static Fault<DataReason>? Validate(string? value, IFormatProvider? provider, out ContentDigest? item) {
        (Fault<DataReason>? rejection, item) = Fault.Validate(value, static text => text.Split(Separator) switch {
            [var name, var hex] => toSeq(Enum.GetValues<DigestKind>())
                .Find(kind => string.Equals(JsonNamingPolicy.KebabCaseLower.ConvertName(kind.ToString()), name, StringComparison.Ordinal))
                .ToFin(Fault.Of(DataReason.Corrupt, (Kind: name, Text: text)))
                .Bind(kind => Try.lift(() => Convert.FromHexString(hex)).Run().MapFail(error => Fault.Of(DataReason.Corrupt, (Kind: kind, Hex: hex), inner: error)).Bind(bytes => From(kind, bytes))),
            _ => Fault.Of(DataReason.Corrupt, text),
        }, DataReason.Corrupt);
        return rejection;
    }

    public string ToValue() => $"{JsonNamingPolicy.KebabCaseLower.ConvertName(Kind.ToString())}{Separator}{Hex}";
}

internal sealed class ByteSequence : IEqualityComparerAccessor<ImmutableArray<byte>> {
    public static IEqualityComparer<ImmutableArray<byte>> EqualityComparer { get; } = EqualityComparer<ImmutableArray<byte>>.Create(
        static (left, right) => left.AsSpan().SequenceEqual(right.AsSpan()),
        static bytes => {
            HashCode hash = new();
            hash.AddBytes(bytes.AsSpan());
            return hash.ToHashCode();
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentKeys {
    public static UInt128 Of(string scope, Func<XxHash128, XxHash128> fields) => fields(new XxHash128().Text(scope)).GetCurrentHashAsUInt128();

    extension(UInt128 value) {
        public Guid Id {
            get {
                Span<byte> bytes = stackalloc byte[Unsafe.SizeOf<Guid>()];
                BinaryPrimitives.WriteUInt128BigEndian(bytes, value);
                return new Guid(bytes, bigEndian: true);
            }
        }
    }

    extension(XxHash128 hash) {
        public XxHash128 Integer<TInt>(TInt value) where TInt : unmanaged, IBinaryInteger<TInt> {
            Span<byte> field = stackalloc byte[value.GetByteCount()];
            value.WriteLittleEndian(field);
            hash.Append(field);
            return hash;
        }

        public XxHash128 Bytes(ReadOnlySpan<byte> value) {
            hash.Integer(value.Length).Append(value);
            return hash;
        }

        public XxHash128 Text(string value) {
            using SpanOwner<byte> field = SpanOwner<byte>.Allocate(Encoding.UTF8.GetByteCount(value));
            Encoding.UTF8.GetBytes(value, field.Span);
            return hash.Bytes(field.Span);
        }

        public XxHash128 Id(Guid value) {
            Span<byte> field = stackalloc byte[Unsafe.SizeOf<Guid>()];
            value.TryWriteBytes(field, bigEndian: true, out _);
            return hash.Integer(BinaryPrimitives.ReadUInt128BigEndian(field));
        }

        public XxHash128 Number(double value) => hash.Integer(BitConverter.DoubleToInt64Bits(double.IsNaN(value) ? double.NaN : value is 0d ? 0d : value));

        public XxHash128 Rows<TRow>(Seq<TRow> rows, Func<XxHash128, TRow, XxHash128> row) => rows.Fold(hash.Integer(rows.Count), row);
    }
}
