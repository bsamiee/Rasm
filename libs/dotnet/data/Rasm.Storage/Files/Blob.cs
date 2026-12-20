using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PresignMethod {
    Get,
    Put,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record BlobHeaders(Option<string> ContentType = default, Option<string> ContentEncoding = default, Map<string, string> Metadata = default) {
    public BlobHeaders Over(BlobHeaders fallback) {
        FrozenSet<string> replaced = Metadata.Keys.ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        return new(
            ContentType | fallback.ContentType,
            ContentEncoding | fallback.ContentEncoding,
            fallback.Metadata.Filter((name, _) => !replaced.Contains(name)).AddOrUpdateRange(Metadata.Pairs));
    }
}

public sealed record BlobMeta(string Key, long ByteCount, Option<ContentDigest> Digest, Revision Revision, Instant UpdatedAt, BlobHeaders Headers);

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BlobRead {
    public sealed record Full : BlobRead;

    public sealed record Verified : BlobRead;

    public sealed record Range(long Offset, Option<long> Length = default) : BlobRead;

    public Fin<Unit> Validate(string key)
        => Fault.Unless(this is not Range slice || (slice.Offset >= 0 && slice.Length.ForAll(static count => count > 0)), StorageReason.RangeNotSatisfiable, (Key: key, Read: this));

    public IO<Option<T>> Use<T>(IO<Option<(BlobMeta Meta, Stream Content)>> open, Func<BlobMeta, Stream, IO<T>> consume)
        => open.Using(found => found.Traverse(held => this is Verified
                    ? IO.lift(held.Meta.Digest.ToFin(Fault.Of(StorageReason.Unreadable, held.Meta.Key)))
                        .Bind(expected => IO.lift(() => DigestStream.Verifying(held.Content, expected, held.Meta.ByteCount))
                            .Using(verified => consume(held.Meta, verified) >> verified.Drain().Map(static _ => unit)))
                    : consume(held.Meta, held.Content))
                .As(),
            static found => found.Traverse(static held => IO.liftVAsync(() => held.Content.DisposeAsync().ToUnit())).As().Map(static _ => unit));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BlobTarget {
    public sealed record Named(string Key) : BlobTarget;

    public sealed record ContentAddressed(string Prefix, DigestKind Digest) : BlobTarget;
}

public closed record BlobSource {
    public sealed record Bytes(ReadOnlyMemory<byte> Data) : BlobSource;

    public sealed record Writer(Func<Stream, IO<Unit>> Encode) : BlobSource;

    public sealed record File(FilePath Path) : BlobSource;

    public sealed record Stored(string Key) : BlobSource;
}

public sealed record FileReceipt(string Key, long ByteCount, ContentDigest Digest, Option<(ulong VolumeId, ulong FileId)> FileId = default,
    Option<Revision> Revision = default) {
    public Option<BlobHeaders> Headers { get; init; }

    public Operation<bool> Confirm()
        => new(Replay.Idempotent, (target, scope, _) => target switch {
            FolderInterpreter folder => folder.ConfirmBlob(this),
            _ => from supported in Blob.Streaming(target, scope, None)
                 from head in target.HeadBlob(Key)
                 from read in target.ReadBlob(Key, new BlobRead.Full())
                 select head.Flatten().Bind(found => found.Match(
                     Some: meta => meta.ByteCount != ByteCount
                         ? IO.pure(value: false)
                         : Revision.Exists(expected => meta.Revision == expected) && meta.Digest == Some(Digest)
                             ? IO.pure(value: true)
                             : new BlobRead.Full().Use(read.Flatten(), (opened, content) => opened.ByteCount != ByteCount ? IO.pure(value: false) : VerifyBytes(content))
                                 .Map(static opened => opened.IfNone(noneValue: false)),
                     None: static () => IO.pure(value: false))).Map(IO.pure),
        });

    internal IO<bool> VerifyBytes(Stream content)
        => IO.lift(() => new DigestStream(content, Digest.Kind,
                limit: ByteCount < long.MaxValue ? Some(ByteCount + 1) : None,
                leaveOpen: true,
                expectedLength: ByteCount))
            .Using(hashing => hashing.Drain().Map(actual => actual == Digest)
                | @catch(static error => StorageReason.Corrupt.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error), static _ => IO.pure(value: false)));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RangeStream(Stream content, long length) : Stream {
    private long _remaining = length;
    private int _disposed;

    public override bool CanRead => content.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) => _remaining is 0 ? 0 : Consumed(content.Read(buffer[..(int)long.Min(_remaining, buffer.Length)]));

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        => _remaining is 0 ? 0 : Consumed(await content.ReadAsync(buffer[..(int)long.Min(_remaining, buffer.Length)], cancellationToken).ConfigureAwait(false));

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override async ValueTask DisposeAsync() {
        await (Interlocked.Exchange(ref _disposed, 1) is 0 ? content : Null).DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) {
        using Stream owned = disposing && Interlocked.Exchange(ref _disposed, 1) is 0 ? content : Null;
        base.Dispose(disposing);
    }

    private int Consumed(int read) {
        _remaining -= read;
        return read;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blob {
    public static Operation<Option<BlobMeta>> Head(string key) => new(Replay.Idempotent, (target, _, _) => target.HeadBlob(key));

    public static Operation<Option<T>> Read<T>(string key, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default)
        => new(Replay.Once, (target, scope, _) =>
            from supported in Streaming(target, scope, None)
            let chosen = read.IfNone(static () => new BlobRead.Full())
            from valid in chosen.Validate(key)
            from plan in target.ReadBlob(key, chosen)
            select IO.pure(chosen.Use(plan.Flatten(), consume)));

    public static Operation<WriteOutcome<FileReceipt>> Write(BlobTarget target, BlobSource source, Option<BlobHeaders> headers = default, Option<Precondition> when = default)
        => new(
            (source, when.IsNone) switch {
                (BlobSource.Writer, _) => Replay.Once,
                (_, true) => Replay.Idempotent,
                (_, false) => Replay.Atomic,
            },
            (store, scope, _) =>
                from writable in Scope.Writable(scope)
                from valid in Fault.Unless(target is not BlobTarget.ContentAddressed || when.IsNone, StorageReason.Invalid, (Target: target, When: when))
                from allowed in Precondition.Revisioned(when)
                from matching in Precondition.MatchingAllowed(store, scope, when)
                from supported in Streaming(store, scope, Some(source))
                from plan in store.WriteBlob(target, source, headers.IfNone(static () => new BlobHeaders()), when)
                select plan);

    public static Operation<bool> Delete(string key, Option<Precondition> when = default) => Precondition.Delete(when, target => target.DeleteBlob(key, when));

    public static Operation<Seq<BlobMeta>> List(Option<Page> page = default) => Page.Listed(page, static (target, stated) => target.ListBlobs(stated));

    public static Operation<Uri> Presign(string key, PresignMethod method, NodaTime.Duration expiry)
        => Fault.Unless(expiry > NodaTime.Duration.Zero, StorageReason.Invalid, (Key: key, Expiry: expiry)).Reading((target, _) => target.PresignBlob(key, method, expiry));

    internal static Fin<Unit> Streaming(StoreInterpreter target, Option<Scope> scope, Option<BlobSource> source)
        => Fault.Unless(
            scope.IsNone || source.Exists(static held => held is BlobSource.Bytes or BlobSource.Stored)
                || (scope.Exists(static held => held is Scope.Batch) && target.Capabilities.HasFlag(StoreCapabilities.BatchStreams)),
            StorageReason.Unsupported,
            (Engine: target.GetType(), Scope: scope));
}
