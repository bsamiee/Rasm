using NodaTime;
using Rasm.Traversals;

namespace Rasm.Data.Files;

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
    public Operation<bool> Confirm()
        => new(Replay.Idempotent, (target, scope, _) => target switch {
            FolderInterpreter folder => folder.ConfirmBlob(this),
            _ => from supported in Blob.Streaming(target, scope, None)
                 from head in target.HeadBlob(Key)
                 from read in target.ReadBlob(Key, new BlobRead.Full())
                 select head.Flatten().Bind(found => found.Match(
                     None: static () => IO.pure(value: false),
                     Some: meta => meta.ByteCount != ByteCount
                         ? IO.pure(value: false)
                         : Revision.Exists(expected => meta.Revision == expected) && meta.Digest == Some(Digest)
                             ? IO.pure(value: true)
                             : read.Flatten().Using(
                                 opened => opened.Match(
                                     None: static () => IO.pure(value: false),
                                     Some: held => held.Meta.ByteCount != ByteCount ? IO.pure(value: false) : VerifyBytes(held.Content)),
                                 static opened => opened.Traverse(static held => IO.liftVAsync(() => held.Content.DisposeAsync().ToUnit())).As().Map(static _ => unit)))).Map(IO.pure),
        });

    internal IO<bool> VerifyBytes(Stream content)
        => IO.lift(() => new DigestStream(content, Digest.Kind,
                limit: ByteCount < long.MaxValue ? Some(ByteCount + 1) : None,
                expectedLength: ByteCount,
                leaveOpen: true))
            .Using(hashing => IO.liftAsync(env => hashing.CopyToAsync(Stream.Null, env.Token).ToUnit())
                .Bind(_ => IO.lift(hashing.Complete()))
                .Map(actual => actual == Digest)
                | @catch(static error => DataReason.Corrupt.IsCauseOf(error) || DataReason.Invalid.IsCauseOf(error), static _ => IO.pure(value: false)));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class BlobStream(Stream content, long length = long.MaxValue, Option<IO<Unit>> cancel = default) : Stream {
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
        _ = await when(Interlocked.Exchange(ref _disposed, 1) is 0, cancel.IfNone(IO.pure(unit))
            .Ensuring(IO.liftVAsync(() => content.DisposeAsync().ToUnit()))).As().RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override void Dispose(bool disposing) {
        _ = disposing && Interlocked.Exchange(ref _disposed, 1) is 0 ? cancel.IfNone(IO.pure(unit)).Ensuring(IO.lift(content.Dispose)).Run() : unit;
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
            from valid in Fault.Unless(
                read.ForAll(static held => held is not BlobRead.Range range || (range.Offset >= 0 && range.Length.ForAll(static count => count > 0))),
                DataReason.RangeNotSatisfiable,
                (Key: key, Read: read))
            let chosen = read.IfNone(static () => new BlobRead.Full())
            from plan in target.ReadBlob(key, chosen)
            select IO.pure(plan.Flatten().Using(
                found => found.Traverse(held =>
                    from value in consume(held.Meta, held.Content)
                    from verified in when(chosen is BlobRead.Verified,
                        IO.liftAsync(env => held.Content.CopyToAsync(Stream.Null, env.Token).ToUnit())
                            .Bind(_ => held.Content is DigestStream digest ? IO.lift(digest.Complete()).Map(static _ => unit) : unitIO)).As()
                    select value).As(),
                static found => found.Traverse(static held => IO.liftVAsync(() => held.Content.DisposeAsync().ToUnit())).As().Map(static _ => unit))));

    public static Operation<WriteOutcome<FileReceipt>> Write(BlobTarget target, BlobSource source, Option<BlobHeaders> headers = default, Option<Precondition> when = default)
        => new(
            (source, when.IsNone) switch {
                (BlobSource.Writer, _) => Replay.Once,
                (_, true) => Replay.Idempotent,
                (_, false) => Replay.Atomic,
            },
            (store, scope, _) =>
                from writable in Scope.Writable(scope)
                from valid in Fault.Unless(target is not BlobTarget.ContentAddressed || when.IsNone, DataReason.Invalid, (Target: target, When: when))
                from allowed in Precondition.Revisioned(when)
                from matching in Precondition.MatchingAllowed(store, scope, when)
                from supported in Streaming(store, scope, Some(source))
                from plan in store.WriteBlob(target, source, headers.IfNone(static () => new BlobHeaders()), when)
                select plan);

    public static Operation<bool> Delete(string key, Option<Precondition> when = default) => Precondition.Delete(when, target => target.DeleteBlob(key, when));

    public static Operation<Seq<BlobMeta>> List(Option<Page> page = default) => Page.Listed(page, static (target, stated) => target.ListBlobs(stated));

    public static Operation<Uri> Presign(string key, PresignMethod method, NodaTime.Duration expiry)
        => Fault.Unless(expiry > NodaTime.Duration.Zero, DataReason.Invalid, (Key: key, Expiry: expiry)).Reading((target, _) => target.PresignBlob(key, method, expiry));

    internal static Fin<Unit> Streaming(StoreInterpreter target, Option<Scope> scope, Option<BlobSource> source)
        => Fault.Unless(
            scope.IsNone || source.Exists(static held => held is BlobSource.Bytes or BlobSource.Stored)
                || (scope.Exists(static held => held is Scope.Batch) && target.Capabilities.HasFlag(StoreCapabilities.BatchStreams)),
            DataReason.Unsupported,
            (Engine: target.GetType(), Scope: scope));
}
