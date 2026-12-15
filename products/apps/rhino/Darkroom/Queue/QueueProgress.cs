using Darkroom.Looks;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Interfaces;
using Rhino;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueProgress(Instant Started, BatchProgress Batch) {
    public long Peak { get; init; }

    public static StoreCodec<QueueProgress> Codec { get; } = DictionaryCodec.Info<QueueProgress>();
}

internal sealed record QueueEstimate(long Completed, long Total, Option<(NodaTime.Duration Remaining, Instant Finish)> Prediction, long Memory) {

    // --- [FORECASTS]

    public static QueueEstimate Of(QueueJob job, QueueProgress progress, Instant now, bool sampled)
        => Estimated(
            job.Entries.Map((entry, index) => (
                Times: progress.Batch.Takes.At(index).Map(static take => take.Frames.Map(static timing => timing.Setup + timing.Render + timing.Save)).IfNone([]),
                Count: (long)entry.Sun.Map(static window => window.Frames.Count).IfNone(1))).Strict(),
            progress, now, sampled);

    public string Description(DateTimeZone zone)
        => Prediction.Match(
            Some: prediction => LocalText.Of("{0:-H:mm:ss} left, finishing {1:g}, {2} of {3} frames rendered",
                prediction.Remaining, prediction.Finish.InZone(zone).LocalDateTime, Completed, Total).Local,
            None: () => LocalText.Of("{0} of {1} frames rendered", Completed, Total).Local);

    private static QueueEstimate Estimated(Seq<(Seq<NodaTime.Duration> Times, long Count)> rows, QueueProgress progress, Instant now, bool sampled)
        => new(
            progress.Batch.Completed,
            rows.Sum(static row => row.Count),
            rows.Filter(static row => row.Count > row.Times.Count)
                .Traverse(row => (Rate(row.Times, sampled) || Mean(rows.Bind(static held => held.Times))).Map(each => each * (row.Count - row.Times.Count)))
                .As()
                .Map(static remaining => NodaTime.Duration.FromNanoseconds(remaining.Sum(static each => each.ToInt64Nanoseconds())))
                .Map(remaining => (remaining, now + remaining)),
            progress.Peak);

    private static Option<NodaTime.Duration> Rate(Seq<NodaTime.Duration> times, bool sampled)
        => sampled switch {
            true => times.At(1) || times.Head,
            false => Mean(times),
        };

    private static Option<NodaTime.Duration> Mean(Seq<NodaTime.Duration> times)
        => times switch {
            { IsEmpty: true } => None,
            _ => Some(NodaTime.Duration.FromNanoseconds(times.Average(static each => each.ToInt64Nanoseconds()))),
        };
}

internal sealed record RunReading(Option<WorkItem<QueueJob, QueueProgress>> Work, bool Alive, Option<QueueEstimate> Estimate, RenderFindings Findings) {
    public Seq<Guid> Planned { get; init; }
    public Seq<OutputName> Names { get; init; }

    public bool Running => Work.Exists(static item => item.Status is WorkStatus.Leased) && Alive;

    public bool Interrupted
        => Work.Exists(item => (item.Status, Alive, item.Checkpoint.IsSome) is (WorkStatus.Leased, false, _) or (WorkStatus.Ready or WorkStatus.Cancelled, _, true));

    // --- [ENTRIES]

    public Option<Progress> Of(Guid entry)
        => Work.Bind(item => item.Data.Entries
            .Map(static (held, index) => (Entry: held, Index: index))
            .Find(row => row.Entry.Id == entry)
            .Map(row => (Progress)new Progress.Running(Some((
                Done: item.Checkpoint.Bind(progress => progress.Batch.Takes.At(row.Index)).Map(static take => (long)take.Frames.Count).IfNone(0L),
                Total: (long)row.Entry.Sun.Map(static window => window.Frames.Count).IfNone(1))))));

    public Option<string> Missing(Guid entry)
        => Findings.Found
            .Filter(static found => found.Grade is CheckGrade.Refusal)
            .Find(found => found.Job.Bind(index => Planned.At(index)).Exists(planned => planned == entry))
            .Map(static found => found.Reason.Message);

    public RenderQueue Passing(RenderQueue queue)
        => queue with { Entries = queue.Entries.Map(held => Missing(held.Id).Map(_ => held with { Active = false }).IfNone(held)) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class KeptFrames {
    private static readonly FileExtension s_layers = FileExtension.Create(".exr");
    private static readonly FileExtension s_camera = FileExtension.Create(".json");
    private static readonly StoreCodec<CameraView> s_view = DictionaryCodec.Info<CameraView>();

    public static IO<Unit> Keep(Guid entry, GradedFrame frame, int longSide)
        => from folder in Folder
           from layers in frame.Keep(folder[Named(entry), s_layers], longSide)
           from camera in FilePublication.Write(folder[Named(entry), s_camera], frame.Camera, s_view)
           select unit;

    public static IO<Option<GradedFrame>> Find(RhinoDoc doc, Guid entry)
        => from folder in Folder
           from camera in FilePublication.Read(folder[Named(entry), s_camera], s_view)
           from stack in DarkroomEffect.Of(doc).Read.Bind(static held => IO.lift(held.Head.ToFin(Fault.Of(DarkroomReason.Missing, nameof(DarkroomEffect)))))
           from frame in camera.Traverse(view => GradedFrame.Read(new StackRun(Some(doc), stack) { Camera = Some(view) }, folder[Named(entry), s_layers])).As()
           select frame;

    public static IO<Unit> Drop(Seq<Guid> entries)
        => Folder.Bind(folder => entries
            .Bind(entry => Seq(folder[Named(entry), s_layers], folder[Named(entry), s_camera]))
            .MapM(static path => IO.lift(() => File.Delete(path.To())))
            .Map(static _ => unit));

    private static IO<FolderPath> Folder
        => IO.lift(static () => FolderPath.From(Directory.CreateDirectory(Path.Join(
            Environment.GetFolderPath(Environment.SpecialFolder.InternetCache), nameof(Darkroom), "Kept")).FullName));

    private static NamePart Named(Guid entry) => NamePart.Create(entry.ToString("N"));
}
