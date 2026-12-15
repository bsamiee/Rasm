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

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class DigestKind {
    public static readonly DigestKind XxHash128 = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(XxHash128)),
        Unsafe.SizeOf<UInt128>(),
        static data => System.IO.Hashing.XxHash128.Hash(data),
        static () => Incremental(new System.IO.Hashing.XxHash128()));

    public static readonly DigestKind Sha256 = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Sha256)),
        SHA256.HashSizeInBytes,
        static data => SHA256.HashData(data),
        static () => Incremental(IncrementalHash.CreateHash(HashAlgorithmName.SHA256)));

    internal int Size { get; }

    [UseDelegateFromConstructor]
    internal partial byte[] Hash(ReadOnlySpan<byte> data);

    [UseDelegateFromConstructor]
    internal partial (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, Action Release) Start();

    private static (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, Action Release) Incremental(System.IO.Hashing.XxHash128 hash)
        => (hash.Append, hash.GetCurrentHash, Empty.Action);

    private static (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, Action Release) Incremental(IncrementalHash hash)
        => (hash.AppendData, hash.GetCurrentHash, hash.Dispose);
}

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
        => bytes.Length == kind.Size ? new ContentDigest(kind, [.. bytes]) : Fault.Of(DataReason.Corrupt, (Kind: kind, Length: bytes.Length));

    public static ContentDigest Compute(DigestKind kind, ReadOnlySpan<byte> data) => Hashed(kind, kind.Hash(data));

    public static Fault<DataReason>? Validate(string? value, IFormatProvider? provider, out ContentDigest? item) {
        (Fault<DataReason>? rejection, item) = Fault.Validate(value, static Fin<ContentDigest> (text) => text.Split(Separator) switch {
            [var name, var hex] when DigestKind.TryGet(name, out DigestKind? kind) => new byte[kind.Size] is var bytes
                && Convert.FromHexString(hex, bytes, out _, out int written) is OperationStatus.Done && written == bytes.Length
                    ? Hashed(kind, bytes)
                    : Fault.Of(DataReason.Corrupt, (Kind: kind, Hex: hex)),
            [var name, _] => Fault.Of(DataReason.Corrupt, (Kind: name, Text: text)),
            _ => Fault.Of(DataReason.Corrupt, text),
        }, DataReason.Corrupt);
        return rejection;
    }

    public string ToValue() => $"{Kind.Key}{Separator}{Hex}";

    internal static ContentDigest Hashed(DigestKind kind, byte[] hash) => new(kind, ImmutableCollectionsMarshal.AsImmutableArray(hash));
}

internal sealed class ByteSequence : IEqualityComparerAccessor<ImmutableArray<byte>> {
    public static IEqualityComparer<ImmutableArray<byte>> EqualityComparer { get; } = EqualityComparer<ImmutableArray<byte>>.Create(
        static (left, right) => left.AsSpan().SequenceEqual(right.AsSpan()),
        static bytes => bytes.AsSpan().GetDjb2HashCode());
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DigestStream(Stream inner, DigestKind kind, Option<long> limit = default, Option<ContentDigest> expected = default) : Stream {
    private readonly (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, Action Release) _hash = kind.Start();

    private long _passed;

    public ContentDigest Digest => ContentDigest.Hashed(kind, _hash.Current());

    public override bool CanRead => inner.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => inner.CanWrite;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _passed; set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) => Passed(inner.Read(buffer[..Window(buffer.Length)]), buffer);

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        => Passed(await inner.ReadAsync(buffer[..Window(buffer.Length)], cancellationToken).ConfigureAwait(false), buffer.Span);

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Write(ReadOnlySpan<byte> buffer) {
        inner.Write(buffer);
        _ = Passed(buffer.Length, buffer);
    }

    public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        await inner.WriteAsync(buffer, cancellationToken).ConfigureAwait(false);
        _ = Passed(buffer.Length, buffer.Span);
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() => inner.Flush();

    public override Task FlushAsync(CancellationToken cancellationToken) => inner.FlushAsync(cancellationToken);

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override async ValueTask DisposeAsync() {
        _hash.Release();
        await inner.DisposeAsync().ConfigureAwait(false);
        Dispose(false);
        GC.SuppressFinalize(this);
    }

    protected override void Dispose(bool disposing) {
        if (disposing) {
            _hash.Release();
            inner.Dispose();
        }
        base.Dispose(disposing);
    }

    private int Window(int requested) => limit.Map(held => (int)long.Clamp(held - _passed, 0, requested)).IfNone(requested);

    private int Passed(int count, ReadOnlySpan<byte> buffer) {
        _hash.Append(buffer[..count]);
        _passed += count;
        return (count, buffer.IsEmpty) switch {
            (0, false) when expected.Exists(held => held != Digest) => throw Fault.Of(DataReason.Corrupt, (Expected: expected, Actual: Digest)).ToErrorException(),
            _ => count,
        };
    }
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

        public XxHash128 Number(double value) => hash.Integer(BitConverter.DoubleToInt64Bits(value switch { double.NaN => double.NaN, 0d => 0d, _ => value }));

        public XxHash128 Rows<TRow>(Seq<TRow> rows, Func<XxHash128, TRow, XxHash128> row) => rows.Fold(hash.Integer(rows.Count), row);
    }
}
