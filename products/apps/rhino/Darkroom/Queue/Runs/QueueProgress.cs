using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;

namespace Darkroom.Queue.Runs;

internal sealed record QueueProgress(Instant Started, BatchProgress Batch) {
    public Option<Guid> Rendering { get; init; }
    public Option<SequenceNumber> Position { get; init; }
    public Option<Instant> FrameStarted { get; init; }
    public Option<Instant> DeliveringAt { get; init; }
    public bool RetrySealed { get; init; }
    public long Peak { get; init; }
    public HashMap<Guid, HashMap<int, KeptGeneration>> Generations { get; init; }
    public HashMap<Guid, EncodedBytes> Grades { get; init; }

    internal static QueueProgress Start(QueueJob job, Instant now)
        => new(now, new BatchProgress(job.Entries.Map(entry => new TakeProgress(None, [], None) {
            PriorFailure = job.Omitted.Find(entry.Id),
            SkippedAt = Conversions.Present(job.Omitted.ContainsKey(entry.Id), now),
        })));

    internal static bool Finished(QueuedRender entry, TakeProgress take)
        => take.Frames.Count == entry.Frames && take.SkippedAt.IsNone;

    internal QueueProgress Accepted(QueuePlan plan, HashMap<Guid, EncodedBytes> grades, HashMap<int, string> refused, Instant now)
        => this with {
            Grades = Grades + toHashMap(plan.Entries.Filter(row => !grades.ContainsKey(row.Entry.Id)).Map(static row => (row.Entry.Id, row.FrozenGrade))),
            Batch = new BatchProgress(Batch.Takes.Map((take, index) => refused.Find(index)
                .Map(reason => take with {
                    Attempts = int.CreateSaturating((long)take.Attempts + 1),
                    SkippedAt = Conversions.Present(plan.Batch.Failure is not TakeFailure.Last || take.Attempts >= plan.Batch.Failure.Retries, now),
                    PriorFailure = Some(reason),
                }).IfNone(take)).Strict()),
        };

    internal QueueProgress Reopened(QueueJob job, HashSet<Guid> requested) {
        BatchProgress batch = new(Batch.Takes.Map((take, index) => take.SkippedAt.IsSome && requested.Contains(job.Entries[index].Id)
            ? take with { SkippedAt = None, Attempts = 0 } : take).Strict());
        QueueJob remaining = job with { Continuation = Some(this with { Batch = batch }) };
        return this with {
            Batch = batch,
            Rendering = None,
            Position = None,
            FrameStarted = None,
            RetrySealed = requested.IsEmpty && !batch.Takes.Map(static (_, index) => index).Exists(remaining.Pending),
        };
    }

    internal QueueProgress Advanced(Seq<QueuePlan.PlannedTake> entries, BatchProgress advanced) {
        HashMap<int, TakeProgress> changed = toHashMap(entries.Zip(advanced.Takes).Map(static row => (
            row.First.Index, row.Second.FinishedAt.IsSome && row.Second.Frames.Count < row.First.Entry.Frames
                ? row.Second with { FinishedAt = None, Attempts = 0 } : row.Second)));
        return this with {
            Batch = new BatchProgress(Batch.Takes.Map((take, index) => changed.Find(index).IfNone(take)).Strict()),
            FrameStarted = Rendering.Bind(id => entries.Find(row => row.Entry.Id == id).Bind(row => changed.Find(row.Index)))
                .Exists(take => take.SkippedAt.IsSome || take.Last == (Position || Some(SequenceNumber.MinValue))) ? None : FrameStarted,
        };
    }

    internal QueueProgress Kept(KeptGeneration frame)
        => this with { Generations = Generations.AddOrUpdate(frame.Entry, Generations.Find(frame.Entry).IfNone([]).AddOrUpdate(frame.Moment.To(), frame)) };

    internal HashMap<Guid, HashMap<int, KeptGeneration>> Committed(Seq<QueuedRender> entries)
        => toHashMap(entries.Zip(Batch.Takes).Choose(row => Generations.Find(row.First.Id)
            .Map(frames => (row.First.Id, toHashMap(row.Second.CompletedPositions.Choose(number =>
                frames.Find(number.To()).Map(frame => (number.To(), frame))))))));

    public static StoreCodec<QueueProgress> Codec { get; } = DictionaryCodec.Info<QueueProgress>();
}
