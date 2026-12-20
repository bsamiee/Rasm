using Darkroom.Looks;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;

namespace Darkroom.Queue.Runs;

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

    internal bool InProgress => Running || Paused;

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

    public RenderQueue Passing(RenderQueue queue) {
        HashMap<Guid, Seq<RenderFinding>> refused = Refusals;
        return queue with { Entries = queue.Entries.Map(entry => refused.ContainsKey(entry.Id) ? entry with { Active = false } : entry) };
    }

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
