using NodaTime;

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
    Option<Revision> Revision = default);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blob {
    public static Operation<Option<BlobMeta>> Head(string key) => new(Replay.Idempotent, (target, _, _) => target.HeadBlob(key));

    public static Operation<Option<T>> Read<T>(string key, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default)
        => new(Replay.Idempotent, (target, scope, _) =>
            from supported in Streaming(target, scope, None)
            from valid in Fault.Unless(
                read.ForAll(static held => held is not BlobRead.Range range || (range.Offset >= 0 && range.Length.ForAll(static count => count > 0))),
                DataReason.RangeNotSatisfiable,
                (Key: key, Read: read))
            from plan in target.ReadBlob(key, read.IfNone(static () => new BlobRead.Full())).Then(found => Consumed(found, consume))
            select plan);

    public static Operation<WriteOutcome<FileReceipt>> Write(BlobTarget target, BlobSource source, Option<BlobHeaders> headers = default, Option<Precondition> when = default)
        => new(
            when.IsNone ? Replay.Idempotent : Replay.Atomic,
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

    private static Fin<Unit> Streaming(StoreInterpreter target, Option<Scope> scope, Option<BlobSource> source)
        => Fault.Unless(
            scope.IsNone || source.Exists(static held => held is BlobSource.Bytes or BlobSource.Stored)
                || (scope.Exists(static held => held is Scope.Batch) && target.Capabilities.HasFlag(StoreCapabilities.BatchStreams)),
            DataReason.Unsupported,
            (Engine: target.GetType(), Scope: scope));

    private static IO<Option<T>> Consumed<T>(Option<(BlobMeta Meta, Stream Content)> found, Func<BlobMeta, Stream, IO<T>> consume)
        => found.Traverse(held => useAsync(IO.pure(held.Content)).Bind(content => consume(held.Meta, content)).Bracket()).As();
}
