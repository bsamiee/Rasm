using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record QueueProgress(Instant Started, BatchProgress Batch) {
    public Option<Guid> Rendering { get; init; }
    public Option<SequenceNumber> Position { get; init; }
    public Option<Instant> FrameStarted { get; init; }
    public Option<Instant> DeliveringAt { get; init; }
    public bool RetrySealed { get; init; }
    public long Peak { get; init; }
    public HashMap<Guid, HashMap<int, KeptGeneration>> Generations { get; init; }
    public HashMap<Guid, EncodedBytes> Grades { get; init; }
    public HashMap<Guid, Guid> Recaptures { get; init; }

    internal static QueueProgress Start(QueueJob job, Instant now)
        => new(now, new BatchProgress(job.Entries.Map(entry => new TakeProgress(entry.Id) {
            PriorFailure = job.Omitted.Find(entry.Id),
            SkippedAt = Conversions.Present(job.Omitted.ContainsKey(entry.Id), now),
        })));

    internal Option<TakeProgress> Take(Guid entry) => Batch.ByTake.Find(entry);

    internal Seq<(QueuedRender Entry, TakeProgress Take)> Matched(Seq<QueuedRender> entries)
        => entries.Choose(entry => Take(entry.Id).Map(take => (entry, take)));

    internal static bool Finished(QueuedRender entry, TakeProgress take)
        => take.Take == entry.Id && take.Receipts.Count == entry.Frames && take.SkippedAt.IsNone;

    internal QueueProgress Accepted(QueuePlan plan, QueueJob job, HashMap<int, string> refused, Instant now) {
        HashMap<Guid, string> reasons = toHashMap(job.Entries.Map((entry, index) =>
            refused.Find(index).Map(reason => (entry.Id, reason))).Somes());
        return this with {
            Grades = Grades + toHashMap(plan.Entries.Filter(row => !job.Grades.ContainsKey(row.Entry.Id)).Map(static row => (row.Entry.Id, row.FrozenGrade))),
            Batch = new BatchProgress(Batch.Takes.Map(take => reasons.Find(take.Take)
                .Map(reason => take with {
                    Attempts = int.CreateSaturating((long)take.Attempts + 1),
                    SkippedAt = Conversions.Present(plan.Batch.Failure is not TakeFailure.Last || take.Attempts >= plan.Batch.Failure.Retries, now),
                    PriorFailure = Some(reason),
                }).IfNone(take)).Strict()),
        };
    }

    internal QueueProgress Reopened(QueueJob job, HashMap<Guid, Guid> requested) {
        BatchProgress batch = new(Batch.Takes.Map(take => take.SkippedAt.IsSome && requested.ContainsKey(take.Take)
            ? take with { SkippedAt = None, Attempts = 0 } : take).Strict());
        QueueJob remaining = job with { Continuation = Some(this with { Batch = batch }) };
        return this with {
            Batch = batch,
            Recaptures = Recaptures.AddOrUpdateRange(requested.AsIterable()),
            Rendering = None,
            Position = None,
            FrameStarted = None,
            RetrySealed = requested.IsEmpty && !job.Entries.Map(static (_, index) => index).Exists(remaining.Pending),
        };
    }

    internal QueueProgress Advanced(Seq<QueuePlan.PlannedTake> entries, BatchProgress advanced) {
        HashMap<Guid, int> frames = toHashMap(entries.Map(static row => (row.Entry.Id, row.Entry.Frames)));
        HashMap<Guid, TakeProgress> changed = toHashMap(advanced.Takes.Map(take => (take.Take,
            take.FinishedAt.IsSome && frames.Find(take.Take).Exists(count => take.Receipts.Count < count)
                ? take with { FinishedAt = None, Attempts = 0 } : take)));
        return this with {
            Batch = new BatchProgress(Batch.Takes.Map(take => changed.Find(take.Take).IfNone(take)).Strict()),
            FrameStarted = Rendering.Bind(changed.Find)
                .Exists(take => take.SkippedAt.IsSome || take.Last == (Position || Some(SequenceNumber.MinValue))) ? None : FrameStarted,
        };
    }

    internal QueueProgress Kept(KeptGeneration frame)
        => this with { Generations = Generations.AddOrUpdate(frame.Entry, Generations.Find(frame.Entry).IfNone([]).AddOrUpdate(frame.Moment.To(), frame)) };

    internal HashMap<Guid, HashMap<int, KeptGeneration>> Committed(Seq<QueuedRender> entries)
        => toHashMap(Matched(entries).Choose(pair => Generations.Find(pair.Entry.Id).Map(frames =>
            (pair.Entry.Id, toHashMap(pair.Take.CompletedPositions.Choose(number => frames.Find(number.To()).Map(frame => (number.To(), frame))))))));

    public static StoreCodec<QueueProgress> Codec { get; } = DictionaryCodec.Info<QueueProgress>();
}
