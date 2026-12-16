using System.Globalization;
using Darkroom.Looks;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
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
            job.Entries
                .Map((entry, index) => (Frames: progress.Batch.Takes.At(index).Map(static take => take.Frames).IfNone([]), Count: (long)entry.Frames))
                .Map(static row => (
                    Times: row.Frames.Somes().Map(static timing => timing.Setup + timing.Render + timing.Save).Strict(),
                    Done: (long)row.Frames.Count,
                    row.Count))
                .Strict(),
            progress, now, sampled);

    public string Description(DateTimeZone zone)
        => Prediction.Match(
            Some: prediction => LocalText.Of("{0:-H:mm:ss} left, finishing {1:g}, {2} of {3} frames rendered",
                prediction.Remaining, prediction.Finish.InZone(zone).LocalDateTime, Completed, Total).Local,
            None: () => LocalText.Of("{0} of {1} frames rendered", Completed, Total).Local);

    private static QueueEstimate Estimated(Seq<(Seq<NodaTime.Duration> Times, long Done, long Count)> rows, QueueProgress progress, Instant now, bool sampled)
        => new(
            progress.Batch.Completed,
            rows.Sum(static row => row.Count),
            rows.Filter(static row => row.Count > row.Done)
                .Traverse(row => (Rate(row.Times, sampled) || Mean(rows.Bind(static held => held.Times))).Map(each => each * (row.Count - row.Done)))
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
        => times.IsEmpty switch {
            true => None,
            false => Some(NodaTime.Duration.FromNanoseconds(Enumerable.Average(times, static each => each.ToInt64Nanoseconds()))),
        };
}

internal sealed record RunReading(Option<WorkItem<QueueJob, QueueProgress>> Work, bool Alive, Option<QueueEstimate> Estimate, RenderFindings Findings) {
    public Seq<Guid> Planned { get; init; }
    public Seq<OutputName> Names { get; init; }
    public Seq<Guid> Kept { get; init; }

    public bool Running => Work.Exists(static item => item.Status is WorkStatus.Leased) && Alive;

    public bool Interrupted
        => Work.Exists(item => (item.Status, Alive, item.Checkpoint.IsSome) is (WorkStatus.Leased, false, _) or (WorkStatus.Ready or WorkStatus.Cancelled, _, true));

    // --- [ENTRIES]

    public Option<Progress> Of(Guid entry)
        => Taken(entry).Map(static held => held.Take.Bind(static take => take.Skipped).Match(
            Some: static reason => (Progress)new Progress.Failed(Error.New(reason)),
            None: () => new Progress.Running(Some((Done: held.Take.Map(static take => (long)take.Frames.Count).IfNone(0L), Total: (long)held.Entry.Frames)))));

    public Option<string> Skipped(Guid entry) => Taken(entry).Bind(static held => held.Take).Bind(static take => take.Skipped);

    public Option<string> Missing(Guid entry)
        => Findings.Found
            .Filter(static found => found.Grade is CheckGrade.Refusal)
            .Find(found => found.Job.Bind(index => Planned.At(index)).Exists(planned => planned == entry))
            .Map(static found => found.Reason.Message);

    public RenderQueue Passing(RenderQueue queue) => queue with { Entries = queue.Entries.Map(held => Missing(held.Id).Map(_ => held with { Active = false }).IfNone(held)) };

    public Option<string> Summary(DateTimeZone zone)
        => Work.Bind(item => (item.Status, item.Detail) switch {
            (WorkStatus.Ready, { IsSome: true } detail) => Some(LocalText.Of("Retries at {0:t} after {1}", item.VisibleAt.InZone(zone).LocalDateTime, detail.IfNone("")).Local),
            (WorkStatus.Ready, _) => Some(LocalText.Of("Starts at {0:t} at priority {1}", item.VisibleAt.InZone(zone).LocalDateTime, item.Priority).Local),
            (WorkStatus.DeadLettered, var detail) => Some(LocalText.Of("Stopped after {0} attempts: {1}", item.Attempts, detail.IfNone("")).Local),
            (WorkStatus.Leased or WorkStatus.Completed or WorkStatus.Cancelled, _) => None,
        });

    private Option<(QueuedRender Entry, Option<TakeProgress> Take)> Taken(Guid entry)
        => Work.Bind(item => item.Data.Entries
            .Map(static (held, index) => (Entry: held, Index: index))
            .Find(row => row.Entry.Id == entry)
            .Map(row => (row.Entry, Take: item.Checkpoint.Bind(progress => progress.Batch.Takes.At(row.Index)))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class KeptSize {
    public static readonly KeptSize Picture = new(nameof(Picture), static (side, _) => side);
    public static readonly KeptSize Print = new(nameof(Print), static (_, extent) => int.Max(extent.Width, extent.Height));

    [UseDelegateFromConstructor]
    public partial int Side(int picture, PixelExtent extent);
}

internal static class KeptFrames {
    private static readonly FileExtension s_layers = FileExtension.Create(".exr");

    public static IO<Unit> Keep(Guid entry, int moment, GradedFrame frame, int side)
        => Folder.Bind(folder => toSeq(KeptSize.Items).MapM(size => frame.Keep(DarkroomPlugIn.Clock, folder[Named(entry, moment, size), s_layers], size.Side(side, frame.Extent))))
            .Map(static _ => unit);

    public static IO<Option<GradedFrame>> Find(RhinoDoc doc, Guid entry, int moment, KeptSize size)
        => from folder in Folder
           let layers = folder[Named(entry, moment, size), s_layers]
           from kept in IO.lift(() => Conversions.Present(File.Exists(layers.To()), layers))
           from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
           from run in DarkroomEffect.Definition.Run(Some(doc), stack)
           from frame in kept.Traverse(found => GradedFrame.Read(run, found)).As()
           select frame;

    public static IO<Option<DateTime>> Written(Guid entry, int moment, KeptSize size)
        => Folder.Bind(folder => IO.lift(() => Optional(new FileInfo(folder[Named(entry, moment, size), s_layers].To())).Filter(static info => info.Exists).Map(static info => info.LastWriteTimeUtc)));

    public static IO<Seq<Guid>> Held(Seq<Guid> entries)
        => Folder.Bind(folder => IO.lift(() => entries.Filter(entry => Directory.EnumerateFiles(folder.To(), Pattern(entry)).Any()).Strict()));

    public static IO<Unit> Drop(Seq<Guid> entries)
        => Folder.Bind(folder => entries.MapM(entry => IO.lift(() => toSeq(Directory.EnumerateFiles(folder.To(), Pattern(entry))).Iter(File.Delete)))).Map(static _ => unit);

    private static IO<FolderPath> Folder
        => IO.lift(static () => FolderPath.From(Directory.CreateDirectory(Path.Join(
            Environment.GetFolderPath(Environment.SpecialFolder.InternetCache), nameof(Darkroom), "Kept")).FullName));

    private static NamePart Named(Guid entry, int moment, KeptSize size)
        => NamePart.Create(string.Join('-', entry.ToString("N"), moment.ToString(CultureInfo.InvariantCulture), size.Key));

    private static string Pattern(Guid entry) => string.Concat(entry.ToString("N"), "-*", s_layers.To());
}
