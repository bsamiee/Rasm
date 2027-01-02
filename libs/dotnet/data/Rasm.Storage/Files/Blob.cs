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

public sealed record BlobRead(long Offset = 0L, Option<long> Length = default, bool Verified = false) {
    public bool IsPart => Offset > 0L || Length.IsSome;

    public Fin<Unit> Validate(string key)
        => Fault.Unless(Offset >= 0L && Length.ForAll(static count => count > 0L) && !(Verified && IsPart), StorageReason.RangeNotSatisfiable, (Key: key, Read: this));

    public IO<Option<T>> Use<T>(IO<Option<(BlobMeta Meta, Stream Content)>> open, Func<BlobMeta, Stream, IO<T>> consume)
        => open.Using(found => found.Traverse(held => Verified
                    ? IO.lift(held.Meta.Digest.ToFin(Fault.Of(StorageReason.Unreadable, held.Meta.Key)))
                        .Bind(expected => IO.lift(() => DigestStream.Verifying(held.Content, expected, held.Meta.ByteCount))
                            .Using(verified => consume(held.Meta, verified).Bind(value => verified.Drain().Map(_ => value))))
                    : consume(held.Meta, held.Content))
                .As(),
            static found => found.Traverse(static held => IO.liftVAsync(() => held.Content.DisposeAsync().ToUnit())).As().Map(static _ => unit));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BlobTarget {
    public sealed record Named(string Key) : BlobTarget {
        public DigestKind Digest { get; init; } = DigestKind.Xxh128;
    }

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

    public sealed record PathWriter(Func<FilePath, IO<Unit>> Write, Option<FileExtension> Suffix = default) : BlobSource {
        public PathOutput Output { get; init; }

        public IO<T> Use<T>(Func<FilePath, IO<T>> consume, Option<string> key = default)
            => from supported in IO.lift(SingleFile)
               from path in IO.lift(() => FilePath.From(Path.Join(Path.GetTempPath(), key.Map(static name => Path.GetFileName(name)).IfNone(Path.GetRandomFileName))))
               from result in FileStage.Use(this, stage => stage.Write(path, this).Bind(consume))
               select result;
    }

    internal Fin<Unit> SingleFile => Fault.Unless(this is not PathWriter { Output: PathOutput.WithSiblings }, StorageReason.Unsupported, this);

    internal Fin<Func<Stream, IO<Unit>>> Encoder(Option<string> key = default, Option<int> bufferSize = default) => this switch {
        Bytes bytes => Writing(bytes.Data),
        Writer writer => writer.Encode,
        File file => Copy(() => IO.lift(file.Path.OpenRead), bufferSize),
        PathWriter native => Fin.Succ<Func<Stream, IO<Unit>>>(destination => native.Use(staged => Copy(() => IO.lift(staged.OpenRead), bufferSize)(destination), key)),
        Stored => Fault.Of(StorageReason.Unsupported, this),
    };

    public static BlobSource Reading(Func<IO<Stream>> open) => new Writer(Copy(open));
    internal static Func<Stream, IO<Unit>> Writing(ReadOnlyMemory<byte> data) => stream => IO.liftAsync(env => stream.WriteAsync(data, env.Token).AsTask().ToUnit());

    internal static Func<Stream, IO<Unit>> Copy<T>(Func<IO<T>> open, Option<int> bufferSize = default) where T : Stream
        => destination => open().Using(source => IO.liftAsync(env => bufferSize.Match(
            Some: size => source.CopyToAsync(destination, size, env.Token),
            None: () => source.CopyToAsync(destination, env.Token)).ToUnit()));
}

public sealed record FileReceipt(string Key, long ByteCount, ContentDigest Digest, Option<(ulong VolumeId, ulong FileId)> FileId = default,
    Option<Revision> Revision = default) {
    public Option<BlobHeaders> Headers { get; init; }

    public Operation<bool> Confirm()
        => new(Replay.Idempotent, (target, scope, _) => target switch {
            FolderInterpreter folder => folder.ConfirmBlob(this),
            _ => from supported in Blob.Streaming(target, scope, None)
                 from head in target.HeadBlob(Key)
                 let full = new BlobRead()
                 from read in target.ReadBlob(Key, full)
                 select Execution.Direct(head.Run().Bind(found => found.Filter(meta => meta.ByteCount == ByteCount)
                     .Traverse(meta => Revision == Some(meta.Revision) && meta.Digest == Some(Digest)
                         ? IO.pure(value: true)
                         : full.Use(read.Run(), (opened, content) => opened.ByteCount == ByteCount ? VerifyBytes(content) : IO.pure(value: false))
                             .Map(static opened => opened.IfNone(noneValue: false))).As()).Map(static confirmed => confirmed.IfNone(noneValue: false))),
        });

    public static IO<Seq<FileReceipt>> Standing(Store store, Seq<FileReceipt> receipts)
        => receipts.Distinct().FilterM(receipt => store.Run(receipt.Confirm()))
            .Map(static rows => toSeq(rows.DistinctBy(static receipt => receipt.Key, StringComparer.Ordinal)).Strict());

    internal bool SameNumber(Option<(ulong VolumeId, ulong FileId)> identity)
        => FileId.Exists(held => identity.Exists(other => other.FileId == held.FileId));

    internal IO<bool> VerifyBytes(Stream content)
        => ContentDigest.Compute(Digest.Kind, content, ByteCount).Map(actual => actual == Digest)
            | @catch(static error => StorageReason.Corrupt.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error), static _ => IO.pure(value: false));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blob {
    public static Operation<Option<BlobMeta>> Head(string key) => new(Replay.Idempotent, (target, _, _) => target.HeadBlob(key));

    public static Operation<Option<T>> Read<T>(string key, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default, Option<Revision> revision = default)
        => new(Replay.Once, (target, scope, _) =>
            from supported in Streaming(target, scope, None)
            let chosen = read.IfNone(static () => new BlobRead())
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
        => Streaming(store, scope, Some(source)).Bind(_ => source.SingleFile).Bind(_ => store.WriteBlob(target, source, headers, when));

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
