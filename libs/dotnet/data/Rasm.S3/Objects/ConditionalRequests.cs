using Amazon.S3.Model;
using Rasm.S3.Transfers;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;

namespace Rasm.S3.Objects;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ConditionalRequests(Bucket store, Uri endpoint) {
    // --- [PROBES]

    internal IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete, Fin<Unit> BatchDelete, Fin<Unit> PinnedRead)> Resolve(S3Conditions conditions)
        => conditions switch {
            S3Conditions.Assumed => IO.pure(Support(create: true, replace: true, delete: true, read: true)),
            S3Conditions.Verified => IO.lift(() => Guid.NewGuid().ToString("N")).Bind(probe =>
                store.ValidKey(probe).IsSucc
                    ? (Probe(probe) | @catch(StorageReason.Unsupported.IsCauseOf, _ => IO.pure(Support())))
                    : IO.pure(Support())),
        };

    private (Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete, Fin<Unit> BatchDelete, Fin<Unit> PinnedRead) Support(
        bool create = false, bool replace = false, bool delete = false, bool batch = false, bool read = false)
        => (
            Supported(create, HttpMethod.Put, nameof(PutObjectRequest.IfNoneMatch)),
            Supported(replace, HttpMethod.Put, nameof(PutObjectRequest.IfMatch)),
            Supported(delete, HttpMethod.Delete, nameof(DeleteObjectRequest.IfMatch)),
            Supported(batch, HttpMethod.Post, nameof(KeyVersion.ETag)),
            Supported(read, HttpMethod.Get, nameof(GetObjectRequest.EtagToMatch)));

    private Fin<Unit> Supported(bool supported, HttpMethod method, string header)
        => Fault.Unless(supported, StorageReason.Unsupported, (store.Name, store.NamespacePrefix, endpoint, Method: method, Header: header));

    private IO<(Fin<Unit> Create, Fin<Unit> Replace, Fin<Unit> Delete, Fin<Unit> BatchDelete, Fin<Unit> PinnedRead)> Probe(string probe) {
        S3Upload create = new(store, probe, UploadBody.Of(Guid.NewGuid().ToByteArray()), new BlobHeaders(), HashMap<DigestKind, ContentDigest>(), WriteConditions.Absent);
        return from initial in create.Whole()
               from absent in Refused(create.Whole(), StorageReason.Taken)
               from stale in IO.lift(StaleRevision(initial))
               from pinnedRead in ProbePinnedRead(probe, stale, initial)
               from replaceResult in ProbeReplace(create, stale, initial)
               from batchResult in ProbeBatchDelete(probe, create, replaceResult.CurrentTag)
               from deleteStale in IO.lift(StaleRevision(batchResult.CurrentTag))
               from deleteReject in Refused(MatchingDelete(probe, deleteStale), StorageReason.Conflict)
               from deleted in deleteReject
                   ? MatchingDelete(probe, batchResult.CurrentTag) | @catch(UnsupportedOrStale, static _ => IO.pure(value: false))
                   : IO.pure(value: false)
               select Support(absent, replaceResult.Supported, deleted, batchResult.Supported, pinnedRead);
    }

    private IO<bool> MatchingDelete(string key, Revision revision) => store.Remove(key, Some<Precondition>(new Precondition.Matching(revision)));

    private static bool UnsupportedOrStale(Error error)
        => StorageReason.Conflict.IsCauseOf(error) || StorageReason.Unsupported.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error);

    private IO<bool> ProbePinnedRead(string probe, Revision stale, Revision actual)
        => (ProbeGet(probe, stale).Map(static _ => false)
                | @catch(StorageReason.Conflict.IsCauseOf, static _ => IO.pure(value: true))
                | @catch(static error => StorageReason.Unsupported.IsCauseOf(error) || StorageReason.NotFound.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                    static _ => IO.pure(value: false)))
            .Bind(rejected => rejected
                ? ProbeGet(probe, actual).Map(tag => tag == actual)
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error) || StorageReason.Unsupported.IsCauseOf(error)
                        || StorageReason.NotFound.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                        static _ => IO.pure(value: false))
                : IO.pure(value: false));

    private IO<Revision> ProbeGet(string probe, Revision etag)
        => use(store.Send(probe, (s3, token) => s3.GetObjectAsync(new GetObjectRequest {
            BucketName = store.Name, Key = store.StorageKey(probe), EtagToMatch = etag.To(),
        }, token), StorageReason.Conflict))
            .Bind(response => IO.lift(ObjectMetadata.Tag(probe, response.ETag)))
            .Bracket();

    private static IO<(bool Supported, Revision CurrentTag)> ProbeReplace(S3Upload create, Revision stale, Revision actual)
        => Refused((create with { When = Some<Precondition>(new Precondition.Matching(stale)) }).Whole(), StorageReason.Conflict)
            .Bind(rejected => rejected
                ? (create with { Body = UploadBody.Of(Guid.NewGuid().ToByteArray()), When = Some<Precondition>(new Precondition.Matching(actual)) }).Whole()
                    .Map(next => (Supported: true, CurrentTag: next))
                    | @catch(static error => StorageReason.Conflict.IsCauseOf(error) || StorageReason.Unsupported.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error),
                        _ => IO.pure((Supported: false, CurrentTag: actual)))
                : IO.pure((Supported: false, CurrentTag: actual)));

    private IO<(bool Supported, Revision CurrentTag)> ProbeBatchDelete(string probe, S3Upload create, Revision current)
        => from stale in IO.lift(StaleRevision(current))
           from attempt in ProbeBatchDeleteRequest(probe, stale)
           from outcome in attempt switch {
               BatchProbeOutcome.Rejected =>
                   store.Head(probe).Bind(stillPresent => stillPresent.IsNone
                       ? create.Whole().Map(fresh => (Supported: false, CurrentTag: fresh))
                       : ProbeBatchDeleteRequest(probe, current).Bind(matched => matched is BatchProbeOutcome.Deleted
                           ? create.Whole().Map(fresh => (Supported: true, CurrentTag: fresh))
                           : IO.pure((Supported: false, CurrentTag: current)))),
               BatchProbeOutcome.Deleted => create.Whole().Map(fresh => (Supported: false, CurrentTag: fresh)),
               BatchProbeOutcome.Failed => IO.pure((Supported: false, CurrentTag: current)),
           }
           select outcome;

    private enum BatchProbeOutcome {
        Rejected,
        Deleted,
        Failed,
    }

    private IO<BatchProbeOutcome> ProbeBatchDeleteRequest(string probe, Revision etag)
        => store.DeleteObjects(probe, [new KeyVersion { Key = store.StorageKey(probe), ETag = etag.To() }], quiet: false)
            .Map(response => {
                string storage = store.StorageKey(probe);
                bool hasRejection = (response.DeleteErrors ?? []).Exists(err =>
                    string.Equals(err.Key, storage, StringComparison.Ordinal) && Bucket.CodeReason(err.Code, StorageReason.Conflict) == Some(StorageReason.Conflict));
                bool hasDeleted = (response.DeletedObjects ?? []).Exists(del => string.Equals(del.Key, storage, StringComparison.Ordinal));
                return (hasRejection, hasDeleted) switch {
                    (true, false) => BatchProbeOutcome.Rejected,
                    (false, true) => BatchProbeOutcome.Deleted,
                    _ => BatchProbeOutcome.Failed,
                };
            })
            | @catch(static error => StorageReason.Unsupported.IsCauseOf(error) || StorageReason.Invalid.IsCauseOf(error)
                || StorageReason.NotFound.IsCauseOf(error) || StorageReason.Unreadable.IsCauseOf(error)
                || StorageReason.Conflict.IsCauseOf(error) || StorageReason.PreconditionFailed.IsCauseOf(error),
                static _ => IO.pure(BatchProbeOutcome.Failed));

    private static Fin<Revision> StaleRevision(Revision actual) => Revision.From(actual.To() is "\"0\"" ? "\"1\"" : "\"0\"");

    private static IO<bool> Refused<T>(IO<T> request, StorageReason expected)
        => request.Map(static _ => false)
            | @catch(expected.IsCauseOf, static _ => IO.pure(value: true))
            | @catch(StorageReason.Unsupported.IsCauseOf, static _ => IO.pure(value: false));
}
