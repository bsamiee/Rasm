using System.Drawing;
using System.Globalization;
using System.Text;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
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
    public Option<Guid> Rendering { get; init; }
    public long Peak { get; init; }

    public static StoreCodec<QueueProgress> Codec { get; } = DictionaryCodec.Info<QueueProgress>();
}

internal sealed record QueueEstimate(long Completed, long Total, Option<(NodaTime.Duration Remaining, Instant Finish)> Prediction, long Memory) {

    // --- [FORECASTS]

    private HashMap<Guid, NodaTime.Duration> Times { get; init; }
    private Option<NodaTime.Duration> Average { get; init; }

    public Option<NodaTime.Duration> Time(QueuedRender entry) => (Times.Find(entry.Id) || Average).Map(time => time * entry.Frames);

    public static QueueEstimate Of(QueueJob job, QueueProgress progress, Instant now, bool sampled) {
        Seq<(Guid Id, Seq<NodaTime.Duration> Times, int Count, int Done)> rows = job.Entries.Map((entry, index) => {
            Option<TakeProgress> take = progress.Batch.Takes.At(index);
            Seq<Option<FrameTiming>> frames = take.Map(static held => held.Frames).IfNone([]);
            return (entry.Id, Times: frames.Somes().Map(static timing => timing.Setup + timing.Render + timing.Save).Strict(),
                Count: take.Exists(static held => held.SkippedAt.IsSome) ? frames.Count : entry.Frames, Done: frames.Count);
        }).Strict();
        Option<NodaTime.Duration> mean = Mean(rows.Bind(static row => row.Times));
        HashMap<Guid, NodaTime.Duration> times = toHashMap(rows.Choose(row =>
            (sampled ? row.Times.At(1) || row.Times.Head : Mean(row.Times)).Map(perFrame => (row.Id, perFrame))));
        Option<NodaTime.Duration> span = rows.Filter(static row => row.Count > row.Done)
            .Traverse(row => (times.Find(row.Id) || mean).Map(each => each * (row.Count - row.Done)))
            .As().Map(static remaining => remaining.Fold(NodaTime.Duration.Zero, static (total, each) => total + each));
        return new QueueEstimate(progress.Batch.Completed, rows.Sum(static row => (long)row.Count), span.Map(left => (left, now + left)), progress.Peak) {
            Times = times, Average = mean,
        };
    }

    public string Description(DateTimeZone zone, CultureInfo culture)
        => Prediction.Match(
            Some: prediction => DarkroomWords.Write(culture, "Night.Ready",
                ("span", DarkroomWords.FormatSpan(prediction.Remaining, culture)),
                ("clock", DarkroomWords.FormatClock(prediction.Finish, zone, culture))),
            None: () => DarkroomWords.Write(culture, "Morning.Headline", ("done", Completed), ("total", Total)));

    private static Option<NodaTime.Duration> Mean(Seq<NodaTime.Duration> times)
        => times.IsEmpty switch {
            true => None,
            false => Some(NodaTime.Duration.FromNanoseconds(Enumerable.Average(times, static each => each.ToInt64Nanoseconds()))),
        };
}

