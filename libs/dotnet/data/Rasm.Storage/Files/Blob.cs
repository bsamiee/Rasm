using System.ComponentModel;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PresignMethod {
    Get,
    Put,
}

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
                            .Using(verified => consume(held.Meta, verified).Bind(value => verified.Drain().Map(_ => value))))
                    : consume(held.Meta, held.Content))
                .As(),
            static found => found.Traverse(static held => IO.liftVAsync(() => held.Content.DisposeAsync().ToUnit())).As().Map(static _ => unit));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BlobTarget {
    public sealed record Named(string Key) : BlobTarget;

    public sealed record ContentAddressed(string Prefix, DigestKind Digest) : BlobTarget;
}

public enum PathOutput {
    File,
    WithSiblings,
    RelativeToFolder,
}

public closed record BlobSource {
    public sealed record Bytes(ReadOnlyMemory<byte> Data) : BlobSource;

    public sealed record Writer(Func<Stream, IO<Unit>> Encode) : BlobSource;

    public sealed record File(FilePath Path) : BlobSource;

    public sealed record Stored(string Key) : BlobSource;

    public sealed record Input(Func<IO<Stream>> Open) : BlobSource;

    public sealed record PathWriter(Func<FilePath, IO<Unit>> Write, Option<FileExtension> Suffix = default) : BlobSource {
        public PathOutput Output { get; init; }
    }

    internal Fin<Unit> SingleFile => Fault.Unless(this is not PathWriter { Output: PathOutput.WithSiblings }, StorageReason.Unsupported, this);

    internal Fin<Func<Stream, IO<Unit>>> Encoder => this switch {
        Bytes bytes => Writing(bytes.Data),
        Writer writer => writer.Encode,
        File file => Copy(() => IO.lift(file.Path.OpenRead)),
        Input input => Copy(input.Open),
        Stored or PathWriter => Fault.Of(StorageReason.Unsupported, this),
    };

    internal IO<Unit> WriteTo(FilePath path, FileWriteMode mode, Durability durability)
        => FilePublication.Together([(path, this)], mode, durability);

    internal static Func<Stream, IO<Unit>> Writing(ReadOnlyMemory<byte> data) => stream => IO.liftAsync(env => stream.WriteAsync(data, env.Token).AsTask().ToUnit());

    internal static Func<Stream, IO<Unit>> Copy<T>(Func<IO<T>> open) where T : Stream
        => destination => open().Using(source => IO.liftAsync(env => source.CopyToAsync(destination, env.Token).ToUnit()));
}

public sealed record FileReceipt(string Key, long ByteCount, ContentDigest Digest, Option<(ulong VolumeId, ulong FileId)> FileId = default,
    Option<Revision> Revision = default) {
    public Option<BlobHeaders> Headers { get; init; }

    public Operation<bool> Confirm()
        => new(Replay.Idempotent, (target, scope, _) => target switch {
            FolderInterpreter folder => folder.ConfirmBlob(this),
            _ => from supported in Blob.Streaming(target, scope, None)
                 from head in target.HeadBlob(Key)
                 let full = new BlobRead.Full()
                 from read in target.ReadBlob(Key, full)
                 select Execution.Direct(head.Run().Bind(found => found.Match(
                     Some: meta => meta.ByteCount != ByteCount
                         ? IO.pure(value: false)
                         : Revision.Exists(expected => meta.Revision == expected) && meta.Digest == Some(Digest)
                             ? IO.pure(value: true)
                             : full.Use(read.Run(), (opened, content) => opened.ByteCount == ByteCount ? VerifyBytes(content) : IO.pure(value: false))
                                 .Map(static opened => opened.IfNone(noneValue: false)),
                     None: static () => IO.pure(value: false)))),
        });

    [Description("Receipts of the files that still hold what was written, one per file")]
    public static IO<Seq<FileReceipt>> Standing(Store store, Seq<FileReceipt> receipts)
        => receipts.Distinct().MapM(receipt => store.Run(receipt.Confirm()).Map(found => found ? Some(receipt) : None))
            .Map(static rows => toSeq(rows.Somes().DistinctBy(static receipt => receipt.Key, StringComparer.Ordinal)).Strict());

    internal IO<bool> VerifyBytes(Stream content)
        => ContentDigest.Compute(Digest.Kind, content, ByteCount).Map(actual => actual == Digest)
            | @catch(static error => StorageReason.Corrupt.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error), static _ => IO.pure(value: false));
}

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

    private int Consumed(int read) {
        _remaining -= read;
        return read;
    }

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blob {
    public static Operation<Option<BlobMeta>> Head(string key) => new(Replay.Idempotent, (target, _, _) => target.HeadBlob(key));

    public static Operation<Option<T>> Read<T>(string key, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default, Option<Revision> revision = default)
        => new(Replay.Once, (target, scope, _) =>
            from supported in Streaming(target, scope, None)
            let chosen = read.IfNone(static () => new BlobRead.Full())
            from valid in chosen.Validate(key)
            from plan in target.ReadBlob(key, chosen, revision)
            select Execution.Direct(chosen.Use(plan.Run(), consume)));

    public static Operation<WriteOutcome<FileReceipt>> Write(BlobTarget target, BlobSource source, Option<BlobHeaders> headers = default, Option<Precondition> when = default)
        => new(
            (source, target, when.IsSome) switch {
                (BlobSource.Bytes, BlobTarget.ContentAddressed, _) => Replay.Idempotent,
                (BlobSource.Bytes, BlobTarget.Named, true) => Replay.Atomic,
                _ => Replay.Once,
            },
            (store, scope, _) =>
                from writable in Scope.Writable(scope)
                from valid in Fault.Unless(target is not BlobTarget.ContentAddressed || when.IsNone, StorageReason.Invalid, (Target: target, When: when))
                from allowed in Precondition.Revisioned(when)
                from matching in Precondition.MatchingAllowed(store, scope, when)
                from plan in PlanWrite(store, scope, target, source, headers.IfNone(static () => new BlobHeaders()), when)
                select plan);

    internal static Fin<Execution<WriteOutcome<FileReceipt>>> PlanWrite(StoreInterpreter store, Option<Scope> scope, BlobTarget target,
        BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => Streaming(store, scope, Some(source)).Bind(_ => source.SingleFile).Bind(_ => store.WriteBlob(target,
            source switch {
                BlobSource.PathWriter native => new BlobSource.Writer(destination => CopyNative(target, native, destination)),
                BlobSource.Input input => new BlobSource.Writer(BlobSource.Copy(input.Open)),
                BlobSource.Bytes or BlobSource.Writer or BlobSource.File or BlobSource.Stored => source,
            }, headers, when));

    private static IO<Unit> CopyNative(BlobTarget target, BlobSource.PathWriter native, Stream destination)
        => IO.lift(() => FilePath.From(Path.Join(Path.GetTempPath(), target is BlobTarget.Named named ? Path.GetFileName(named.Key) : Path.GetRandomFileName())))
            .Bind(path => FileStage.Use(target, stage => stage.Write(path, native).Bind(staged => BlobSource.Copy(() => IO.lift(staged.OpenRead))(destination))));

    public static Operation<long> Scan(Page page, Func<BlobMeta, IO<bool>> continueAfter)
        => new(Replay.Once, (target, scope, _) =>
            from valid in page.Validated()
            from supported in Streaming(target, scope, None)
            from plan in target.ScanBlobs(valid, continueAfter)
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
