using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record JobWait {
    public sealed record Turn(Seq<Guid> Ahead) : JobWait;
    public sealed record Start(Instant At) : JobWait;
    public sealed record Retry(Instant At, string Reason) : JobWait;
    public sealed record Machine(string Host, Instant Until) : JobWait;
    public sealed record Program(string Name, int Version) : JobWait;
    public sealed record Person : JobWait;
}

public closed record JobState {
    public sealed record Waiting(JobWait For) : JobState;

    public sealed record Rendering(WorkerId By) : JobState {
        public Option<FrameUnderWay> Frame { get; init; }
        public Option<RhinoDoc> Document { get; init; }
        public Option<RenderSession> Session { get; init; }
    }

    public sealed record Finished(Instant At) : JobState;
    public sealed record Failed(Instant At, string Reason) : JobState;
    public sealed record Cancelled(Instant At) : JobState;
}

public closed record JobFailure {
    public sealed record Stop : JobFailure;
    public sealed record Skip : JobFailure;

    public sealed record Last : JobFailure {
        public Last() => Retries = 1;
    }

    [Range(0, int.MaxValue)] public int Retries { get; init; }
}

public sealed record FrameTiming(NodaTime.Duration Setup, NodaTime.Duration Render, NodaTime.Duration Save);

public sealed record FrameReceipt(Option<SequenceNumber> Number, Option<FrameTiming> Timing, Seq<FileReceipt> Files = default);

public sealed record FrameUnderWay(SequenceNumber Number, Instant Since);

public sealed record JobProgress(Instant Started, Seq<FrameReceipt> Receipts = default) {
    public Option<FrameUnderWay> Frame { get; init; }
    public Option<OutputAddress> Destination { get; init; }
    public Option<OutputVersion> Version { get; init; }
    public Option<StagedFrame> Pending { get; init; }
    public Option<EncodedBytes> Kept { get; init; }
    public Option<string> Failure { get; init; }
    public int Attempt { get; init; }
    public bool Paused { get; init; }

    [JsonIgnore] public Seq<SequenceNumber> Completed => Receipts.Map(static row => row.Number.IfNone(SequenceNumber.MinValue));
}

public sealed record QueuedJob(string Program, int Version, string Title, int Frames, EncodedBytes Work) {
    public double Weight { get; init; } = 1d;
    public Guid Submission { get; init; }
    public Option<FilePath> Source { get; init; }
    public uint Document { get; init; }
    public Option<WorkerId> Author { get; init; }

    [JsonIgnore] public Option<string> Key { get; init; }
    [JsonIgnore] public int Priority { get; init; }
    [JsonIgnore] public Guid Id { get; init; }
    [JsonIgnore] public JobState State { get; init; } = new JobState.Waiting(new JobWait.Turn([]));
    [JsonIgnore] public Option<JobProgress> Progress { get; init; }
    [JsonIgnore] public Option<Instant> Starts { get; init; }
    [JsonIgnore] public Option<Instant> Finishes { get; init; }
    [JsonIgnore] public Option<NodaTime.Duration> Left { get; init; }

    [JsonIgnore] public bool Ended => State is JobState.Finished or JobState.Failed or JobState.Cancelled;

    [JsonIgnore] public int Saved => Progress.Map(static held => held.Receipts.Count).IfNone(0);

    [JsonIgnore] public NodaTime.Duration Spent => Times.Fold(NodaTime.Duration.Zero, static (total, time) => total + time);

    [JsonIgnore]
    internal Seq<NodaTime.Duration> Times
        => Progress.ToSeq().Bind(static held => held.Receipts).Choose(static row => row.Timing).Map(static timing => timing.Setup + timing.Render + timing.Save)
            .Filter(static time => time > NodaTime.Duration.Zero);
}