internal sealed record RunReading(Option<WorkItem<QueueJob, QueueProgress>> Work, bool Alive, Option<QueueEstimate> Estimate, RenderFindings Findings,
    Seq<Guid> Planned) {
    public Option<HashSet<Guid>> Retrying { get; init; }

    public Seq<OutputName> Names { get; init; }
    public Seq<Guid> Kept { get; init; }
    internal long PlannedFrames { get; init; }
    internal long PlannedBytes { get; init; }

    public Option<Guid> Rendering => Work.Filter(_ => Running).Bind(static item => item.Checkpoint).Bind(static held => held.Rendering);
    public HashMap<string, Seq<Guid>> Affected
        => toHashMap(Findings.Found
            .Choose(finding => from asset in finding.Asset from entry in finding.Job.Bind(index => Planned.At(index)) select (Asset: asset, Entry: entry))
            .GroupBy(static row => row.Asset, static row => row.Entry, StringComparer.Ordinal)
            .Select(static group => (group.Key, toSeq(group).Distinct().Strict())));
    public bool Paused { get; init; }
    public bool CanPause { get; init; }
    public Option<OtherRunSummary> OtherDocument { get; init; }
    public Seq<RenderFinding> MissingAssets
        => toSeq(Findings.Found.Filter(static finding => finding.Asset.IsSome && finding.Grade is CheckGrade.Refusal)
            .DistinctBy(static finding => finding.Asset));
    public QueueSettings Settings { get; init; } = new();

    public Option<(long MissingFrames, long MissingBytes)> SpaceShortage {
        get {
            long frames = PlannedFrames > 0 ? PlannedFrames : Planned.Count;
            return Findings.Found.Choose(finding => finding.Reason.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> {
                Reason: var reason,
                Subject: ValueTuple<FolderPath, long, long>(_, var free, var needed),
            } && reason == Some(RhinoReason.Unwritable) && needed > free
            ? Some((
                MissingFrames: PlannedBytes > 0 && PlannedFrames > 0
                    ? long.Clamp(long.CreateSaturating(((Int128)(needed - free) * PlannedFrames + PlannedBytes - 1) / PlannedBytes), 1L, PlannedFrames)
                    : long.Max(1L, frames),
                MissingBytes: needed - free))
            : None).Head;
        }
    }

    public bool Running => Work.Exists(static item => item.Status is WorkStatus.Leased) && Alive;

    public bool Interrupted
        => Paused || Work.Exists(item => (item.Status is WorkStatus.Leased && !Alive)
            || (item.Status is WorkStatus.Ready or WorkStatus.Cancelled && item.Checkpoint.IsSome));

    // --- [ENTRIES]

    public Option<Progress> Of(Guid entry)
        => _takes.Find(entry).Map(held => held.Take.Match(
            Some: take => take.Skipped.Match<Progress>(
                Some: static reason => new Progress.Failed(Error.New(reason)),
                None: () => take.Frames.Count >= held.Entry.Frames ? new Progress.Done()
                    : new Progress.Running(Some((Done: (long)take.Frames.Count, Total: (long)held.Entry.Frames)))),
            None: () => Rendering == Some(entry) ? new Progress.Running(None) : new Progress.Waiting()));

    public Option<TakeProgress> TakeOf(Guid entry) => _takes.Find(entry).Bind(static held => held.Take);

    public Option<string> Skipped(Guid entry) => TakeOf(entry).Bind(static take => take.Skipped);

    public HashMap<Guid, Seq<RenderFinding>> Refusals { get; } = toHashMap(Findings.Found.Filter(static finding => finding.Grade is CheckGrade.Refusal)
        .Choose(finding => finding.Job.Bind(index => Planned.At(index)).Map(id => (Id: id, Finding: finding)))
        .GroupBy(static row => row.Id, static row => row.Finding)
        .Select(static group => (group.Key, toSeq(group).Strict())));

    public Option<string> Missing(Guid entry) => Refusals.Find(entry).Bind(static rows => rows.Head).Map(static found => found.Reason.Message);

    public Option<NodaTime.Duration> Time(QueuedRender entry) => Estimate.Bind(estimate => estimate.Time(entry));

    public RenderQueue Passing(RenderQueue queue) => queue with { Entries = queue.Entries.Map(held => Missing(held.Id).Map(_ => held with { Active = false }).IfNone(held)) };

    public Option<string> Summary(DateTimeZone zone)
        => Work.Bind(item => (item.Status, item.Detail) switch {
            (WorkStatus.Ready, { IsSome: true } detail) => detail.Map(reason => DarkroomWords.Write(LocalText.Culture, "Run.Retries",
                ("clock", DarkroomWords.FormatClock(item.VisibleAt, zone, LocalText.Culture)), ("reason", reason))),
            (WorkStatus.Ready, _) => Some(DarkroomWords.Write(LocalText.Culture, "Run.Starts",
                ("clock", DarkroomWords.FormatClock(item.VisibleAt, zone, LocalText.Culture)), ("priority", item.Priority))),
            (WorkStatus.DeadLettered, var detail) => Some(DarkroomWords.Write(LocalText.Culture, "Notice.Queue.Exhausted",
                ("retries", item.Attempts), ("reason", detail.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Run.Stop"))))),
            (WorkStatus.Leased or WorkStatus.Completed or WorkStatus.Cancelled, _) => None,
        });

    private readonly HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> _takes = Work
        .Map(item => toHashMap(item.Data.Entries.Map((entry, index) => (entry.Id, (entry, item.Checkpoint.Bind(progress => progress.Batch.Takes.At(index)))))))
        .IfNone([]);

}

internal sealed record OtherRunSummary(uint DocumentSerial, string DocumentName, QueuedRender ActiveView, long Completed, long Total, Option<Instant> Finish);

// --- [OPERATIONS] ----------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class KeptSize {
    public static readonly KeptSize Picture = new(nameof(Picture), NamePart.Create(nameof(Picture)), static (side, _) => side);
    public static readonly KeptSize Print = new(nameof(Print), NamePart.Create(nameof(Print)), static (_, extent) => int.Max(extent.Width, extent.Height));

    public NamePart File { get; }

    [UseDelegateFromConstructor]
    public partial int Side(int picture, PixelExtent extent);
}

[SmartEnum<string>]
internal sealed partial class KeptSlot {
    public static readonly KeptSlot Current = new(nameof(Current), 0);
    public static readonly KeptSlot Previous = new(nameof(Previous), 1);

    public int Index { get; }
}

internal static class KeptFrames {

    // --- [PUBLICATION]

    private static readonly FileExtension s_layers = FileExtension.Create(".exr");

    public static IO<FolderPath> Folder => IO.lift(static () => Session.PlugIn.Bind(static plugin => FolderPath.From(Directory.CreateDirectory(Path.Join(plugin.SettingsDirectory, "Kept")).FullName)));

    public static IO<Unit> Keep(Guid entry, int moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default)
        => from number in IO.lift(SequenceNumber.From(moment))
           from folder in Folder
           from staging in IO.lift(() => FolderPath.From(Directory.CreateDirectory(Path.Join(folder.To(), $".{Guid.CreateVersion7():N}")).FullName))
           from published in (from written in toSeq(KeptSize.Items).MapM(size =>
                                  frame.Keep(DarkroomPlugIn.Clock, PathOf(staging, size), size.Side(side, frame.Extent), stamp))
                              from prior in IO.lift(() => Generations(folder, entry, Some(number.To())).Strict())
                              let last = prior.Head.Map(static row => row.Generation).IfNone(0L)
                              from available in IO.lift(Fault.Unless(last < long.MaxValue, DataReason.Invalid, (entry, number, last)))
                              from moved in IO.lift(() => {
                                  Directory.Move(staging.To(), Path.Join(Directory.CreateDirectory(Path.Join(folder.To(), entry.ToString("N"))).FullName,
                                      string.Create(CultureInfo.InvariantCulture, $"{number.To()}.{last + 1:D19}")));
                                  prior.Skip(KeptSlot.Previous.Index).Iter(static row => Directory.Delete(row.Folder.To(), recursive: true));
                              })
                              select unit).Ensuring(IO.lift(() => DeleteFolder(staging.To())))
           select unit;

    private static Unit DeleteFolder(string path) => Conversions.Present(Directory.Exists(path), path).Iter(static dir => Directory.Delete(dir, recursive: true));

    private static Seq<(SequenceNumber Moment, long Generation, FolderPath Folder)> Generations(FolderPath folder, Guid entry, Option<int> moment = default) {
        string path = Path.Join(folder.To(), entry.ToString("N"));
        string filter = moment.Map(static at => string.Create(CultureInfo.InvariantCulture, $"{at}.*")).IfNone("*");
        Seq<(SequenceNumber Moment, long Generation, FolderPath Folder)> rows = (Directory.Exists(path) ? toSeq(Directory.EnumerateDirectories(path, filter)) : [])
            .Choose(static directory =>
                int.TryParse(Path.GetFileNameWithoutExtension(directory), NumberStyles.None, CultureInfo.InvariantCulture, out int index)
                    && Path.GetExtension(directory) is ['.', .. var suffix]
                    && long.TryParse(suffix, NumberStyles.None, CultureInfo.InvariantCulture, out long generation) && generation > 0
                    && string.Equals(Path.GetFileName(directory), string.Create(CultureInfo.InvariantCulture, $"{index}.{generation:D19}"), StringComparison.Ordinal)
                    ? from number in SequenceNumber.From(index).ToOption()
                      from located in FolderPath.From(directory).ToOption()
                      select (Moment: number, Generation: generation, Folder: located)
                    : None);
        return moment.IsSome ? toSeq(rows.OrderByDescending(static row => row.Generation)) : rows;
    }

    private static FilePath PathOf(FolderPath folder, KeptSize size) => folder[size.File, s_layers];

    private static IO<Option<FilePath>> Located(Guid entry, int moment, KeptSize size, KeptSlot? slot, Option<DateTime> written = default)
        => Folder.Bind(folder => IO.lift(() => {
            Seq<FilePath> paths = Generations(folder, entry, Some(moment)).Map(row => PathOf(row.Folder, size));
            return written.Match(
                Some: at => paths.Find(path => File.GetLastWriteTimeUtc(path.To()) == at),
                None: () => paths.At((slot ?? KeptSlot.Current).Index));
        }));

    // --- [READING]

    public static IO<Option<GradedFrame>> Find(RhinoDoc doc, Guid entry, int moment, KeptSize size, KeptSlot? slot = default, Option<DateTime> written = default)
        => Located(entry, moment, size, slot, written).Bind(found => found.Traverse(path =>
            from stack in EffectList.State<DarkroomEffect, EffectChain>(doc)
            from run in DarkroomEffect.Definition.Run(Some(doc), stack)
            from frame in GradedFrame.Read(run with { Camera = None }, path)
            select frame).As());

    public static IO<Option<DateTime>> Written(Guid entry, int moment, KeptSize size, KeptSlot? slot = default)
        => Located(entry, moment, size, slot).Map(static found => found.Map(static path => File.GetLastWriteTimeUtc(path.To())));

    public static IO<Seq<(SequenceNumber Moment, DateTime At)>> Written(Guid entry, KeptSize size, KeptSlot? slot = default)
        => Folder.Bind(folder => IO.lift(() => toSeq(Generations(folder, entry)
            .GroupBy(static row => row.Moment).OrderBy(static group => group.Key.To())
            .SelectMany(group => group.OrderByDescending(static row => row.Generation).Skip((slot ?? KeptSlot.Current).Index).Take(1)
                .Select(row => (row.Moment, At: File.GetLastWriteTimeUtc(PathOf(row.Folder, size).To()))))).Strict()));

    public static IO<Option<DocumentStamp>> Stamp(Guid entry, int moment, KeptSize size) => Metadata<DocumentStamp>(entry, moment, size, nameof(DocumentStamp));

    public static IO<Option<T>> Metadata<T>(Guid entry, int moment, KeptSize size, string key)
        => from found in Located(entry, moment, size, KeptSlot.Current)
           from metadata in found.Traverse(static path => ImageFile.Metadata(path.To())).As()
           from stamp in IO.lift(metadata.Bind(file => file.Fields.Find(key)).Traverse(static text =>
               ((StoreCodec<T>)DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As())
           select stamp;

    public static IO<Seq<Guid>> Held(Seq<Guid> entries) => Folder.Bind(folder => IO.lift(() => entries.Filter(entry => !Generations(folder, entry).IsEmpty).Strict()));

    public static IO<Unit> Drop(Seq<Guid> entries) => entries.IsEmpty ? unitIO : Folder.Bind(folder => IO.lift(() => entries.Iter(entry => DeleteFolder(Path.Join(folder.To(), entry.ToString("N"))))));

    // --- [PICTURES]

    public static IO<GradedFrame> Patch(Guid entry, int moment, GradedFrame prior, IRenderedFrame patch, Rectangle region, int side,
        Option<DocumentStamp> stamp = default, int feather = 32) => Scopes.Transfer(prior.Patched(patch, region, feather, stamp), next => Keep(entry, moment, next, side, stamp).Map(_ => next));

    public static IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> PhonePicture(RhinoDoc doc, QueuedRender entry, EffectChain stack, int moment = 0)
        => Find(doc, entry.Id, moment, KeptSize.Picture).Bind(found => found.Traverse(frame =>
            (from kept in use(() => frame)
             from proxy in kept.Proxy(1280)
             from run in DarkroomEffect.Definition.Run(Some(doc), stack)
             from pixels in (run with { Depth = Some(OutputDepth.UInt8), Camera = Some(frame.Camera) }).Rendered(proxy)
             from codec in IO.lift(RasterCodec.Jpeg.Validated(82, JpegColor.Ratio420))
             from metadata in OutputTarget.Metadata(doc, Some(frame.Camera))
             from bytes in use(static () => new MemoryStream())
             from written in new ImageFile.Raster(pixels, Alpha: false, codec).Write(metadata, bytes)
             select (Filename: $"{entry.Id:N}.jpg", Picture: new ReadOnlyMemory<byte>(bytes.ToArray()))).Bracket()).As());
}
