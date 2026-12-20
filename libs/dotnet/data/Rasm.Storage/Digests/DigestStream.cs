namespace Rasm.Storage.Digests;

public sealed class DigestStream(
    Stream inner,
    DigestKind kind,
    Option<long> limit = default,
    Option<ContentDigest> expected = default,
    bool leaveOpen = false,
    Option<long> expectedLength = default) : Stream {
    private readonly (Action<ReadOnlySpan<byte>> Append, Func<byte[]> Current, IDisposable Release) _hash = kind.Start();

    private Phase _phase = Phase.Active.Idle;
    private long _passed;
    private int _disposed;

    public Option<ContentDigest> VerifiedDigest => _phase is Phase.Verified { Digest: var verified } ? Some(verified) : None;

    public ContentDigest Digest
        => (_phase, Volatile.Read(ref _disposed)) switch {
            (Phase.Verified { Digest: var verified }, _) => verified,
            (Phase.Faulted { Cause: var cause }, _) => throw new InvalidOperationException("Digest verification failed", cause.ToException()),
            (Phase.Active, 0) => Current,
            (Phase.Active, not 0) => throw new ObjectDisposedException(nameof(DigestStream)),
        };

    public override bool CanRead => Volatile.Read(ref _disposed) is 0 && _phase is not Phase.Active { Mode: Transfer.Writing } && inner.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => Volatile.Read(ref _disposed) is 0 && _phase is Phase.Active { Mode: Transfer.Idle or Transfer.Writing } && inner.CanWrite;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _passed; set => throw new NotSupportedException(); }

    private ContentDigest Current => ContentDigest.Hashed(kind, _hash.Current());

    private Fault<StorageReason> Incomplete
        => Fault.Of(StorageReason.Corrupt, (Kind: kind, Passed: _passed, Completed: false), inner: _phase is Phase.Faulted { Cause: var cause } ? cause : None);

    internal static DigestStream Verifying(Stream source, ContentDigest digest, long length)
        => new(source, digest.Kind, length < long.MaxValue ? Some(length + 1) : None, digest, leaveOpen: true, expectedLength: length);

    internal IO<ContentDigest> Drain() => IO.liftAsync(env => CopyToAsync(Null, env.Token).ToUnit()).Bind(_ => IO.lift(Complete));

    public Fin<ContentDigest> Complete() {
        (Fin<ContentDigest> verdict, Phase next) = (_phase, Volatile.Read(ref _disposed)) switch {
            (Phase.Verified verified, _) => (verified.Digest, verified),
            (Phase.Faulted fault, _) => (
                StorageReason.IsCancelled(fault.Cause) || StorageReason.Any(fault.Cause, static _ => true) ? fault.Cause : Incomplete,
                fault),
            (Phase.Active { Mode: var mode }, 0) => Verify(mode),
            (Phase.Active active, not 0) => (Incomplete, active),
        };
        _phase = next;
        return verdict;

        (Fin<ContentDigest>, Phase) Verify(Transfer mode)
            => (from size in Fault.Unless(!limit.Exists(held => held < 0 || _passed > held), StorageReason.Invalid, (Limit: limit, Passed: _passed))
                from length in Fault.Unless(!expectedLength.Exists(held => held < 0 || _passed != held), StorageReason.Corrupt, (ExpectedLength: expectedLength, Passed: _passed))
                from ended in Fault.Unless(
                    mode is Transfer.Drained or Transfer.Writing || (mode is Transfer.Idle && !inner.CanRead && inner.CanWrite) || limit.Exists(held => _passed == held),
                    StorageReason.Corrupt,
                    (Kind: kind, Passed: _passed, VerifiedEof: false))
                let actual = Current
                from matched in Fault.Unless(!expected.Exists(target => target != actual), StorageReason.Corrupt, (Expected: expected, Actual: actual))
                select actual)
            .Match<(Fin<ContentDigest>, Phase)>(Succ: static digest => (digest, new Phase.Verified(digest)), Fail: static error => (error, new Phase.Faulted(error)));
    }

    public IO<ContentDigest> Finish()
        => IO.lift(() => _phase is Phase.Active { Mode: Transfer.Writing } || (_phase is Phase.Active { Mode: Transfer.Idle } && !inner.CanRead && inner.CanWrite))
            .Bind(flushes => flushes ? IO.liftAsync(env => FlushAsync(env.Token).ToUnit()) : unitIO)
            .Bind(_ => IO.lift(Complete()));

    public override int Read(Span<byte> buffer) {
        Reading(buffer.IsEmpty);
        return Passed(Window(buffer.Length) switch {
            <= 0 => 0,
            var allowed => Watched(static (stream, slice) => stream.Read(slice), buffer[..allowed]),
        }, buffer);
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        Reading(buffer.IsEmpty);
        if (cancellationToken.IsCancellationRequested) {
            _phase = new Phase.Faulted(Errors.Cancelled);
            cancellationToken.ThrowIfCancellationRequested();
        }

        return Passed(Window(buffer.Length) switch {
            <= 0 => 0,
            var allowed => await WatchedAsync(static (stream, slice, token) => stream.ReadAsync(slice, token), buffer[..allowed], cancellationToken).ConfigureAwait(false),
        }, buffer.Span);
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Write(ReadOnlySpan<byte> buffer) {
        Admitted(buffer.Length);
        _phase = Phase.Active.Writing;
        _ = Watched(static (stream, chunk) => {
            stream.Write(chunk);
            return unit;
        }, buffer);
        _ = Appended(buffer);
    }

    public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        Admitted(buffer.Length);
        _phase = Phase.Active.Writing;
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
        _ = _phase is Phase.Faulted ? Incomplete.Throw<Unit>() : unit;
    }

    private int Window(int requested)
        => _phase is Phase.Verified ? 0 : limit.Map(held => held <= _passed ? 0 : (int)long.Min(held - _passed, requested)).IfNone(requested);

    private void Reading(bool empty) {
        Opened();
        _phase = _phase switch {
            Phase.Active { Mode: Transfer.Writing } => throw new NotSupportedException(),
            Phase.Active { Mode: Transfer.Idle } when !empty => Phase.Active.Reading,
            Phase.Active or Phase.Verified or Phase.Faulted => _phase,
        };
    }

    private void Admitted(int count) {
        Opened();
        _ = (_phase, limit.Exists(held => held < _passed || held - _passed < count)) switch {
            (Phase.Verified, _) => throw new InvalidOperationException("Digest has already been verified"),
            (Phase.Active { Mode: Transfer.Reading or Transfer.Drained }, _) => throw new NotSupportedException(),
            (_, true) => Fault.Of(StorageReason.Invalid, (Limit: limit, Passed: _passed, Count: count)).Throw<Unit>(),
            (_, false) => unit,
        };
    }

    private int Passed(int count, ReadOnlySpan<byte> buffer)
        => (count is 0 ? 0 : Appended(buffer[..count]), buffer.IsEmpty) switch {
            (var read, false) when read is 0 || limit.Exists(held => _passed == held) => Ended(read),
            (var read, _) => read,
        };

    private int Ended(int read) {
        _phase = _phase is Phase.Active { Mode: Transfer.Idle or Transfer.Reading } ? Phase.Active.Drained : _phase;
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

    private enum Transfer {
        Idle,
        Reading,
        Drained,
        Writing,
    }

    private closed record Phase {
        internal sealed record Active(Transfer Mode) : Phase {
            internal static Active Idle { get; } = new(Transfer.Idle);

            internal static Active Reading { get; } = new(Transfer.Reading);

            internal static Active Drained { get; } = new(Transfer.Drained);

            internal static Active Writing { get; } = new(Transfer.Writing);
        }

        internal sealed record Verified(ContentDigest Digest) : Phase;

        internal sealed record Faulted(Error Cause) : Phase;

    }
}
