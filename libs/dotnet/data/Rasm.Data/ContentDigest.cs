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
[ValidationError<Fault<DataReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[TypeShape(Marshaler = typeof(KeyMarshaler<ContentDigest, string, Fault<DataReason>>))]
public sealed partial class ContentDigest {
    private const char Separator = ':';

    [MemberEqualityComparer<ComparerAccessors.Default<DigestKind>, DigestKind>]
    public DigestKind Kind { get; }

    [MemberEqualityComparer<ByteSequence, ImmutableArray<byte>>]
    public ImmutableArray<byte> Bytes { get; }

    public string Hex => Convert.ToHexStringLower(Bytes.AsSpan());

    public static Fin<ContentDigest> From(DigestKind kind, ReadOnlySpan<byte> bytes)
        => bytes.Length == kind.Size ? new ContentDigest(kind, [.. bytes]) : Fault.Of(DataReason.Corrupt, (Kind: kind, bytes.Length));

    public static ContentDigest Compute(DigestKind kind, ReadOnlySpan<byte> data) => Hashed(kind, kind.Hash(data));

    public static IO<ContentDigest> Compute(DigestKind kind, Stream stream) => IO.liftVAsync(env => kind.HashAsync(stream, env.Token)).Map(bytes => Hashed(kind, bytes));

    public static Fault<DataReason>? Validate(string? value, IFormatProvider? provider, out ContentDigest? item) {
        (Fault<DataReason>? rejection, item) = Fault.Validate(value, Parsed, DataReason.Corrupt);
        return rejection;
    }

    private static Fin<ContentDigest> Parsed(string text)
        => text.IndexOf(Separator, StringComparison.Ordinal) is >= 0 and var separator
            && DigestKind.TryGet(text.AsSpan(0, separator), out DigestKind? kind)
            ? text.AsSpan(separator + 1) is var hex && hex.Length == kind.Size * 2
                && new byte[kind.Size] is var bytes
                && Convert.FromHexString(hex, bytes, out _, out int written) is OperationStatus.Done && written == bytes.Length
                ? Hashed(kind, bytes)
                : Fault.Of(DataReason.Corrupt, (Kind: kind, Text: text))
            : Fault.Of(DataReason.Corrupt, text);

    public string ToValue() => $"{Kind.Key}{Separator}{Hex}";

    internal static ContentDigest Hashed(DigestKind kind, byte[] hash) => new(kind, ImmutableCollectionsMarshal.AsImmutableArray(hash));
}

internal sealed class ByteSequence : IEqualityComparerAccessor<ImmutableArray<byte>> {
    public static IEqualityComparer<ImmutableArray<byte>> EqualityComparer { get; } = EqualityComparer<ImmutableArray<byte>>.Create(
        static (left, right) => left.AsSpan().SequenceEqual(right.AsSpan()),
        static bytes => bytes.AsSpan().GetDjb2HashCode());
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DigestStream(
    Stream inner,
    DigestKind kind,
    Option<long> limit = default,
    Option<ContentDigest> expected = default,
    bool leaveOpen = false,
    Option<long> expectedLength = default) : Stream {
    private readonly (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, IDisposable Release) _hash = kind.Start();

    private long _passed;
    private int _disposed;
    private bool _readStarted;
    private bool _writeStarted;
    private bool _eof;
    private bool _faulted;
    private Option<ContentDigest> _completed;

    public bool IsCompleted => _completed.IsSome;

    public Option<ContentDigest> VerifiedDigest => _completed;

    public ContentDigest Digest
        => _completed.Match(
            Some: static verified => verified,
            None: () => _faulted || Volatile.Read(ref _disposed) is not 0
                ? throw Fault.Of(DataReason.Corrupt, (Kind: kind, Passed: _passed, Completed: false)).ToErrorException()
                : ContentDigest.Hashed(kind, _hash.Current()));

    public override bool CanRead => inner.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => inner.CanWrite;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _passed; set => throw new NotSupportedException(); }

    public Fin<ContentDigest> Complete() {
        if (_completed.Case is ContentDigest verified)
            return verified;

        if (_faulted || Volatile.Read(ref _disposed) is not 0)
            return Fault.Of(DataReason.Corrupt, (Kind: kind, Passed: _passed, Completed: false));

        if (limit.Exists(held => held < 0 || _passed > held)) {
            _faulted = true;
            return Fault.Of(DataReason.Invalid, (Limit: limit, Passed: _passed));
        }

        if (expectedLength.Exists(held => held < 0 || _passed != held)) {
            _faulted = true;
            return Fault.Of(DataReason.Corrupt, (ExpectedLength: expectedLength, Passed: _passed));
        }

        bool unverifiedRead = !_writeStarted && (!CanWrite || _readStarted) && !_eof && !limit.Exists(held => _passed == held);
        if (unverifiedRead) {
            _faulted = true;
            return Fault.Of(DataReason.Corrupt, (Kind: kind, Passed: _passed, VerifiedEof: false));
        }

        ContentDigest actual = ContentDigest.Hashed(kind, _hash.Current());
        if (expected.Exists(target => target != actual)) {
            _faulted = true;
            return Fault.Of(DataReason.Corrupt, (Expected: expected, Actual: actual));
        }

        _completed = Some(actual);
        return actual;
    }

    public IO<ContentDigest> Finish()
        => (CanWrite && !_readStarted
                ? IO.liftAsync(env => FlushAsync(env.Token).ToUnit())
                : unitIO)
            .Bind(_ => IO.lift(Complete()));

    public override int Read(Span<byte> buffer) {
        _readStarted = true;
        int allowed = Window(buffer.Length);
        if (allowed <= 0)
            return Passed(0, buffer);

        try {
            return Passed(inner.Read(buffer[..allowed]), buffer);
        } catch {
            _faulted = true;
            throw;
        }
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        _readStarted = true;
        int allowed = Window(buffer.Length);
        if (allowed <= 0)
            return Passed(0, buffer.Span);

        try {
            int count = await inner.ReadAsync(buffer[..allowed], cancellationToken).ConfigureAwait(false);
            return Passed(count, buffer.Span);
        } catch {
            _faulted = true;
            throw;
        }
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Write(ReadOnlySpan<byte> buffer) {
        Admitted(buffer.Length);
        _writeStarted = true;
        try {
            inner.Write(buffer);
        } catch {
            _faulted = true;
            throw;
        }

        _ = Appended(buffer);
    }

    public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        Admitted(buffer.Length);
        _writeStarted = true;
        try {
            await inner.WriteAsync(buffer, cancellationToken).ConfigureAwait(false);
        } catch {
            _faulted = true;
            throw;
        }

        _ = Appended(buffer.Span);
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() {
        try {
            inner.Flush();
        } catch {
            _faulted = true;
            throw;
        }
    }

    public override async Task FlushAsync(CancellationToken cancellationToken) {
        try {
            await inner.FlushAsync(cancellationToken).ConfigureAwait(false);
        } catch {
            _faulted = true;
            throw;
        }
    }

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override async ValueTask DisposeAsync() {
        using IDisposable? release = Interlocked.Exchange(ref _disposed, 1) is 0 ? _hash.Release : null;
        await (release is null || leaveOpen ? Null : inner).DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) {
        using IDisposable? release = disposing && Interlocked.Exchange(ref _disposed, 1) is 0 ? _hash.Release : null;
        using Stream owned = release is null || leaveOpen ? Null : inner;
        base.Dispose(disposing);
    }

    private int Window(int requested) => limit.Map(held => held <= _passed ? 0 : (int)Math.Min(held - _passed, requested)).IfNone(requested);

    private void Admitted(int count) {
        if (limit.Exists(held => held < _passed || held - _passed < count))
            throw Fault.Of(DataReason.Invalid, (Limit: limit, Passed: _passed, Count: count)).ToErrorException();
    }

    private int Passed(int count, ReadOnlySpan<byte> buffer) {
        int read = count > 0 ? Appended(buffer[..count]) : count;
        if (!buffer.IsEmpty && (read is 0 || limit.Exists(held => _passed == held))) {
            _eof = true;
            _ = Complete().ThrowIfFail();
        }

        return read;
    }

    private int Appended(ReadOnlySpan<byte> data) {
        _hash.Append(data);
        _passed += data.Length;
        return data.Length;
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
