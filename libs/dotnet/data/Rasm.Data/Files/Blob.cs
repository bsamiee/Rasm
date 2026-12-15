using System.Text.Json.Serialization;
using MessagePack;
using NodaTime;

namespace Rasm.Data.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PresignMethod {
    Get,
    Put,
}

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
public sealed record BlobHeaders(Option<string> ContentType = default, Option<string> ContentEncoding = default, Map<string, string> Metadata = default);

[MessagePackObject(true)]
public sealed record BlobMeta(string Key, long Bytes, Option<ContentDigest> Digest, Revision Etag, Instant UpdatedAt, BlobHeaders Headers);

[MessagePackObject(true)]
[UnionTag<BlobRead.Full>(0), UnionTag<BlobRead.Verified>(1), UnionTag<BlobRead.Range>(2)]
public closed record BlobRead {
    public sealed record Full : BlobRead;

    public sealed record Verified : BlobRead;

    public sealed record Range : BlobRead {
        internal Range(long offset, Option<long> length) => (Offset, Length) = (offset, length);

        public long Offset { get; }

        public Option<long> Length { get; }
    }

    public static Fin<BlobRead> Of(long offset, Option<long> length = default)
        => offset >= 0 && length.ForAll(static held => held > 0)
            ? new Range(offset, length)
            : Fault.Of(DataReason.RangeNotSatisfiable, (Offset: offset, Length: length));
}

[MessagePackObject(true)]
[UnionTag<BlobTarget.Named>(0), UnionTag<BlobTarget.ContentAddressed>(1)]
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

[MessagePackObject(true)]
public sealed record FileReceipt(string Key, long Bytes, ContentDigest Digest, Option<(ulong VolumeId, ulong FileId)> FileId = default, Option<Revision> Etag = default) {
    internal static IO<(ContentDigest Digest, long Bytes)> Hashed(FilePath path, DigestKind digest)
        => (from file in use(() => new FileStream(path, new FileStreamOptions { Options = FileOptions.Asynchronous | FileOptions.SequentialScan }))
            from hashing in use(() => new DigestStream(file, digest))
            from copied in IO.liftAsync(env => hashing.CopyToAsync(Stream.Null, env.Token).ToUnit())
            select (hashing.Digest, Bytes: hashing.Position))
            .Bracket()
            .Catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
                error => IO.fail<(ContentDigest Digest, long Bytes)>(Fault.Of(DataReason.NotFound, path, inner: error)));

    internal IO<bool> Owns(FilePath path)
        => from identity in FilePublication.Identity(path)
           from length in IO.lift(() => new FileInfo(path) switch {
               { Exists: true } info => Some(info.Length),
               _ => Option<long>.None,
           })
           from owned in iff(
                   length == Some(Bytes) && (identity.IsNone || FileId.IsNone || identity == FileId),
                   Hashed(path, Digest.Kind).Map(hashed => hashed.Digest == Digest),
                   IO.pure(false))
               .As()
           select owned;
}

[MessagePackObject(true)]
public sealed record StageEntry(string RelativeName, string StagedKey, string DestinationKey);

[MessagePackObject(true)]
public sealed record StageManifest(Guid StageId, string StagePrefix, Seq<StageEntry> Entries, StageState State) {
    public Op<StageManifest> Seal(DigestKind digest) => new Planned<StageManifest>(true, (target, _) => target.SealStage(StageId, StagePrefix, digest));

    public Op<StageManifest> Commit(Option<Precondition> when = default) => new Planned<StageManifest>(true, (target, _) => target.CommitStage(StageId, StagePrefix, when));

    public Op<Unit> Discard() => new Planned<Unit>(true, (target, _) => target.DiscardStage(StageId, StagePrefix));
}

[MessagePackObject(true), UnionTag<StageState.Prepared>(0), UnionTag<StageState.Sealed>(1), UnionTag<StageState.Committed>(2)]
[JsonPolymorphic(TypeDiscriminatorPropertyName = "state"), JsonDerivedType(typeof(StageState.Prepared), nameof(StageState.Prepared))]
[JsonDerivedType(typeof(StageState.Sealed), nameof(StageState.Sealed)), JsonDerivedType(typeof(StageState.Committed), nameof(StageState.Committed))]
public closed record StageState {
    public sealed record Prepared : StageState;

    public sealed record Sealed(Seq<FileReceipt> Receipts) : StageState;

    public sealed record Committed(Seq<FileReceipt> Receipts) : StageState;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Blob {
    public static Op<Option<BlobMeta>> Head(string key) => new Planned<Option<BlobMeta>>(true, (target, _) => target.HeadBlob(key));

    public static Op<Option<T>> Read<T>(string key, Func<BlobMeta, Stream, IO<T>> consume, Option<BlobRead> read = default)
        => new Planned<Option<T>>(true, (target, _) => target.ReadBlob(key, read.IfNone(static () => new BlobRead.Full())).Then(found => found
            .Traverse(held => useAsync(IO.pure(held.Content)).Bind(content => consume(held.Meta, content)).Bracket())
            .As()));

    public static Op<WriteOutcome<FileReceipt>> Write(BlobTarget target, BlobSource source, Option<BlobHeaders> headers = default, Option<Precondition> when = default)
        => new Planned<WriteOutcome<FileReceipt>>(target is BlobTarget.ContentAddressed || when.IsNone, (store, _) => store.WriteBlob(
            target,
            source,
            headers.IfNone(static () => new BlobHeaders()),
            when));

    public static Op<bool> Delete(string key, Option<Precondition> when = default) => new Planned<bool>(when.IsNone, (target, _) => target.DeleteBlob(key, when));

    public static Op<Seq<BlobMeta>> List(Option<string> prefix = default, Option<int> limit = default)
        => new Planned<Seq<BlobMeta>>(true, (target, _) => target.ListBlobs(prefix, limit));

    public static Op<Uri> Presign(string key, PresignMethod method, NodaTime.Duration expiry) => new Planned<Uri>(true, (target, _) => target.PresignBlob(key, method, expiry));
}

public static class StagedSet {
    public static Op<StageManifest> Prepare(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => new Planned<StageManifest>(true, (target, _) => target.PrepareStage(stageId, prefix, entries));

    public static Op<Seq<StageManifest>> Recover(string prefix, Option<Precondition> when = default)
        => new Planned<Seq<StageManifest>>(true, (target, _) => target.RecoverStages(prefix, when));
}
