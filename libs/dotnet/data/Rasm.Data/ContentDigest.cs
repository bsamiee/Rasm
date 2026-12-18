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

    private Phase _phase = Phase.Idle.Instance;
    private long _passed;
    private int _disposed;

    public Option<ContentDigest> VerifiedDigest => _phase is Phase.Verified { Digest: var verified } ? Some(verified) : None;

    public ContentDigest Digest
        => (_phase, Volatile.Read(ref _disposed)) switch {
            (Phase.Verified { Digest: var verified }, _) => verified,
            (Phase.Faulted { Cause: var cause }, _) => throw new InvalidOperationException("Digest verification failed", cause.ToException()),
            (Phase.Idle or Phase.Reading or Phase.Drained or Phase.Writing, 0) => Current,
            (Phase.Idle or Phase.Reading or Phase.Drained or Phase.Writing, not 0) => throw new ObjectDisposedException(nameof(DigestStream)),
        };

    public override bool CanRead => Volatile.Read(ref _disposed) is 0 && inner.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => Volatile.Read(ref _disposed) is 0 && _phase is not (Phase.Verified or Phase.Faulted) && inner.CanWrite;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _passed; set => throw new NotSupportedException(); }

    private ContentDigest Current => ContentDigest.Hashed(kind, _hash.Current());

    private Fault<DataReason> Incomplete
        => Fault.Of(DataReason.Corrupt, (Kind: kind, Passed: _passed, Completed: false), inner: _phase is Phase.Faulted { Cause: var cause } ? cause : None);

    public Fin<ContentDigest> Complete() {
        (Fin<ContentDigest> verdict, Phase next) = (_phase, Volatile.Read(ref _disposed)) switch {
            (Phase.Verified verified, _) => (verified.Digest, verified),
            (Phase.Faulted fault, _) => (Incomplete, fault),
            (Phase.Idle or Phase.Reading or Phase.Drained or Phase.Writing, 0) => Verify(),
            (Phase.Idle or Phase.Reading or Phase.Drained or Phase.Writing, not 0) => (Incomplete, _phase),
        };
        _phase = next;
        return verdict;

        (Fin<ContentDigest>, Phase) Verify()
            => (from size in Fault.Unless(!limit.Exists(held => held < 0 || _passed > held), DataReason.Invalid, (Limit: limit, Passed: _passed))
                from length in Fault.Unless(!expectedLength.Exists(held => held < 0 || _passed != held), DataReason.Corrupt, (ExpectedLength: expectedLength, Passed: _passed))
                from ended in Fault.Unless(!_phase.Unverified(CanWrite) || limit.Exists(held => _passed == held), DataReason.Corrupt,
                    (Kind: kind, Passed: _passed, VerifiedEof: false))
                let actual = Current
                from matched in Fault.Unless(!expected.Exists(target => target != actual), DataReason.Corrupt, (Expected: expected, Actual: actual))
                select actual)
            .Match<(Fin<ContentDigest>, Phase)>(Succ: static digest => (digest, new Phase.Verified(digest)), Fail: static error => (error, new Phase.Faulted(error)));
    }

    public IO<ContentDigest> Finish()
        => IO.lift(() => _phase.Flushes(CanWrite))
            .Bind(flushes => flushes ? IO.liftAsync(env => FlushAsync(env.Token).ToUnit()) : unitIO)
            .Bind(_ => IO.lift(Complete()));

    public override int Read(Span<byte> buffer) {
        Opened();
        _phase = _phase.Read;
        return Passed(Window(buffer.Length) switch {
            <= 0 => 0,
            var allowed => Watched(static (stream, slice) => stream.Read(slice), buffer[..allowed]),
        }, buffer);
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        Opened();
        cancellationToken.ThrowIfCancellationRequested();
        _phase = _phase.Read;
        return Passed(Window(buffer.Length) switch {
            <= 0 => 0,
            var allowed => await WatchedAsync(static (stream, slice, token) => stream.ReadAsync(slice, token), buffer[..allowed], cancellationToken).ConfigureAwait(false),
        }, buffer.Span);
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Write(ReadOnlySpan<byte> buffer) {
        Admitted(buffer.Length);
        _phase = _phase.Wrote;
        _ = Watched(static (stream, chunk) => {
            stream.Write(chunk);
            return unit;
        }, buffer);
        _ = Appended(buffer);
    }

    public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        Admitted(buffer.Length);
        _phase = _phase.Wrote;
        _ = await WatchedAsync(static async (stream, chunk, token) => {
            await stream.WriteAsync(chunk, token).ConfigureAwait(false);
            return unit;
        }, buffer, cancellationToken).ConfigureAwait(false);
        _ = Appended(buffer.Span);
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() {
        Opened();
        _ = Watched(static (stream, _) => {
            stream.Flush();
            return unit;
        }, unit);
    }

    public override Task FlushAsync(CancellationToken cancellationToken) {
        Opened();
        return WatchedAsync(static async (stream, _, token) => {
            await stream.FlushAsync(token).ConfigureAwait(false);
            return unit;
        }, unit, cancellationToken).AsTask();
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

    private void Opened() {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
        _ = _phase is Phase.Faulted ? Incomplete.Throw<LanguageExt.Unit>() : unit;
    }

    private int Window(int requested)
        => _phase is Phase.Verified ? 0 : limit.Map(held => held <= _passed ? 0 : (int)long.Min(held - _passed, requested)).IfNone(requested);

    private void Admitted(int count) {
        Opened();
        _ = (_phase, limit.Exists(held => held < _passed || held - _passed < count)) switch {
            (Phase.Verified, _) => throw new InvalidOperationException("Digest has already been verified"),
            (Phase.Idle or Phase.Reading or Phase.Drained or Phase.Writing or Phase.Faulted, true)
                => Fault.Of(DataReason.Invalid, (Limit: limit, Passed: _passed, Count: count)).Throw<LanguageExt.Unit>(),
            (Phase.Idle or Phase.Reading or Phase.Drained or Phase.Writing or Phase.Faulted, false) => unit,
        };
    }

    private int Passed(int count, ReadOnlySpan<byte> buffer)
        => (count is 0 ? 0 : Appended(buffer[..count]), buffer.IsEmpty) switch {
            (var read, false) when read is 0 || limit.Exists(held => _passed == held) => Ended(read),
            (var read, _) => read,
        };

    private int Ended(int read) {
        _phase = _phase.Ended;
        _ = Complete().ThrowIfFail();
        return read;
    }

    private int Appended(ReadOnlySpan<byte> data) {
        _hash.Append(data);
        _passed += data.Length;
        return data.Length;
    }

    private TResult Watched<TBuffer, TResult>(Func<Stream, TBuffer, TResult> operation, TBuffer buffer) where TBuffer : allows ref struct {
        try {
            return operation(inner, buffer);
        } catch (Exception cause) {
            _phase = new Phase.Faulted(Error.New(cause));
            throw;
        }
    }

    private async ValueTask<TResult> WatchedAsync<TBuffer, TResult>(Func<Stream, TBuffer, CancellationToken, ValueTask<TResult>> operation, TBuffer buffer, CancellationToken token) {
        try {
            return await operation(inner, buffer, token).ConfigureAwait(false);
        } catch (Exception cause) {
            _phase = new Phase.Faulted(Error.New(cause));
            throw;
        }
    }

    private closed record Phase {
        internal sealed record Idle : Phase {
            internal static Idle Instance { get; } = new();
        }

        internal sealed record Reading : Phase {
            internal static Reading Instance { get; } = new();
        }

        internal sealed record Drained : Phase {
            internal static Drained Instance { get; } = new();
        }

        internal sealed record Writing : Phase {
            internal static Writing Instance { get; } = new();
        }

        internal sealed record Verified(ContentDigest Digest) : Phase;

        internal sealed record Faulted(Error Cause) : Phase;

        internal Phase Read
            => this switch {
                Idle => Reading.Instance,
                Reading or Drained or Writing or Verified or Faulted => this,
            };

        internal Phase Wrote
            => this switch {
                Idle or Reading => Writing.Instance,
                Drained or Writing or Verified or Faulted => this,
            };

        internal Phase Ended
            => this switch {
                Idle or Reading => Drained.Instance,
                Drained or Writing or Verified or Faulted => this,
            };

        internal bool Unverified(bool writable)
            => this switch {
                Reading => true,
                Idle => !writable,
                Drained or Writing or Verified or Faulted => false,
            };

        internal bool Flushes(bool writable)
            => this switch {
                Writing => true,
                Idle => writable,
                Reading or Drained or Verified or Faulted => false,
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
