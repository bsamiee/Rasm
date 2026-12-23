using System.IO.Pipelines;

namespace Rasm.Storage.Remote;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class UploadStream(PipeWriter writer, RemoteLimits limits, CancellationToken transfer) : Stream {
    private long _position;
    private bool _disposed;
    private bool _sinkClosed;

    internal bool SinkClosed => Volatile.Read(ref _sinkClosed);

    public override bool CanRead => false;

    public override bool CanSeek => false;

    public override bool CanWrite => !_disposed;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _position; set => throw new NotSupportedException(); }

    public override void Flush() {
        ObjectDisposedException.ThrowIf(_disposed, this);
        transfer.ThrowIfCancellationRequested();
    }

    public override Task FlushAsync(CancellationToken cancellationToken)
        => (cancellationToken.IsCancellationRequested, transfer.IsCancellationRequested, _disposed) switch {
            (true, _, _) => Task.FromCanceled(cancellationToken),
            (_, true, _) => Task.FromCanceled(transfer),
            (_, _, true) => Task.FromException(new ObjectDisposedException(nameof(UploadStream))),
            _ => Task.CompletedTask,
        };

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) {
        using EnvIO env = EnvIO.New(token: transfer);
        _ = Written(buffer.AsMemory(offset, count)).Run(env);
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        using CancellationTokenSource? linked = cancellationToken.CanBeCanceled && cancellationToken != transfer
            ? CancellationTokenSource.CreateLinkedTokenSource(transfer, cancellationToken)
            : null;
        _ = await Written(buffer).RunAsync(linked?.Token ?? transfer).ConfigureAwait(false);
    }

    private IO<Unit> Written(ReadOnlyMemory<byte> buffer)
        => IO.lift(() => ObjectDisposedException.ThrowIf(_disposed, this))
            .Bind(_ => Frame.WriteChunks(buffer, writer, limits)
                .IfFail(error => {
                    if (!StorageReason.IsCancelled(error) && (error.HasException<IOException>() || error.HasException<HttpRequestException>()))
                        Volatile.Write(ref _sinkClosed, true);
                    return IO.fail<bool>(error);
                }))
            .Bind(open => IO.lift(() => {
                if (!open)
                    Volatile.Write(ref _sinkClosed, true);

                _position = open ? checked(_position + buffer.Length) : Fault.Of(StorageReason.Unavailable, typeof(UploadStream)).Throw<long>();
            }));

    protected override void Dispose(bool disposing) {
        _disposed |= disposing;
        base.Dispose(disposing);
    }
}

internal sealed class DownloadStream(Connection connection, Response response, string key, long length) : Stream {
    private long _remaining = length;
    private ReadOnlyMemory<byte> _pending;
    private bool _closed;
    private int _disposed;

    public override bool CanRead => Volatile.Read(ref _disposed) is 0;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length { get; } = length;

    public override long Position { get => Length - _remaining - _pending.Length; set => throw new NotSupportedException(); }

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count) => ReadInto(buffer.AsMemory(offset, count)).Run();

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        => ReadInto(buffer).RunAsync(cancellationToken);

    private IO<int> ReadInto(Memory<byte> destination)
        => IO.lift(() => ObjectDisposedException.ThrowIf(!CanRead, this)).Bind(_ => (destination.IsEmpty, _closed, _pending.IsEmpty) switch {
            (true, _, _) or (_, true, _) => IO.pure(0),
            (_, _, false) => IO.lift(() => Copy(destination)),
            _ => Frame.Read(response.Body, connection.Receiving).Bind(frame => frame switch {
                Frame.Chunk { Bytes: var bytes } when bytes.Length <= _remaining => IO.lift(() => {
                    _remaining -= bytes.Length;
                    _pending = bytes;
                    return Copy(destination);
                }),
                Frame.Closed { Refusals.IsEmpty: true } when _remaining is 0 => Frame.Ended(response.Body).Bind(_ => IO.lift(() => {
                    _closed = true;
                    return 0;
                })),
                Frame.Closed { Refusals.IsEmpty: true } or Frame.Chunk
                    => IO.fail<int>(Fault.Of(StorageReason.Corrupt, (Key: key, Remaining: _remaining))),
                _ => IO.lift(frame.Expect<Frame.Chunk>()).Map(static _ => 0),
            }).MapFail(connection.Refused),
        });

    private int Copy(Memory<byte> destination) {
        int count = int.Min(_pending.Length, destination.Length);
        _pending[..count].CopyTo(destination);
        _pending = _pending[count..];
        return count;
    }

    protected override void Dispose(bool disposing) {
        try {
            if (disposing && Interlocked.Exchange(ref _disposed, 1) is 0)
                response.Dispose();
        } finally {
            base.Dispose(disposing);
        }
    }
}
