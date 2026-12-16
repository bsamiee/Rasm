using System.Net.Mime;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Amazon.S3.Model;
using CommunityToolkit.HighPerformance.Buffers;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Traversals;

namespace Rasm.Data.S3;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record S3StagedSet(S3Interpreter Store, Guid StageId, string Prefix) {

    // --- [MARKERS]

    private static readonly StoreCodec<StageManifest> s_manifest = StoreCodec.Json<StageManifest>(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()));
    private static readonly Seq<Type> s_states = [typeof(StageState.Prepared), typeof(StageState.Sealed), typeof(StageState.Committed)];

    private string Folder => $"{Prefix.TrimEnd('/')}/{StageId:N}";

    private Fin<Unit> Rooted => (S3Interpreter.Key(Prefix), S3Interpreter.Key(Marker(typeof(StageState.Committed)))).Apply(static (_, _) => unit).As();

    private IO<Option<StageManifest>> Current => Store.Listed(new Page($"{Folder}.")).Bind(Latest);

    private IO<StageManifest> Held => Current.Bind(found => IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, StageId))));

    private string Marker(Type state) => $"{Folder}.{JsonNamingPolicy.KebabCaseLower.ConvertName(state.Name)}.json";

    private IO<Option<StageManifest>> Latest(Seq<BlobMeta> listed)
        => s_states.Rev()
            .Map(Marker)
            .Find(marker => listed.Exists(held => string.Equals(held.Key, marker, StringComparison.Ordinal)))
            .Traverse(Marked)
            .As()
            .Map(static found => found.Flatten());

    private IO<Option<StageManifest>> Marked(string marker)
        => Store.Read(marker, new BlobRead.Full()).Bind(found => found
            .Traverse(opened => (
                from content in use(() => opened.Content)
                from owner in use(() => MemoryOwner<byte>.Allocate((int)opened.Metadata.Blob.ByteCount))
                from filled in IO.liftAsync(env => content.ReadExactlyAsync(owner.Memory, env.Token).AsTask().ToUnit())
                from manifest in IO.lift(s_manifest.Decode(new EncodedBytes(CodecKind.Json, owner.Memory)))
                select manifest).Bracket())
            .As());

    private IO<StageManifest> Stated(StageManifest manifest)
        => IO.lift(s_manifest.Encode(manifest))
            .Bind(encoded => new S3Upload(
                Store,
                Marker(manifest.State.GetType()),
                UploadBody.Of(encoded.Bytes),
                new BlobHeaders(MediaTypeNames.Application.Json),
                HashMap<DigestKind, ContentDigest>(),
                WriteConditions.Absent).Sent())
            .Map(_ => manifest)
            | @catch(
                static error => DataReason.Taken.IsCauseOf(error),
                error => Marked(Marker(manifest.State.GetType())).Bind(found => IO.lift(found.ToFin(error))));

    // --- [TRANSITIONS]

    internal Fin<IO<StageManifest>> Prepare(Seq<(string RelativeName, string DestinationKey)> entries)
        => (Rooted,
                Fault.Unless(
                    !entries.IsEmpty
                        && entries.Map(static entry => entry.RelativeName).Distinct().Count == entries.Count
                        && entries.Map(static entry => entry.DestinationKey).Distinct().Count == entries.Count,
                    DataReason.Invalid,
                    (StageId, Entries: entries)),
                entries
                    .Traverse(entry => (
                            Fault.Unless(!string.IsNullOrWhiteSpace(entry.RelativeName), DataReason.Invalid, (StageId, Entry: entry)),
                            S3Interpreter.Key($"{Folder}/{entry.RelativeName}"),
                            S3Interpreter.Key(entry.DestinationKey))
                        .Apply((_, staged, destination) => new StageEntry(entry.RelativeName, staged, destination))
                        .As())
                    .As())
            .Apply((_, _, staged) =>
                from held in Current
                from manifest in held.Match(
                    Some: static found => IO.pure(found),
                    None: () => Stated(new StageManifest(StageId, Prefix, staged, new StageState.Prepared())))
                from same in IO.lift(Fault.Unless(manifest.State is StageState.Prepared && manifest.Entries == staged, DataReason.PreconditionFailed, StageId))
                select manifest)
            .As();

    internal Fin<IO<StageManifest>> Seal(DigestKind digest)
        => Rooted.Map(_ => Held.Bind(manifest => manifest.State switch {
            StageState.Prepared => Store
                .Bounded(manifest.Entries, entry =>
                    from found in Store.Head(entry.StagedKey)
                    from held in IO.lift(found.ToFin(Fault.Of(DataReason.NotFound, entry.StagedKey)))
                    from digested in Store.Digested(held)
                    select new FileReceipt(entry.StagedKey, held.Blob.ByteCount, digested.Digests[digest], Revision: held.Blob.Revision))
                .Bind(receipts => Stated(manifest with { State = new StageState.Sealed(receipts) })),
            StageState.Sealed => IO.pure(manifest),
            StageState.Committed => IO.fail<StageManifest>(Fault.Of(DataReason.PreconditionFailed, StageId)),
        }));

    internal Fin<IO<StageManifest>> Commit(Option<Precondition> when)
        => (Rooted, Condition(when)).Apply((_, condition) => Held.Bind(manifest => Published(manifest, condition))).As();

    internal Fin<IO<Unit>> Discard() => Rooted.Map(_ => Held.Bind(Discarded));

    internal static Fin<IO<Seq<StageManifest>>> Recover(S3Interpreter store, string prefix, Option<Precondition> when, Option<NodaTime.Duration> staleAfter, IO<Instant> now)
        => (S3Interpreter.Key(prefix), Condition(when), staleAfter.ToFin(Fault.Of(DataReason.Invalid, (Prefix: prefix, StaleAfter: staleAfter))))
            .Apply((root, condition, span) =>
                from at in now
                from responses in store.Pages(root, pages => pages.ListObjectsV2(new ListObjectsV2Request {
                    BucketName = store.Bucket,
                    Prefix = $"{root.TrimEnd('/')}/",
                    Delimiter = "/",
                }).Responses)
                from ended in responses
                    .Bind(static response => toSeq(response.CommonPrefixes ?? []) + toSeq(response.S3Objects ?? []).Map(static held => held.Key))
                    .Choose(name => Guid.TryParseExact(name[(root.TrimEnd('/').Length + 1)..].Split('/', '.')[0], "N", out Guid stageId) ? Some(stageId) : None)
                    .Distinct()
                    .Map<K<IO, Option<StageManifest>>>(stageId => new S3StagedSet(store, stageId, prefix).Recovered(at - span, condition))
                    .PartitionFallible()
                    .As()
                from finished in IO.lift(Fin<Unit> () => ended.Fails.IsEmpty ? unit : Error.Many(ended.Fails))
                select ended.Succs.Somes())
            .As();

    private static Fin<Option<Precondition>> Condition(Option<Precondition> when)
        => when.Stated.Bind(stated => Fault.Unless(stated.IfMatch is null, DataReason.Invalid, when).Map(_ => stated));

    private IO<Option<StageManifest>> Recovered(Instant stale, Option<Precondition> condition)
        => Store.Listed(new Page(Folder)).Bind(held => held.Exists(row => row.UpdatedAt > stale)
            ? IO.pure(Option<StageManifest>.None)
            : Latest(held).Bind(found => found.Match(
                Some: manifest => manifest.State switch {
                    StageState.Prepared => Discarded(manifest).Map(static _ => Option<StageManifest>.None),
                    StageState.Sealed or StageState.Committed => Published(manifest, condition).Map(static published => Some(published)),
                },
                None: () => Cleared().Map(static _ => Option<StageManifest>.None))));

    // --- [PUBLICATION]

    private IO<StageManifest> Published(StageManifest manifest, Option<Precondition> condition)
        => from pending in IO.lift(manifest.State switch {
            StageState.Sealed { Receipts: var held } => Fin.Succ(manifest.Entries.Zip(held, static (entry, receipt) => receipt with { Key = entry.DestinationKey })),
            StageState.Committed { Receipts: var held } => held,
            StageState.Prepared => Fault.Of(DataReason.PreconditionFailed, StageId),
        })
           from marked in manifest.State switch {
               StageState.Sealed =>
                   from found in condition.IsNone ? IO.pure(Seq<Option<ObjectMetadata>>()) : Store.Bounded(pending, receipt => Store.Head(receipt.Key))
                   from vacant in IO.lift(pending.Zip(found).Traverse(row => Placed(row.First, row.Second, condition)).As())
                   from stated in Stated(manifest with { State = new StageState.Committed(pending) })
                   select stated,
               StageState.Prepared or StageState.Committed => IO.pure(manifest),
           }
           from receipts in Store.Bounded(manifest.Entries.Zip(pending), row => Copied(row.First, row.Second, condition))
           from cleared in Cleared()
           from unmarked in s_states.Map(Marker).MapM(marker => Store.Remove(marker, None))
           select manifest with { State = new StageState.Committed(receipts) };

    private IO<FileReceipt> Copied(StageEntry entry, FileReceipt receipt, Option<Precondition> condition)
        => from heads in (Store.Head(receipt.Key), Store.Head(entry.StagedKey)).Apply(static (destination, staged) => (Destination: destination, Staged: staged)).As()
           from placed in IO.lift(Placed(receipt, heads.Destination, condition))
           from revision in placed.Match(
               Some: static held => IO.pure(held),
               None: IO<Revision> () => IO
                   .lift(heads.Staged.Filter(held => Some(held.Blob.Revision) == receipt.Revision).ToFin(Fault.Of(DataReason.Corrupt, entry.StagedKey)))
                   .Bind(IO<Revision> (ObjectMetadata staged) => new S3Upload(
                       Store,
                       receipt.Key,
                       new UploadBody.Stored(staged),
                       staged.Blob.Headers,
                       staged.Digests.AddOrUpdate(receipt.Digest.Kind, receipt.Digest),
                       condition).Sent())
                   | @catch(
                       static error => DataReason.Taken.IsCauseOf(error),
                       error => Store.Head(receipt.Key)
                           .Bind(again => IO.lift(Placed(receipt, again, condition)))
                           .Bind(raced => IO.lift(raced.ToFin(error)))))
           select receipt with { Revision = revision };

    private static Fin<Option<Revision>> Placed(FileReceipt receipt, Option<ObjectMetadata> destination, Option<Precondition> condition)
        => destination.Filter(held => held.Holds(receipt.Digest)).Map(static held => held.Blob.Revision) switch {
            { IsSome: true } placed => placed,
            _ => Fault.Unless(destination.IsNone || condition.IsNone, DataReason.Taken, receipt.Key).Map(static _ => Option<Revision>.None),
        };

    // --- [CLEANING]

    private IO<Unit> Cleared() => Store.Listed(new Page($"{Folder}/")).Bind(held => Store.Bounded(held, row => Store.Remove(row.Key, None))).Map(static _ => unit);

    private IO<Unit> Discarded(StageManifest manifest)
        => manifest.State switch {
            StageState.Prepared or StageState.Sealed =>
                from unsealed in Store.Remove(Marker(typeof(StageState.Sealed)), None)
                from cleared in Cleared()
                from unmarked in Store.Remove(Marker(typeof(StageState.Prepared)), None)
                select unit,
            StageState.Committed => IO.fail<Unit>(Fault.Of(DataReason.PreconditionFailed, StageId)),
        };
}
