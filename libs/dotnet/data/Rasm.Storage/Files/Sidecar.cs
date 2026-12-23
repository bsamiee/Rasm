using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SidecarEntry(Revision Revision, Option<int> SchemaVersion, Instant UpdatedAt, long ByteCount, long Written, ContentDigest Digest, BlobHeaders Headers) {
    public Option<(ulong VolumeId, ulong FileId)> FileId { get; init; }

    internal FileReceipt Receipt(string key) => new(key, ByteCount, Digest, FileId, Revision) { Headers = Some(Headers) };

    internal BlobMeta Describe(string key) => new(key, ByteCount, Some(Digest), Revision, UpdatedAt, Headers);

    internal Stored<T> Describe<T>(string key, T value) => new(key, value, Revision, UpdatedAt, ByteCount, SchemaVersion);
}

internal sealed record Sidecar(SidecarEntry Current, Option<SidecarEntry> Prior) {
    internal static StoreCodec<Sidecar> Codec { get; } = StoreCodec.Json<Sidecar>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));

    internal IO<Option<SidecarEntry>> Match(FileStream stream, long bytes, long written, Option<(ulong VolumeId, ulong FileId)> actualId) {
        Seq<SidecarEntry> matches = Current.Cons(Prior.ToSeq()).Filter(entry => entry.ByteCount == bytes && entry.Written == written);
        return matches.IsEmpty
            ? IO.pure(Option<SidecarEntry>.None)
            : matches.Find(entry => actualId.IsSome && entry.FileId == actualId)
                .Match(
                    Some: static entry => IO.pure(Some(entry)),
                    None: () => matches.Map(static entry => entry.Digest.Kind).Distinct().FoldM(
                        Option<SidecarEntry>.None,
                        (found, kind) => found.IsSome
                            ? IO.pure(found)
                            : FolderInterpreter.HashedStream(stream, kind)
                                .Map(hash => matches.Find(entry => entry.ByteCount == hash.ByteCount && entry.Digest == hash.Digest))));
    }
}
