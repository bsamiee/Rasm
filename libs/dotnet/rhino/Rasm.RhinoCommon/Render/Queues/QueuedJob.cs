using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record JobWait {
    public sealed record Turn(Seq<WorkId> Ahead) : JobWait;
    public sealed record Start(Instant At) : JobWait;
    public sealed record Retry(Instant At, string Reason) : JobWait;
    public sealed record Machine(string Host, Instant Until) : JobWait;
    public sealed record Program(string Name, int Version) : JobWait;
    public sealed record Person : JobWait;
}

public closed record JobState {
    public sealed record Waiting(JobWait For) : JobState;
    public sealed record Rendering(WorkerId By) : JobState;
    public sealed record Finished(Instant At) : JobState;
    public sealed record Failed(Instant At, string Reason) : JobState;
    public sealed record Cancelled(Instant At) : JobState;
}

public sealed record FrameUnderWay(SequenceNumber Number, Instant Since);

public sealed record QueuedJob(WorkId Id, Guid Submission, string Program, int Version, string Title, int Frames, JobState State, JobProgress Progress) {
    public double Weight { get; init; } = 1d;
    public int Priority { get; init; }
    public Option<FilePath> Source { get; init; }
    public uint Document { get; init; }
    public Option<WorkerId> Author { get; init; }
    public Option<Instant> Started { get; init; }
    public Option<FrameUnderWay> Frame { get; init; }
    public Option<Instant> Starts { get; init; }
    public Option<Instant> Finishes { get; init; }
    public Option<NodaTime.Duration> Left { get; init; }

    internal required EncodedBytes Work { get; init; }
    internal Option<EncodedBytes> Kept { get; init; }

    public bool Ended => State is JobState.Finished or JobState.Failed or JobState.Cancelled;

    public int Saved => Progress.Receipts.Count;

    public NodaTime.Duration Spent => Times.Fold(NodaTime.Duration.Zero, static (total, time) => total + time);

    internal Seq<NodaTime.Duration> Times => Progress.Frames.Somes().Map(static timing => timing.Setup + timing.Render + timing.Save).Filter(static time => time > NodaTime.Duration.Zero);

    internal static QueuedJob Of(WorkId id, JobRecord record, Option<JobCheckpoint> checkpoint, JobState state)
        => new(id, record.Submission, record.Program, record.Version, record.Title, record.Frames, state,
            checkpoint.Map(static held => held.Progress).IfNone(() => new JobProgress(id.To()))) {
            Weight = record.Weight,
            Source = record.Source,
            Document = record.Document,
            Author = Some(record.Author),
            Started = checkpoint.Map(static held => held.Started),
            Frame = checkpoint.Bind(static held => held.Frame),
            Work = record.Work,
            Kept = checkpoint.Bind(static held => held.Kept),
        };
}

internal sealed record JobRecord(Guid Submission, string Program, int Version, string Title, int Frames, double Weight, uint Document, WorkerId Author, EncodedBytes Work) {
    public Option<FilePath> Source { get; init; }
}

internal sealed record JobCheckpoint(Instant Started, JobProgress Progress) {
    public Option<FrameUnderWay> Frame { get; init; }
    public Option<EncodedBytes> Kept { get; init; }
    public int Attempt { get; init; }
    public bool Paused { get; init; }
}
