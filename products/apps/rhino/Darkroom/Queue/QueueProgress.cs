using System.Drawing;
using System.Globalization;
using System.Text;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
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
using Rasm.Presentation.Interfaces;
using Rhino;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueProgress(Instant Started, BatchProgress Batch) {
    public Option<Guid> Rendering { get; init; }
    public Option<SequenceNumber> Position { get; init; }
    public Option<Instant> FrameStarted { get; init; }
    public Option<Instant> DeliveringAt { get; init; }
    public bool RetrySealed { get; init; }
    public long Peak { get; init; }
    public HashMap<Guid, HashMap<int, KeptGeneration>> Generations { get; init; }
    public HashMap<Guid, EncodedBytes> Grades { get; init; }

    internal QueueProgress Kept(KeptGeneration frame)
        => this with { Generations = Generations.AddOrUpdate(frame.Entry, Generations.Find(frame.Entry).IfNone([]).AddOrUpdate(frame.Moment.To(), frame)) };

    internal HashMap<Guid, HashMap<int, KeptGeneration>> Committed(Seq<QueuedRender> entries)
        => toHashMap(entries.Zip(Batch.Takes).Choose(row => Generations.Find(row.First.Id)
            .Map(frames => (row.First.Id, toHashMap(row.Second.CompletedPositions.Choose(number =>
                frames.Find(number.To()).Map(frame => (number.To(), frame))))))));

    public static StoreCodec<QueueProgress> Codec { get; } = DictionaryCodec.Info<QueueProgress>();
}

internal sealed record QueueEstimate(long Completed, long Total, Option<(NodaTime.Duration Remaining, Instant Finish)> Prediction, long Memory) {

    // --- [FORECASTS]

    private HashMap<Guid, NodaTime.Duration> Times { get; init; }
    private HashMap<Guid, NodaTime.Duration> Remaining { get; init; }

    public Option<NodaTime.Duration> Time(Guid entry) => Times.Find(entry);

    public Option<NodaTime.Duration> Left(Guid entry) => Remaining.Find(entry);

    public static QueueEstimate Of(QueueJob job, QueueProgress progress, Instant now, bool sampled) {
        var rows = job.Entries.Map((entry, index) => {
            Option<TakeProgress> take = progress.Batch.Takes.At(index);
            Seq<Option<FrameTiming>> frames = take.Map(static held => held.Frames).IfNone([]);
            var samples = frames.Somes().Select(static timing => timing.Setup + timing.Render + timing.Save)
                .Where(static time => time > NodaTime.Duration.Zero)
                .Aggregate((Count: 0, Total: NodaTime.Duration.Zero, Sample: NodaTime.Duration.Zero), static (held, time) =>
                    (held.Count + 1, held.Total + time, held.Count < 2 ? time : held.Sample));
            return (entry.Id, Samples: samples,
                Count: take.Exists(static held => held.SkippedAt.IsSome) ? frames.Count : entry.Frames, Done: frames.Count);
        }).Strict();
        var measured = rows.Fold((Count: 0L, Total: NodaTime.Duration.Zero), static (all, row) =>
            (all.Count + row.Samples.Count, all.Total + row.Samples.Total));
        Option<NodaTime.Duration> mean = Mean(measured.Count, measured.Total);
        var timed = rows.Map(row => (row.Id, row.Count, row.Done,
            Measured: row.Samples.Total,
            Rate: (sampled ? Conversions.Present(row.Samples.Count > 0, row.Samples.Sample)
                : Mean(row.Samples.Count, row.Samples.Total)) || mean)).Strict();
        var pending = timed.Filter(static row => row.Count > row.Done).Strict();
        HashMap<Guid, NodaTime.Duration> remaining = toHashMap(pending.Choose(row => from each in row.Rate
                                                                                     let elapsed = progress.FrameStarted.Filter(_ => progress.Rendering == Some(row.Id)).Map(at => now - at).IfNone(NodaTime.Duration.Zero)
                                                                                     where elapsed < each
                                                                                     select (row.Id, each * (row.Count - row.Done) - NodaTime.Duration.Max(NodaTime.Duration.Zero, elapsed))));
        Option<NodaTime.Duration> span = Conversions.Present(!pending.IsEmpty && remaining.Count == pending.Count,
            remaining.Values.Aggregate(NodaTime.Duration.Zero, static (total, each) => total + each));
        return new QueueEstimate(progress.Batch.Completed, rows.Sum(static row => (long)row.Count), span.Map(left => (left, now + left)), progress.Peak) {
            Times = toHashMap(timed.Choose(row => row.Count == row.Done
                ? Conversions.Present(row.Measured > NodaTime.Duration.Zero, (row.Id, row.Measured))
                : row.Rate.Map(each => (row.Id, each * (row.Count - row.Done) + row.Measured)))),
            Remaining = remaining,
        };
    }

