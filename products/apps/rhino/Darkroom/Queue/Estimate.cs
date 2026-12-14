using NodaTime;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Objects;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FrameTiming(SequenceNumber Frame, long Started, long Began, long Saved, long Written, long MaxResidentSetSize) {
    public NodaTime.Duration Time(TimeProvider clock) => clock.GetElapsedTime(Started, Written).ToDuration();
}

[SmartEnum<string>]
internal sealed partial class FrameStage {
    public static readonly FrameStage Setup = new("setup", static (timing, clock) => clock.GetElapsedTime(timing.Started, timing.Began).ToDuration());
    public static readonly FrameStage Render = new("render", static (timing, clock) => clock.GetElapsedTime(timing.Began, timing.Saved).ToDuration());
    public static readonly FrameStage Save = new("save", static (timing, clock) => clock.GetElapsedTime(timing.Saved, timing.Written).ToDuration());

    [UseDelegateFromConstructor]
    public partial NodaTime.Duration Of(FrameTiming timing, TimeProvider clock);
}

internal sealed record QueueEstimate(long Completed, long Total, Option<(NodaTime.Duration Remaining, Instant Finish)> Prediction) {

    // --- [ETA]

    public static QueueEstimate Running(RenderBatch batch, QueueProgress record, Instant now) => Of(batch, record, now, Mean);

    public static QueueEstimate Sampled(RenderBatch batch, QueueProgress record, Instant now) => Of(batch, record, now, static times => times.At(1) || times.Head);

    public string Description(DateTimeZone zone)
        => Prediction.Map(prediction => LocalText.Of("{0:-H:mm:ss} left, finishing {1:g}, {2} of {3} frames rendered", prediction.Remaining, prediction.Finish.InZone(zone).LocalDateTime, Completed, Total).Local)
            .IfNone(() => LocalText.Of("{0} of {1} frames rendered", Completed, Total).Local);

    private static QueueEstimate Of(RenderBatch batch, QueueProgress record, Instant now, Func<Seq<NodaTime.Duration>, Option<NodaTime.Duration>> rate)
        => new(record.Completed, batch.Frames, Left(batch.Entries.Map(entry => Row(entry, record.Entries.Find(entry.Key).IfNone(EntryProgress.Unstarted))).Strict(), rate)
            .Map(remaining => (remaining, now + remaining)));

    private static (Seq<NodaTime.Duration> Times, long Remaining) Row(QueueEntry<OutputPath> entry, EntryProgress held)
        => (held.Times, entry.Frames.Numbers.Count - held.Last.Map(static done => 1L + (int)done).IfNone(0L));

    private static Option<NodaTime.Duration> Left(Seq<(Seq<NodaTime.Duration> Times, long Remaining)> rows, Func<Seq<NodaTime.Duration>, Option<NodaTime.Duration>> rate)
        => rows.Filter(static row => row.Remaining > 0)
            .Traverse(row => (rate(row.Times) || Mean(rows.Bind(static held => held.Times))).Map(each => each * row.Remaining)).As()
            .Map(Sum);

    private static Option<NodaTime.Duration> Mean(Seq<NodaTime.Duration> times) => times.IsEmpty ? None : Some(Sum(times) / times.Count);

    private static NodaTime.Duration Sum(Seq<NodaTime.Duration> times) => times.Fold(NodaTime.Duration.Zero, static (sum, time) => sum + time);

    // --- [MEMORY]

    public static ulong Memory(DocumentStatistics statistics, PixelExtent rendered, Seq<RenderWindow.StandardChannels> components)
        => statistics.MemoryEstimate + ((ulong)rendered.Width * (ulong)rendered.Height * sizeof(float) * (ulong)components.Count);
}
