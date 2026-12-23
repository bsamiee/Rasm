namespace Rasm.S3.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ObjectStream(IDisposable response, Stream content, string key, long length, Action? release) : Stream {
    private IDisposable? _response = response;
    private long _remaining = length;

    public override bool CanRead => _response is not null && content.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length { get; } = length;

    public override long Position { get => Length - _remaining; set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) {
        try {
            return buffer.IsEmpty ? 0 : Consumed(content.Read(buffer));
        } catch (Exception thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        try {
            return buffer.IsEmpty ? 0 : Consumed(await content.ReadAsync(buffer, cancellationToken).ConfigureAwait(false));
        } catch (Exception thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    private int Consumed(int count) {
        _remaining = (count, _remaining) switch {
            (0, not 0) => Fault.Of(StorageReason.Corrupt, (Key: key, Expected: Length, Actual: Position)).Throw<long>(),
            (var read, var remaining) when read > remaining => Fault.Of(StorageReason.Corrupt, (Key: key, Expected: Length, Actual: Position + read)).Throw<long>(),
            (var read, var remaining) => remaining - read,
        };
        return count;
    }

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing) {
        IDisposable? owned = disposing ? Interlocked.Exchange(ref _response, value: null) : null;
        try {
            owned?.Dispose();
        } finally {
            (owned is null ? null : release)?.Invoke();
            base.Dispose(disposing);
        }
    }
}