    public string Description(DateTimeZone zone, CultureInfo culture)
        => Prediction.Match(
            Some: prediction => DarkroomWords.Write(culture, "Night.Ready",
                ("span", DarkroomWords.FormatSpan(prediction.Remaining, culture)),
                ("clock", DarkroomWords.FormatClock(prediction.Finish, zone, culture))),
            None: () => DarkroomWords.Write(culture, "Morning.Headline", ("done", Completed), ("total", Total)));

    private static Option<NodaTime.Duration> Mean(long count, NodaTime.Duration total)
        => count > 0L ? Some(total / count) : None;
}

internal sealed record RunReading(Option<WorkItem<QueueJob, QueueProgress>> Work, bool Alive, Option<QueueEstimate> Estimate, RenderFindings Findings,
    Seq<Guid> Planned) {
    public Option<HashSet<Guid>> Retrying { get; init; }

    internal HashMap<Guid, KeptGeneration> Kept { get; init; }
    internal HashMap<Guid, KeptGeneration> RunPrints { get; init; }
    internal HashMap<Guid, KeptGeneration> AvailablePrints => Work.IsSome ? RunPrints : Kept;
    internal long PlannedFrames { get; init; }
    internal long PlannedBytes { get; init; }

    private Option<QueueProgress> Checkpoint => Work.Bind(static item => item.Checkpoint);
    private Option<QueueProgress> ActiveCheckpoint => Checkpoint.Filter(_ => Running);

    public Option<Guid> Rendering => ActiveCheckpoint.Bind(static held => held.Rendering);
    public Option<SequenceNumber> Position => ActiveCheckpoint.Bind(static held => held.Position);
    public bool Delivering => ActiveCheckpoint.Exists(static progress => progress.DeliveringAt.IsSome);
    public HashMap<string, Seq<Guid>> Affected => Checks.Affected;
    public bool Paused { get; init; }
    public bool CanPause { get; init; }
    public Option<RenderSessionState> CurrentRender { get; init; }
    public bool WaitingForParent { get; init; }
    public Option<OtherRunSummary> OtherDocument { get; init; }
    public Seq<RenderFinding> MissingAssets => Checks.MissingAssets;
    public QueueSettings Settings { get; init; } = new();

    public Option<(long MissingFrames, long MissingBytes)> SpaceShortage {
        get {
            long frames = PlannedFrames > 0 ? PlannedFrames : Planned.Count;
            return Findings.Found.Bind(finding => finding.Reason.FoldM(leaf => leaf is Fault<RhinoReason> {
                Reason: var reason,
                Subject: ValueTuple<FolderPath, long, long>(_, var free, var needed),
            } && reason == Some(RhinoReason.Unwritable) && needed > free
            ? Seq((
                MissingFrames: PlannedBytes > 0 && PlannedFrames > 0
                    ? long.Clamp(long.CreateSaturating(((Int128)(needed - free) * PlannedFrames + PlannedBytes - 1) / PlannedBytes), 1L, PlannedFrames)
                    : long.Max(1L, frames),
                MissingBytes: needed - free))
            : []).As()).Head;
        }
    }

    public bool Running => Work.Exists(static item => item.Status is WorkStatus.Leased) && Alive;

    public bool CanControlRenderer => Running && Work.Bind(static item => item.Owner).Exists(static owner => owner.IsCurrent());

    public bool Interrupted
        => Paused || Work.Exists(item => (item.Status is WorkStatus.Leased && !Alive)
            || (item.Status is WorkStatus.Ready or WorkStatus.Cancelled && item.Checkpoint.IsSome));

    public bool CanResume => !Running && (Interrupted || Work.Exists(static item => item.Status is WorkStatus.DeadLettered));

    public Seq<QueuedRender> Entries => Work.Map(static item => item.Data.Entries).IfNone([]);

    public HashMap<Guid, EncodedBytes> Grades => Work.Map(static item => item.Data.GradesAt(item.Checkpoint)).IfNone([]);

    public Fin<EffectChain> Grade(QueuedRender entry, LookLibrary looks, EffectChain stack)
        => Work.Match(Some: item => item.Data.Grade(entry, looks, stack, item.Checkpoint), None: () => entry.Stack(looks, stack));

    public bool HasKept(Guid entry) => AvailablePrints.ContainsKey(entry);

    public HashMap<Guid, HashMap<int, KeptGeneration>> Committed => Checkpoint.Map(progress => progress.Committed(Entries)).IfNone([]);

    public Option<KeptGeneration> Generation(Guid entry, int moment)
        => TakeOf(entry).Filter(take => take.CompletedPositions.Exists(position => position.To() == moment))
            .Bind(_ => Checkpoint.Bind(progress => progress.Generations.Find(entry)).Bind(frames => frames.Find(moment)));

    public bool CanRetry(Guid entry)
        => Work.Exists(item => item.Status switch {
            WorkStatus.Leased => Skipped(entry).IsSome && Retrying.Exists(requested => !requested.Contains(entry)),
            WorkStatus.Completed => Skipped(entry).IsSome || TakeOf(entry).Exists(static take => !take.Frames.IsEmpty) && !HasKept(entry),
            WorkStatus.Cancelled or WorkStatus.DeadLettered => Takes.Find(entry)
                .Exists(held => held.Take.Exists(take => take.Pending.IsNone && take.Frames.Count < held.Entry.Frames)),
            WorkStatus.Ready => false,
        });

    // --- [ENTRIES]

    public Option<Progress> Of(Guid entry)
        => Takes.Find(entry).Map(held => held.Take.Match(
            Some: take => take.Skipped.Match<Progress>(
                Some: static reason => new Progress.Failed(Error.New(reason)),
                None: () => take.Frames.Count >= held.Entry.Frames ? new Progress.Done()
                    : Rendering == Some(entry) ? new Progress.Running(Some((Done: (long)take.Frames.Count, Total: (long)held.Entry.Frames)))
                    : new Progress.Waiting()),
            None: () => Rendering == Some(entry) ? new Progress.Running(None) : new Progress.Waiting()));

    public Option<TakeProgress> TakeOf(Guid entry) => Takes.Find(entry).Bind(static held => held.Take);

    public Option<string> Skipped(Guid entry) => TakeOf(entry).Bind(static take => take.Skipped);

    public HashMap<Guid, Seq<RenderFinding>> Refusals => Checks.Refusals;

    public Option<string> Missing(Guid entry) => Refusals.Find(entry).Bind(static rows => rows.Head).Map(static found => found.Reason.Message);

    public Option<NodaTime.Duration> Time(QueuedRender entry) => Takes.Find(entry.Id)
        .Filter(held => (held.Entry with { Name = entry.Name, Active = entry.Active }) == entry)
        .Bind(_ => Estimate.Bind(estimate => estimate.Time(entry.Id)));

    public Option<NodaTime.Duration> Left(Guid entry) => Estimate.Bind(estimate => estimate.Left(entry));

    public RenderQueue Passing(RenderQueue queue) => queue with { Entries = queue.Entries.Map(held => Missing(held.Id).Map(_ => held with { Active = false }).IfNone(held)) };

    public Option<string> Summary(DateTimeZone zone)
        => Work.Bind(item => (item.Status, item.Detail) switch {
            (WorkStatus.Ready, _) when WaitingForParent => Some(DarkroomWords.Write(LocalText.Culture, "Run.WaitForExit")),
            (WorkStatus.Ready, { IsSome: true } detail) when item.VisibleAt > DarkroomPlugIn.Now => detail.Map(reason => DarkroomWords.Write(LocalText.Culture, "Run.Retries",
                ("clock", DarkroomWords.FormatClock(item.VisibleAt, zone, LocalText.Culture)), ("reason", reason))),
            (WorkStatus.Ready, _) when item.VisibleAt <= DarkroomPlugIn.Now && OtherDocument.IsSome
                => OtherDocument.Map(other => DarkroomWords.Write(LocalText.Culture, "Run.WaitingFor", ("doc", other.DocumentName))),
            (WorkStatus.Ready, var detail) when item.VisibleAt <= DarkroomPlugIn.Now => detail.Map(reason =>
                DarkroomWords.Write(LocalText.Culture, "Run.RetryAfter", ("reason", reason))) || Some(DarkroomWords.Write(LocalText.Culture, "Run.Queued")),
            (WorkStatus.Ready, _) => Some(DarkroomWords.Write(LocalText.Culture, "Run.Starts",
                ("clock", DarkroomWords.FormatClock(item.VisibleAt, zone, LocalText.Culture)), ("priority", item.Priority))),
            (WorkStatus.DeadLettered, var detail) => Some(DarkroomWords.Write(LocalText.Culture, "Notice.Queue.Exhausted",
                ("retries", item.Attempts), ("reason", detail.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Run.Stop"))))),
            (WorkStatus.Leased or WorkStatus.Completed or WorkStatus.Cancelled, _) => None,
        });

    private readonly (Option<WorkItem<QueueJob, QueueProgress>> Work, HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> Rows) _takes
        = (Work, Indexed(Work));

    private readonly (RenderFindings Findings, Seq<Guid> Planned, CheckIndex Index) _checks = (Findings, Planned, Indexed(Findings, Planned));

    private CheckIndex Checks => _checks.Findings == Findings && _checks.Planned == Planned ? _checks.Index : Indexed(Findings, Planned);

    private HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> Takes => _takes.Work == Work ? _takes.Rows : Indexed(Work);

    private static HashMap<Guid, (QueuedRender Entry, Option<TakeProgress> Take)> Indexed(Option<WorkItem<QueueJob, QueueProgress>> work)
        => work.Map(item => toHashMap(item.Data.Entries.Map((entry, index) =>
            (entry.Id, (entry, item.Checkpoint.Bind(progress => progress.Batch.Takes.At(index))))))).IfNone([]);

    private sealed record CheckIndex(HashMap<Guid, Seq<RenderFinding>> Refusals, HashMap<string, Seq<Guid>> Affected, Seq<RenderFinding> MissingAssets);

    private static CheckIndex Indexed(RenderFindings findings, Seq<Guid> planned) {
        Seq<(Guid Entry, RenderFinding Finding)> rows = findings.Found
            .Choose(finding => finding.Job.Bind(index => planned.At(index)).Map(entry => (entry, finding))).Strict();
        return new CheckIndex(
            toHashMap(rows.Filter(static row => row.Finding.Grade is CheckGrade.Refusal)
                .GroupBy(static row => row.Entry, static row => row.Finding).Select(static group => (group.Key, toSeq(group).Strict()))),
            toHashMap(rows.Choose(static row => row.Finding.Asset.Map(asset => (Asset: asset, row.Entry)))
                .GroupBy(static row => row.Asset, static row => row.Entry, StringComparer.Ordinal)
                .Select(static group => (group.Key, toSeq(group).Distinct().Strict()))),
            toSeq(findings.Found.Filter(static finding => finding.Asset.IsSome && finding.Grade is CheckGrade.Refusal)
                .DistinctBy(static finding => finding.Asset)).Strict());
    }

}

internal sealed record OtherRunSummary(Option<uint> DocumentSerial, string DocumentName, QueuedRender ActiveView, long Completed, long Total, Option<Instant> Finish);

// --- [OPERATIONS] ----------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class KeptSize {
    public static readonly KeptSize Picture = new(nameof(Picture), NamePart.Create(nameof(Picture)));
    public static readonly KeptSize Print = new(nameof(Print), NamePart.Create(nameof(Print)));

    public NamePart File { get; }
}

[SmartEnum<string>]
internal sealed partial class KeptSlot {
    public static readonly KeptSlot Current = new(nameof(Current), 0);
    public static readonly KeptSlot Previous = new(nameof(Previous), 1);

    public int Index { get; }
}

internal sealed record KeptGeneration(Guid Entry, SequenceNumber Moment, long Generation, DateTime Written);

internal static class KeptFrames {

    // --- [PUBLICATION]

    private static readonly FileExtension s_layers = FileExtension.Create(".exr");
    private static readonly Atom<HashMap<Guid, KeptGeneration>> s_latest = Atom(HashMap<Guid, KeptGeneration>());

    private static event EventHandler<KeptGeneration>? Published;

    internal static HostEvent<KeptGeneration> Changed { get; } =
        HostEvent.Of<KeptGeneration>(static handler => Published += handler, static handler => Published -= handler);

    internal static Option<long> Revision(Guid entry) => s_latest.Value.Find(entry).Map(static frame => frame.Generation);

    public static IO<FolderPath> Folder => IO.lift(static () => Session.PlugIn.Bind(static plugin => FolderPath.From(Directory.CreateDirectory(Path.Join(plugin.SettingsDirectory, "Kept")).FullName)));

    public static IO<Unit> Keep(Guid entry, int moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default)
        => IO.lift(SequenceNumber.From(moment)).Bind(number => Save(entry, number, frame, side, stamp)).Map(unit);

    internal static IO<KeptGeneration> Capture(TakeFrame take, Guid entry, int side, EffectChain grade, Option<DocumentStamp> stamp = default)
        => (from captured in stamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(take.Document))
            from run in DarkroomEffect.Definition.Run(Some(take.Document), grade)
            from frame in use(GradedFrame.Open(run, take))
            from kept in Save(entry, take.Moment.Number.IfNone(SequenceNumber.MinValue), frame, side, Some(captured))
            select kept).Bracket();

    internal static IO<KeptGeneration> Save(Guid entry, SequenceNumber moment, GradedFrame frame, int side, Option<DocumentStamp> stamp = default)
        => from valid in IO.lift(Fault.Unless(side > 0, RhinoReason.OutOfRange, side))
           from folder in Folder
           from saved in IO.liftAsync(env => Task.Run(async () =>
               await Staged(folder, entry, moment, frame, side, stamp).RunAsync(env).ConfigureAwait(false), env.Token))
           select saved;

    private static IO<KeptGeneration> Staged(FolderPath folder, Guid entry, SequenceNumber number, GradedFrame frame, int side, Option<DocumentStamp> stamp)
        => IO.lift(() => FolderPath.From(Directory.CreateDirectory(Path.Join(folder.To(), $".{Guid.CreateVersion7():N}")).FullName))
            .Using(staging => {
                int longSide = int.Max(frame.Extent.Width, frame.Extent.Height);
                return from full in frame.Keep(DarkroomPlugIn.Clock, staging[KeptSize.Print.File, s_layers], longSide, stamp)
                       from proxy in when(side < longSide,
                           frame.Keep(DarkroomPlugIn.Clock, staging[KeptSize.Picture.File, s_layers], side, stamp)).As()
                       from kept in FilePublication.Serialized(folder, EntryName(entry), (from last in IO.lift(() =>
                               Rows(folder, entry, Some(number.To())).Select(static row => row.Generation).DefaultIfEmpty().Max())
                                                                                          from available in IO.lift(Fault.Unless(last < long.MaxValue, StorageReason.Invalid, (entry, number, last)))
                                                                                          let generation = long.Max(last + 1, DarkroomPlugIn.Clock.GetUtcNow().UtcTicks)
                                                                                          from target in IO.lift(FolderPath.From(Path.Combine(MomentFolder(folder, entry, number.To()), Suffix(generation))))
                                                                                          from parent in IO.lift(() => Directory.CreateDirectory(MomentFolder(folder, entry, number.To())))
                                                                                          from published in FilePublication.PublishDirectory(staging, target)
                                                                                          from reference in IO.lift(() => Reference(entry, number, generation, target))
                                                                                          from changed in s_latest.SwapIO(frames => frames.AddOrUpdate(entry, reference))
                                                                                          from notified in IO.lift(() => Published?.Invoke(null, reference))
                                                                                          select reference).Uninterrupted)
                       select kept;
            },
                static staging => IO.lift(() => DeleteFolder(staging.To())));

    private static Unit DeleteFolder(string path) => Conversions.Present(Directory.Exists(path), path).Iter(static dir => Directory.Delete(dir, recursive: true));

    private static NamePart EntryName(Guid entry) => NamePart.Create(entry.ToString("N"));

    private static string EntryFolder(FolderPath folder, Guid entry) => Path.Join(folder.To(), EntryName(entry).To());

    private static string MomentsFolder(FolderPath folder, Guid entry) => Path.Join(EntryFolder(folder, entry), nameof(SequenceNumber));

    private static string MomentFolder(FolderPath folder, Guid entry, int moment)
        => Path.Join(MomentsFolder(folder, entry), moment.ToString(CultureInfo.InvariantCulture));

    private static string Suffix(long generation) => generation.ToString("D19", CultureInfo.InvariantCulture);

    private static string LegacyPath(FolderPath folder, Guid entry, int moment, string suffix)
        => Path.Join(EntryFolder(folder, entry), string.Create(CultureInfo.InvariantCulture, $"{moment}.{suffix}"));

    private static KeptGeneration Reference(Guid entry, SequenceNumber moment, long generation, FolderPath path)
        => new(entry, moment, generation, File.GetLastWriteTimeUtc(path[KeptSize.Print.File, s_layers].To()));

    private static System.Collections.Generic.IEnumerable<(SequenceNumber Moment, long Generation, FolderPath Folder)> Rows(FolderPath folder, Guid entry, Option<int> moment = default)
        => moment.Match(
            Some: at => Directories(MomentFolder(folder, entry, at)).Choose(directory => Generation(directory, at, Path.GetFileName(directory)))
                .Concat(Directories(EntryFolder(folder, entry), string.Create(CultureInfo.InvariantCulture, $"{at}.*")).Choose(Legacy)),
            None: () => Directories(MomentsFolder(folder, entry))
                .SelectMany(directory => int.TryParse(Path.GetFileName(directory), NumberStyles.None, CultureInfo.InvariantCulture, out int at)
                    ? Directories(directory).Choose(nested => Generation(nested, at, Path.GetFileName(nested))) : [])
                .Concat(Directories(EntryFolder(folder, entry)).Choose(Legacy)));

    private static Seq<string> Directories(string folder, string pattern = "*")
        => Directory.Exists(folder) ? toSeq(Directory.EnumerateDirectories(folder, pattern)) : [];

    private static Option<(SequenceNumber Moment, long Generation, FolderPath Folder)> Legacy(string directory)
        => int.TryParse(Path.GetFileNameWithoutExtension(directory), NumberStyles.None, CultureInfo.InvariantCulture, out int index)
            && Path.GetExtension(directory) is ['.', .. var suffix] ? Generation(directory, index, suffix) : None;

    private static Option<(SequenceNumber Moment, long Generation, FolderPath Folder)> Generation(string directory, int index, string suffix)
        => suffix.Length is 19 && long.TryParse(suffix, NumberStyles.None, CultureInfo.InvariantCulture, out long generation) && generation > 0
            ? from number in SequenceNumber.From(index).ToOption()
              from located in FolderPath.From(directory).ToOption()
              where File.Exists(located[KeptSize.Print.File, s_layers].To())
              select (number, generation, located)
            : None;

    private static FilePath PathOf(FolderPath folder, KeptSize size) {
        FilePath file = folder[size.File, s_layers];
        return size == KeptSize.Picture && !File.Exists(file.To()) ? folder[KeptSize.Print.File, s_layers] : file;
    }

    private static IO<T> Scanned<T>(Func<FolderPath, T> scan)
        => Folder.Bind(folder => IO.liftAsync(env => Task.Run(() => scan(folder), env.Token)));

    // --- [READING]

    internal static IO<(Option<KeptGeneration> Current, Option<KeptGeneration> Previous)> Pair(
        Guid entry, int moment, Option<KeptGeneration> pin = default)
        => Scanned(folder => {
            Seq<KeptGeneration> newest = toSeq(Frames(folder, entry, moment, pin).Take(2)).Strict();
            return (pin || newest.Head, newest.At(pin.IsSome ? 0 : 1));
        });

    private static System.Collections.Generic.IEnumerable<KeptGeneration> Frames(FolderPath folder, Guid entry, int moment, Option<KeptGeneration> before = default)
        => Rows(folder, entry, Some(moment)).Where(row => before.ForAll(kept => row.Generation < kept.Generation))
            .OrderByDescending(static row => row.Generation).Select(row => Reference(entry, row.Moment, row.Generation, row.Folder));

    internal static IO<Option<KeptGeneration>> At(Guid entry, int moment, KeptSlot? slot = default)
        => Scanned(folder => Optional(Frames(folder, entry, moment).ElementAtOrDefault((slot ?? KeptSlot.Current).Index)));

    internal static IO<Seq<KeptGeneration>> Index(Guid entry, KeptSlot? slot = default)
        => Scanned(folder => toSeq(Rows(folder, entry).GroupBy(static row => row.Moment)
            .OrderBy(static group => group.Key.To()).SelectMany(group => group.OrderByDescending(static row => row.Generation)
                .Skip((slot ?? KeptSlot.Current).Index).Take(1).Select(row => Reference(entry, row.Moment, row.Generation, row.Folder)))).Strict());

    private static IO<Option<FilePath>> Located(KeptGeneration kept, KeptSize size)
        => Scanned(folder => Located(folder, kept, size));

    private static Option<FilePath> Located(FolderPath folder, KeptGeneration kept, KeptSize size) {
        string suffix = Suffix(kept.Generation);
        string path = Path.Join(MomentFolder(folder, kept.Entry, kept.Moment.To()), suffix);
        return FolderPath.From(Directory.Exists(path) ? path : LegacyPath(folder, kept.Entry, kept.Moment.To(), suffix)).ToOption()
            .Filter(held => File.GetLastWriteTimeUtc(held[KeptSize.Print.File, s_layers].To()) == kept.Written)
            .Map(held => PathOf(held, size))
            .Filter(static file => File.Exists(file.To()));
    }

    private static IO<Option<FilePath>> Located(Guid entry, int moment, KeptSize size, KeptSlot? slot = default)
        => Scanned(folder => Optional(Frames(folder, entry, moment).ElementAtOrDefault((slot ?? KeptSlot.Current).Index))
            .Bind(kept => Located(folder, kept, size)));

    internal static IO<Option<GradedFrame>> Find(RhinoDoc doc, KeptGeneration kept, KeptSize size)
        => Read(doc, Located(kept, size));

    public static IO<Option<GradedFrame>> Find(RhinoDoc doc, Guid entry, int moment, KeptSize size, KeptSlot? slot = default)
        => Read(doc, Located(entry, moment, size, slot));

    private static IO<Option<GradedFrame>> Read(RhinoDoc doc, IO<Option<FilePath>> located)
        => located.Bind(found => found.Traverse(path =>
            from run in DarkroomEffect.Definition.Run(Some(doc), EffectChain.Empty)
            from frame in GradedFrame.Read(run with { Camera = None }, path)
            select frame).As());

    public static IO<Option<DocumentStamp>> Stamp(Guid entry, int moment, KeptSize size) => Metadata<DocumentStamp>(entry, moment, size, nameof(DocumentStamp));

    public static IO<Option<T>> Metadata<T>(Guid entry, int moment, KeptSize size, string key)
        => Metadata(Located(entry, moment, size), file => Field<T>(file, key)).Map(static value => value.Flatten());

    internal static IO<Option<T>> Metadata<T>(KeptGeneration kept, KeptSize size, Func<FileMetadata, Fin<T>> read)
        => Metadata(Located(kept, size), read);

    private static IO<Option<T>> Metadata<T>(IO<Option<FilePath>> located, Func<FileMetadata, Fin<T>> read)
        => from found in located
           from metadata in found.Traverse(static path => ImageFile.Metadata(path.To())).As()
           from value in IO.lift(metadata.Traverse(read).As())
           select value;

    public static Fin<Option<T>> Field<T>(FileMetadata file, string key)
        => file.Fields.Find(key).Traverse(static text =>
            ((StoreCodec<T>)DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As();

    internal static IO<(HashMap<Guid, KeptGeneration> Kept, HashMap<Guid, KeptGeneration> RunPrints)> ReadIndex(
        Seq<Guid> entries, HashMap<Guid, HashMap<int, KeptGeneration>> committed = default)
        => entries.IsEmpty && committed.IsEmpty ? IO.pure((Kept: HashMap<Guid, KeptGeneration>(), RunPrints: HashMap<Guid, KeptGeneration>())) :
           from cached in s_latest.ValueIO
           from index in Scanned(folder => {
               bool Present(KeptGeneration frame) => Located(folder, frame, KeptSize.Print).IsSome;
               HashMap<Guid, KeptGeneration> kept = toHashMap(entries.Choose(entry => (cached.Find(entry).Filter(Present)
                   || toSeq(Rows(folder, entry).OrderByDescending(static row => row.Generation)).Head.Map(row =>
                       Reference(entry, row.Moment, row.Generation, row.Folder))).Map(frame => (entry, frame))));
               HashMap<Guid, KeptGeneration> run = toHashMap(committed.AsIterable().Choose(row =>
                   toSeq(row.Value.Values.OrderBy(static frame => frame.Moment.To())).Find(Present).Map(frame => (row.Key, frame))));
               return (Kept: kept, RunPrints: run);
           })
           from stored in s_latest.SwapMaybeIO(current => {
               HashMap<Guid, KeptGeneration> next = entries.Filter(entry => current.Find(entry) == cached.Find(entry))
                   .Fold(current, (found, entry) => index.Kept.Find(entry).Match(Some: frame => found.AddOrUpdate(entry, frame), None: () => found.Remove(entry)));
               return Conversions.Present(next != current, next);
           })
           select index;

    public static IO<Unit> Drop(Seq<Guid> entries) => entries.IsEmpty ? unitIO : Folder.Bind(folder => entries.Distinct().IterM(entry =>
        FilePublication.Serialized(folder, EntryName(entry),
            IO.lift(() => DeleteFolder(EntryFolder(folder, entry))) >> s_latest.SwapIO(frames => frames.Remove(entry)).Map(unit))));

    // --- [PICTURES]

    public static IO<GradedFrame> Patch(Guid entry, int moment, GradedFrame prior, IRenderedFrame patch, Rectangle region, int side,
        Option<DocumentStamp> stamp = default, int feather = 32) => Scopes.Transfer(prior.Patched(patch, region, feather, stamp), next => Keep(entry, moment, next, side, stamp).Map(_ => next));

    public static IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> PhonePicture(RhinoDoc doc, KeptGeneration print, EffectChain stack)
        => Find(doc, print, KeptSize.Picture).Bind(found => found.Traverse(frame =>
            (from kept in use(() => frame)
             from run in DarkroomEffect.Definition.Run(Some(doc), stack)
             from pixels in kept.Proxy(1280, proxy => (run with { Depth = Some(OutputDepth.UInt8), Camera = Some(kept.Camera) }).Rendered(proxy))
             from codec in IO.lift(RasterCodec.Jpeg.Validated(82, JpegColor.Ratio420))
             from metadata in OutputTarget.Metadata(doc, Some(frame.Camera))
             from bytes in use(static () => new MemoryStream())
             from written in new ImageFile.Raster(pixels, Alpha: false, codec).Write(metadata, bytes)
             select (Filename: $"{print.Entry:N}.jpg", Picture: new ReadOnlyMemory<byte>(bytes.ToArray()))).Bracket()).As());
}
