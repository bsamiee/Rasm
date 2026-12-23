namespace Rasm.Storage.Digests;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class DigestStream(
    Stream inner,
    DigestKind kind,
    Option<long> limit = default,
    Option<ContentDigest> expected = default,
    bool leaveOpen = false,
    Option<long> expectedLength = default) : Stream {
    private enum Transfer {
        Idle,
        Reading,
        Ended,
        Writing,
    }

    private readonly (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, IDisposable Release) _hash = kind.Start();

    private Transfer _transfer;
    private Fin<ContentDigest>? _result;
    private long _count;
    private int _disposed;

    public Option<ContentDigest> VerifiedDigest => _result is Fin<ContentDigest>.Succ(var digest) ? Some(digest) : None;

    public ContentDigest Digest => _result switch {
        Fin<ContentDigest>.Succ(var digest) => digest,
        Fin<ContentDigest>.Fail(var cause) => throw new InvalidOperationException("Digest verification failed", cause.ToException()),
        _ when Volatile.Read(ref _disposed) is 0 => Current,
        _ => throw new ObjectDisposedException(nameof(DigestStream)),
    };

    public override bool CanRead => Volatile.Read(ref _disposed) is 0 && _transfer is not Transfer.Writing && inner.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => Volatile.Read(ref _disposed) is 0 && _result is null && _transfer is Transfer.Idle or Transfer.Writing && inner.CanWrite;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _count; set => throw new NotSupportedException(); }

    private ContentDigest Current => ContentDigest.Hashed(kind, _hash.Current());

    internal static DigestStream Verifying(Stream source, ContentDigest digest, long length)
        => new(source, digest.Kind, expected: digest, leaveOpen: true, expectedLength: length);

    internal IO<ContentDigest> Drain() => IO.liftAsync(env => CopyToAsync(Null, env.Token).ToUnit()).Bind(_ => IO.lift(Complete));

    public Fin<ContentDigest> Complete()
        => _result ?? (Volatile.Read(ref _disposed) is not 0
            ? Incomplete()
            : _result = from cap in Fault.Unless(!limit.Exists(held => held < 0 || _count > held), StorageReason.Invalid, (Limit: limit, Passed: _count))
                        from size in Fault.Unless(expectedLength.ForAll(length => length == _count), StorageReason.Corrupt, (ExpectedLength: expectedLength, Passed: _count))
                        from end in guard<Error>(_transfer is Transfer.Ended or Transfer.Writing || (_transfer is Transfer.Idle && !inner.CanRead && inner.CanWrite)
                            || limit.Exists(held => held == _count), Incomplete)
                        let actual = Current
                        from matched in Fault.Unless(expected.ForAll(digest => digest == actual), StorageReason.Corrupt, (Expected: expected, Actual: actual))
                        select actual);

    private Fault<StorageReason> Incomplete()
        => Fault.Of(StorageReason.Corrupt, (Kind: kind, Passed: _count, Completed: false));

    public IO<ContentDigest> Finish()
        => IO.lift(() => _result is null && (_transfer is Transfer.Writing || (_transfer is Transfer.Idle && !inner.CanRead && inner.CanWrite)))
            .Bind(write => write ? IO.liftAsync(env => FlushAsync(env.Token).ToUnit()) : unitIO)
            .Bind(_ => IO.lift(Complete));

    public override int Read(Span<byte> buffer)
        => Observed(Readable(buffer.Length) is > 0 and var count
            ? Attempt(static (stream, slice) => stream.Read(slice), buffer[..count])
            : 0, buffer);

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        int count = Readable(buffer.Length);
        Cancelled(cancellationToken);
        return Observed(count > 0
            ? await AttemptAsync(static (stream, slice, token) => stream.ReadAsync(slice, token), buffer[..count], cancellationToken).ConfigureAwait(false)
            : 0, buffer.Span);
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    private int Readable(int count) {
        Opened();
        _ = _transfer is Transfer.Writing ? throw new NotSupportedException() : unit;
        _transfer = count > 0 && _transfer is Transfer.Idle ? Transfer.Reading : _transfer;
        long prefix = limit.Map(held => held <= _count ? 0 : held - _count).IfNone(long.MaxValue);
        long exact = expectedLength.Map(held => held <= _count ? 1 : held - _count).IfNone(long.MaxValue);
        return _result is null ? (int)long.Min(count, long.Min(prefix, exact)) : 0;
    }

    private int Observed(int count, ReadOnlySpan<byte> buffer) {
        Add(buffer[..count]);
        return (!buffer.IsEmpty && (count is 0 || limit.Exists(held => _count == held) || expectedLength.Exists(held => _count > held))) switch {
            true when _result is null => Ended(count),
            _ => count,
        };
    }

    private int Ended(int count) {
        _transfer = Transfer.Ended;
        _ = Complete().ThrowIfFail();
        return count;
    }

    public override void Write(ReadOnlySpan<byte> buffer) {
        Writable(buffer.Length);
        _ = Attempt(static (stream, chunk) => {
            stream.Write(chunk);
            return unit;
        }, buffer);
        Add(buffer);
    }

    public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        Writable(buffer.Length);
        Cancelled(cancellationToken);
        _ = await AttemptAsync(static async (stream, chunk, token) => {
            await stream.WriteAsync(chunk, token).ConfigureAwait(false);
            return unit;
        }, buffer, cancellationToken).ConfigureAwait(false);
        Add(buffer.Span);
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    private void Writable(int count) {
        Opened();
        _ = (_result, _transfer, limit.Exists(held => held < _count || held - _count < count)) switch {
            (not null, _, _) => throw new InvalidOperationException("Digest has already been verified"),
            (_, Transfer.Reading or Transfer.Ended, _) => throw new NotSupportedException(),
            (_, _, true) => Fault.Of(StorageReason.Invalid, (Limit: limit, Passed: _count, Count: count)).Throw<Unit>(),
            _ => unit,
        };
        _transfer = Transfer.Writing;
    }

    public override void Flush() {
        Opened();
        _ = Attempt(static (stream, _) => {
            stream.Flush();
            return unit;
        }, unit);
    }

    public override Task FlushAsync(CancellationToken cancellationToken) {
        Opened();
        return AttemptAsync(static async (stream, _, token) => {
            await stream.FlushAsync(token).ConfigureAwait(false);
            return unit;
        }, unit, cancellationToken).AsTask();
    }

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    private void Opened() {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) is not 0, this);
        _ = _result is Fin<ContentDigest>.Fail(var cause) ? cause.Throw<Unit>() : unit;
    }

    private void Cancelled(CancellationToken token) {
        if (token.IsCancellationRequested && _result is null) {
            _result = Errors.Cancelled;
            token.ThrowIfCancellationRequested();
        }
    }

    private void Add(ReadOnlySpan<byte> data) {
        _hash.Append(data);
        _count += data.Length;
    }

    private TResult Attempt<TBuffer, TResult>(Func<Stream, TBuffer, TResult> operation, TBuffer buffer) where TBuffer : allows ref struct {
        try {
            return operation(inner, buffer);
        } catch (Exception cause) {
            Failed(cause);
            throw;
        }
    }

    private async ValueTask<TResult> AttemptAsync<TBuffer, TResult>(Func<Stream, TBuffer, CancellationToken, ValueTask<TResult>> operation, TBuffer buffer, CancellationToken token) {
        try {
            return await operation(inner, buffer, token).ConfigureAwait(false);
        } catch (Exception cause) {
            Failed(cause);
            throw;
        }
    }

    private void Failed(Exception cause) {
        Error error = Error.New(cause);
        _result ??= StorageReason.IsCancelled(error) || StorageReason.Any(error, static _ => true)
            ? error
            : Fault.Of(StorageReason.Corrupt, (Kind: kind, Passed: _count), inner: error);
    }

    public override async ValueTask DisposeAsync() {
        using IDisposable? release = Release();
        await (release is null || leaveOpen ? Null : inner).DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) {
        using IDisposable? release = disposing ? Release() : null;
        using Stream owned = release is null || leaveOpen ? Null : inner;
        base.Dispose(disposing);
    }

    private IDisposable? Release() => Interlocked.Exchange(ref _disposed, 1) is 0 ? _hash.Release : null;
}
