using System.ComponentModel.DataAnnotations;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Darkroom.Interface;
using Darkroom.Looks;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Sqlite;
using Rasm.Hosting;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Mounting;
using Rhino;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueHeartbeat(NodaTime.Duration Interval, [property: Range(1, 1000)] int Misses) {
    public NodaTime.Duration Silence => Interval * Misses;
}

internal sealed record QueueSettings : IDomains<QueueSettings> {
    public static Seq<DomainRule<QueueSettings>> Domains { get; } = [
        DomainRule.Of(static (QueueSettings settings) => settings.After,
            static _ => Seq<MachinePower>(new MachinePower.Sleep(), new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))),
    ];

    [Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    public QueueHeartbeat Heartbeat { get; init; } = new(NodaTime.Duration.FromSeconds(3), 10);
    public bool SampleEstimate { get; init; } = true;
    public bool KeepAwake { get; init; } = true;
    public Option<MachinePower> After { get; init; }
    public NoticeSettings Notices { get; init; } = NoticeSettings.Default;
    public long DiskReserve { get; init; } = 256L << 20;
    [Range(1, int.MaxValue)] public int KeptSide { get; init; } = 1920;
    public TakeFailure Failure { get; init; } = new TakeFailure.Last();
}

internal closed record RunAct {
    internal sealed record Now(QueuedRender Entry) : RunAct;

    internal sealed record Patch(QueuedRender Entry, KeptGeneration Source, RenderRegion.Share Region) : RunAct;

    internal sealed record Pause : RunAct;

    internal sealed record Continue : RunAct;

    internal sealed record Retry(Guid Entry) : RunAct;

    internal sealed record Start(QueueTarget Target) : RunAct;

    internal sealed record Resume : RunAct;

    internal sealed record Stop : RunAct;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class QueueRun {

    // --- [STATE]

    private const string Renders = "renders";
    private const string JobVariable = "RENDER_JOB";

    private static readonly Atom<HashMap<WorkId, Execution>> s_executions = Atom(HashMap<WorkId, Execution>());
    private static readonly Atom<HashMap<string, Guid>> s_workers = Atom(HashMap<string, Guid>());
    private static readonly Atom<long> s_beats = Atom(0L);
    private static readonly Ref<Option<ForkIO<Unit>>> s_after = Ref(Option<ForkIO<Unit>>.None);
    private static readonly Ref<Option<Owned<Store>>> s_store = Ref(Option<Owned<Store>>.None);
    private static readonly SemaphoreSlim s_storeGate = new(1);

    private static IO<QueueSettings> Settings => DarkroomSettings.Stored.Read.Map(static settings => settings.Queue);

    private static IO<Instant> Clock => IO.lift(static () => DarkroomPlugIn.Now);

    private sealed class Execution(QueueJob job) {
        private readonly Atom<Option<TaskCompletionSource<Unit>>> _restart = Atom(Option<TaskCompletionSource<Unit>>.None);

        internal QueueJob Job { get; } = job;
        internal Atom<Option<RhinoDoc>> Document { get; } = Atom(Option<RhinoDoc>.None);
        internal Atom<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> Picture { get; } = Atom(Option<(string Filename, ReadOnlyMemory<byte> Picture)>.None);
        internal TaskCompletionSource<Unit> Stop { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal bool Paused => _restart.Value.IsSome;

        internal IO<Option<RenderSession>> Current => Document.ValueIO.Bind(static doc =>
            doc.Traverse(RenderJob.Current).As().Map(static session => session.Flatten()));

        internal IO<Unit> Toggle(Option<RenderSession> session, bool pause)
            => _restart.ValueIO.Bind(parked => parked.Match(
                Some: gate => when(!pause, IO.lift(() => ignore(gate.TrySetResult(unit)))).As(),
                None: () => session.Traverse(held => held.State.Map(state => (Session: held, State: state))).As()
                    .Bind(current => pause ? current.Match(
                        Some: row => row.State switch {
                            { Status: RenderStatus.Paused } => unitIO,
                            { Status: RenderStatus.Rendering, CanPause: true } => row.Session.SetPaused(paused: true),
                            { Status: RenderStatus.Rendering or RenderStatus.Initializing or RenderStatus.Waiting or RenderStatus.Quiescent } =>
                                Hold(Some(row.Session.Stop)),
                            _ => Hold(None),
                        },
                        None: () => Hold(None))
                        : current.Filter(static row => row.State.Status is RenderStatus.Paused)
                            .Traverse(static row => row.Session.SetPaused(paused: false)).As().Map(unit))));

        private IO<Unit> Hold(Option<IO<Unit>> stop)
            => (from gate in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
                from parked in _restart.SwapIO(current => current || Some(gate))
                from stopped in stop.Filter(_ => parked == Some(gate))
                    .Traverse(cancel => cancel | @catch(error => Withdraw(gate) >> IO.fail<Unit>(error))).As()
                select unit).Uninterrupted;

        private IO<Unit> Withdraw(TaskCompletionSource<Unit> gate)
            => _restart.SwapIO(current => current.Filter(held => held != gate)).Map(unit);

        internal IO<Unit> AwaitTurn
            => _restart.ValueIO.Bind(parked => parked.Traverse(gate => Session.Waited(gate.Task.WaitAsync).Ensuring(Withdraw(gate))).As().Map(unit));
    }

    // --- [READS]

    private sealed record StoreRevision((long Length, DateTime Created, DateTime Written) Database, (long Length, DateTime Created, DateTime Written) Journal);

    private sealed record CatalogRead(StoreRevision Revision, Instant Checked, Option<Instant> Updated, Seq<WorkItem<QueueJob, QueueProgress>> Items);

    private sealed record Inspection(long Revision, QueueJob Job, QueueTarget Target, QueueSettings Settings, bool OtherBusy, RenderFindings Findings, long Bytes);

    private sealed class Inspections {
        internal readonly Atom<long> Revision = Atom(0L);
        internal readonly Atom<Option<Inspection>> Last = Atom(Option<Inspection>.None);
        internal readonly Atom<bool> Visible = Atom(value: false);
    }

    private static readonly ConditionalWeakTable<RhinoDoc, Inspections> s_inspections = [];
    private static readonly Atom<(uint Serial, long Turn)> s_inspectionDemand = Atom((0u, 0L));
    private static readonly Atom<long> s_clock = Atom(0L);
    private static readonly Atom<Option<CatalogRead>> s_catalog = Atom(Option<CatalogRead>.None);
    private static readonly SemaphoreSlim s_catalogGate = new(1);
    private static readonly Channel<Unit> s_catalogChanged = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropWrite });

    private static readonly HostEvent<uint> s_preflightMarks = (RenderQueue.Marks + ContentEvent.Family.Of<ContentEvent>().Marks()
        + DocumentEvents.BlocksChanged.Marks() + DocumentEvents.MaterialsChanged.Marks()
        + DocumentEvents.PropertiesChanged.Marks() + DocumentEvents.Saved.Marks()).Choose(serial =>
            Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Map(doc => {
                _ = s_inspections.GetValue(doc, static _ => new Inspections()).Revision.Swap(static value => value + 1);
                return serial;
            }));

    public static ReadModel<RunReading> Reading { get; } = new(s_preflightMarks + HostEvent.Of(s_inspectionDemand).Choose(static mark => Some(mark.Serial)), Read) {
        AllDocuments = HostEvent.Of(s_beats).Signal() + HostEvent.Of(s_clock).Signal() + RenderJob.Changed
            + KeptFrames.Changed.Signal()
            + RenderingEvent.Events.Of<RenderingEvent.EngineStateChanged>().Signal(),
    };

    private static IO<Unit> Pulse => s_catalog.ValueIO.Bind(cached =>
        cached.Exists(held => held.Items.Exists(static item => item.Status is WorkStatus.Leased or WorkStatus.Ready))
            ? Settings.Bind(settings => IO.yieldFor(settings.Heartbeat.Interval.ToTimeSpan())) >> s_clock.SwapIO(static count => count + 1).Map(unit)
            : IO.liftVAsync(env => s_catalogChanged.Reader.ReadAsync(env.Token))).Repeat();

    private static IO<Unit> WatchCatalog
        => from file in Location
           from path in IO.lift(FilePath.From(file))
           let name = Path.GetFileName(path.To())
           from watch in Scopes.Acquired(IO.lift(() => new FileSystemWatcher(Directory.CreateDirectory(path.Folder.To()).FullName) {
               Filters = { name, name + "-wal" },
               NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size,
           }), static watcher => IO.lift(watcher.Dispose))
           let marks = HostEvent.Of<FileSystemEventArgs>(handler => watch.Changed += handler.Invoke, handler => watch.Changed -= handler.Invoke)
               + HostEvent.Of<FileSystemEventArgs>(handler => watch.Created += handler.Invoke, handler => watch.Created -= handler.Invoke)
               + HostEvent.Of<FileSystemEventArgs>(handler => watch.Deleted += handler.Invoke, handler => watch.Deleted -= handler.Invoke)
           let moved = HostEvent.Of<RenamedEventArgs>(handler => watch.Renamed += handler.Invoke, handler => watch.Renamed -= handler.Invoke)
           let overflow = HostEvent.Of<ErrorEventArgs>(handler => watch.Error += handler.Invoke, handler => watch.Error -= handler.Invoke)
           from watching in (marks.Signal() + moved.Signal() + overflow.Signal()).PerTurn().Within(_ => s_beats.SwapIO(static count => count + 1).Map(unit))
           from enabled in IO.lift(() => ignore(watch.EnableRaisingEvents = true))
           select unit;

    internal static IO<Unit> Observe(RhinoDoc doc, ShownInterface<DarkroomState> panel) {
        Inspections cache = s_inspections.GetValue(doc, static _ => new Inspections());
        static bool Demanded(SessionState state) => !state.Hidden && state.Layout.Tool == DarkroomInterface.Views
            && state.Layout.Panel != PanelState.Closed && state.Layout.Panel != PanelState.Collapsed;
        IO<Unit> Changed(SessionState state)
            => from prior in cache.Visible.ValueIO
               let demanded = Demanded(state)
               from shown in when(prior != demanded, cache.Visible.SwapIO(_ => demanded).Map(unit) >> RefreshPreflight(doc)).As()
               select unit;
        return HostEvent.Of(panel.Session.Changed).Distinct(static _ => unit, Demanded).Within(Changed)
            >> HostEvent.Of(LookLibrary.Of(doc).Changed).PerTurn().Within(_ => cache.Visible.ValueIO.Bind(visible => visible ? RefreshPreflight(doc) : unitIO))
            >> panel.Session.Shown.Bind(Changed);
    }

    internal static IO<Unit> RefreshPreflight(RhinoDoc doc)
        => from cache in IO.lift(() => s_inspections.GetValue(doc, static _ => new Inspections()))
           from marked in cache.Revision.SwapIO(static version => version + 1)
           from published in s_inspectionDemand.SwapIO(mark => (doc.RuntimeSerialNumber, mark.Turn + 1))
           select unit;

    internal static IO<RenderFindings> Preflight(RhinoDoc doc, RenderQueue queue)
        => from settings in Settings
           from job in QueueJob.Of(doc, queue)
           from plan in QueuePlan.Inspect(doc, job, settings)
           from found in QueueChecks.Find(plan, job, queue.Target, settings)
           select found;

    private static Rasm.Storage.Operation<Seq<WorkItem<QueueJob, QueueProgress>>> Items(WorkFilter? filter = null) => Work.Inspect(Renders, QueueJob.Codec, QueueProgress.Codec, Optional(filter));

    private static Rasm.Storage.Operation<Seq<WorkSummary>> Summaries(WorkFilter? filter = null) => Work.Inspect(Renders, Optional(filter));

    private static string RetryQueue(WorkId batch) => $"{Renders}/{batch.To():N}";

    private static Rasm.Storage.Operation<Seq<WorkItem<Guid, Guid>>> RetryRequests(WorkId batch)
        => Work.Inspect(RetryQueue(batch), DictionaryCodec.Info<Guid>(), DictionaryCodec.Info<Guid>(), new WorkFilter(Status: Some(WorkStatus.Ready)));

    private static IO<Unit> Release(QueueSettings settings, WorkId id, ReleaseAction action) => Stored(settings, store => store.Run(Work.Release(Renders, id, action))).Map(unit);

    private static IO<RunReading> Read(RhinoDoc doc)
        => from settings in Settings
           from queue in RenderQueue.Read(doc)
           from job in QueueJob.Of(doc, queue)
           from items in Catalog(settings)
           from now in Clock
           from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           let groups = items.Partition(item => belongs(item.Data))
           let own = groups.First
           let work = own.Filter(static item => item.Status is WorkStatus.Leased).Last
               || own.Filter(static item => item.Status is WorkStatus.Ready).Last || own.Last
           from alive in work.Filter(static item => item.Status is WorkStatus.Leased).Traverse(item => Alive(item, settings, now)).As()
           from waiting in work.Filter(static item => item.Status is WorkStatus.Ready).Bind(static item => item.Data.Parent).Traverse(Alive).As()
           from other in Other(groups.Second, settings, now)
           from local in ExecutionOf(work)
           from session in Current(doc, work.Filter(static item => item.Status is WorkStatus.Leased), local)
           from state in session.Traverse(static held => held.State).As()
           let busy = alive.Exists(static current => current)
           from visible in IO.lift(() => s_inspections.GetValue(doc, static _ => new Inspections())).Bind(static cache => cache.Visible.ValueIO)
           from planned in !visible || busy || session.IsSome || work.Exists(static row => row.Status is WorkStatus.Ready)
               ? IO.pure((Findings: new RenderFindings([]), RequiredBytes: 0L)) : Measured(doc, job, queue.Target, settings, other.IsSome)
           from retries in work.Filter(item => busy && item.Checkpoint.ForAll(static progress => !progress.RetrySealed))
               .Traverse(item => Stored(settings, store => store.Run(RetryRequests(item.Id)))
                   .Map(static pending => toHashSet(pending.Map(static request => request.Data)))).As()
           let entries = (queue.Entries + work.Map(static row => row.Data.Entries).IfNone([])).Map(static entry => entry.Id).Distinct().Strict()
           from index in KeptFrames.ReadIndex(entries, work.Bind(static row => row.Checkpoint.Map(progress => progress.Committed(row.Data.Entries))).IfNone([]))
           select new RunReading(work, busy, work.Bind(item => item.Checkpoint.Map(progress => QueueEstimate.Of(item.Data, progress, now, sampled: false))),
               planned.Findings, job.Entries.Map(static entry => entry.Id).Strict()) {
               Retrying = retries,
               PlannedFrames = job.Entries.Sum(static entry => (long)entry.Frames),
               PlannedBytes = planned.RequiredBytes,
               Kept = index.Kept,
               RunPrints = index.RunPrints,
               Settings = settings,
               OtherDocument = other,
               Paused = state.Exists(static held => held.Status is RenderStatus.Paused) || local.Exists(static held => held.Paused),
               CanPause = state.Exists(static held => held.CanPause),
               CurrentRender = state,
               WaitingForParent = waiting.IfNone(noneValue: false),
           };

    private static IO<(RenderFindings Findings, long RequiredBytes)> Measured(RhinoDoc doc, QueueJob job, QueueTarget target, QueueSettings settings, bool otherBusy)
        => from cache in IO.lift(() => s_inspections.GetValue(doc, static _ => new Inspections()))
           from revision in cache.Revision.ValueIO
           from current in cache.Last.ValueIO
           from measured in current.Filter(held => held.Revision == revision && held.Job == job && held.Target == target
               && held.Settings == settings && held.OtherBusy == otherBusy).Match(Some: IO.pure, None: () =>
               (from plan in QueuePlan.Inspect(doc, job, settings)
                from found in QueueChecks.Measured(plan, job, target, settings, otherBusy ? Seq(StandardCheck.RhinoIdle) : [])
                select new Inspection(revision, job, target, settings, otherBusy, found.Findings, found.RequiredBytes))
                   | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => IO.pure(new Inspection(revision, job, target, settings,
                       otherBusy, new RenderFindings([new RenderFinding(CheckGrade.Refusal, error) { Job = error is Fault<DarkroomReason> fault ? fault.Index : None }]), 0L))))
           from stored in cache.Last.SwapMaybeIO(prior => Conversions.Present(prior.ForAll(held => held.Revision <= measured.Revision) && prior != Some(measured), Some(measured)))
           select (measured.Findings, measured.Bytes);

    private static IO<Seq<WorkItem<QueueJob, QueueProgress>>> Catalog(QueueSettings settings)
        => from revision in Revision
           from current in s_catalog.ValueIO
           from items in current.Filter(held => held.Revision == revision).Match(Some: held => IO.pure(held.Items), None: () => Catalogued(settings))
           select items;

    private static IO<Seq<WorkItem<QueueJob, QueueProgress>>> Catalogued(QueueSettings settings)
        => (from turn in Scopes.Acquired(Session.Waited(token => s_catalogGate.WaitAsync(token).ToUnit()),
                static _ => IO.lift(() => ignore(s_catalogGate.Release())))
            from revision in Revision
            from now in Clock
            from cached in s_catalog.ValueIO
            let prior = cached.Filter(held => held.Checked <= now && held.Revision.Database.Created == revision.Database.Created)
            from items in cached.Filter(held => held.Revision == revision).Match(Some: held => IO.pure(held.Items), None: () =>
                from updated in revision.Database == default && revision.Journal == default ? IO.pure(Seq<WorkItem<QueueJob, QueueProgress>>())
                    : Stored(settings, store => store.Run(Items(new WorkFilter(UpdatedSince: prior.Bind(static held => held.Updated)))))
                let replaced = toHashSet(updated.Map(static item => item.Id))
                let merged = prior.Map(static held => held.Items).IfNone([]).Filter(item => !replaced.Contains(item.Id)) + updated
                let kept = Recent(merged)
                let latest = updated.Map(static item => item.UpdatedAt).Max<Seq, Instant>() || prior.Bind(static held => held.Updated)
                from saved in s_catalog.SwapIO(_ => Some(new CatalogRead(revision, now, latest, kept)))
                from woken in IO.lift(() => ignore(s_catalogChanged.Writer.TryWrite(unit)))
                select kept)
            select items).Bracket();

    private static Seq<WorkItem<QueueJob, QueueProgress>> Recent(Seq<WorkItem<QueueJob, QueueProgress>> rows) {
        var split = rows.Partition(static row => row.Status is WorkStatus.Ready or WorkStatus.Leased);
        return toSeq((split.First + toSeq(split.Second.GroupBy(static item => {
            Option<FilePath> origin = item.Data.Origin || Conversions.Present(!item.Data.OwnedSnapshot, item.Data.Model).Flatten();
            return (Path: origin, Serial: origin.IsNone ? item.Data.Document : 0u, Author: origin.IsNone ? item.Data.Author : None);
        })).Choose(static group => Optional(group.MaxBy(static item => item.Id.To())))).OrderBy(static item => item.Id.To())).Strict();
    }

    private static IO<StoreRevision> Revision => Location.Bind(file => IO.liftAsync(() => Task.Run(() => new StoreRevision(FileRevision(file), FileRevision(file + "-wal")))));

    private static (long Length, DateTime Created, DateTime Written) FileRevision(string path)
        => new FileInfo(path) is { Exists: true } file ? (file.Length, file.CreationTimeUtc, file.LastWriteTimeUtc) : default;

    private static IO<Option<OtherRunSummary>> Other(Seq<WorkItem<QueueJob, QueueProgress>> items, QueueSettings settings, Instant now)
        => items.Filter(static item => item.Status is WorkStatus.Leased).MapM(item =>
            from alive in Alive(item, settings, now)
            from open in alive ? IO.lift(() => Origin(item.Data).Map(doc => (doc.RuntimeSerialNumber, doc.Name))).OnMainThread
                : IO.pure(Option<(uint RuntimeSerialNumber, string Name)>.None)
            from local in s_executions.ValueIO.Map(active => active.Find(item.Id))
            from session in local.Traverse(static row => row.Current).As()
            from render in session.Flatten().Traverse(static held => held.State).As()
            let progress = item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))
            let activeView = progress.Rendering.Bind(id => item.Data.Entries.Find(entry => entry.Id == id)) || item.Data.Entries.Head
            let name = open.Map(static doc => doc.Name) || (item.Data.Origin || item.Data.Model).Map(static model => Path.GetFileName(model.To()))
            let estimate = QueueEstimate.Of(item.Data, progress, now, sampled: false)
            let canPredict = local.Exists(static execution => execution.Document.Value.IsSome && !execution.Paused)
                && !render.Exists(static state => state.Status is RenderStatus.Paused) && progress.DeliveringAt.IsNone
            select activeView.Filter(_ => alive).Map(active => new OtherRunSummary(open.Map(static doc => doc.RuntimeSerialNumber),
                name.IfNone(() => DarkroomWords.Write(LocalText.Culture, "Night.OtherRhino")), active, estimate.Completed, estimate.Total,
                estimate.Prediction.Filter(_ => canPredict).Map(static prediction => prediction.Finish))))
            .Map(static rows => rows.Somes().Head);

    private static IO<bool> Alive(WorkItem<QueueJob, QueueProgress> item, QueueSettings settings, Instant now)
        => item.Owner
            .Filter(_ => item.HeartbeatAt.Exists(beat => now - beat < settings.Heartbeat.Silence))
            .Traverse(Alive)
            .As()
            .Map(static alive => alive.IfNone(noneValue: false));

    private static IO<bool> Alive(WorkerId owner)
        => owner.IsLocalAlive() | @catch(static error => error.IsType<Fault<StorageReason>>(), static _ => IO.pure(value: false));

    // --- [ACTS]

    public static IO<Unit> Act(RhinoDoc doc, RunAct act)
        => act switch {
            RunAct.Now now => Previewed(doc, now.Entry),
            RunAct.Patch patch => Patched(doc, patch.Entry, patch.Source, patch.Region),
            RunAct.Start start => RenderQueue.Read(doc).Bind(queue => Started(doc, queue, start.Target)),
            RunAct.Resume => Read(doc).Bind(reading => IO.lift(reading.Work.Filter(_ => reading.CanResume)
                .ToFin(Fault.Of(DarkroomReason.Missing, act))).Bind(item => Resumed(item.Id, item.Partition, reading.Settings))),
            RunAct.Retry retry => Retried(doc, retry.Entry),
            RunAct.Pause or RunAct.Continue or RunAct.Stop => Controlled(doc, act),
        };

    public static IO<Unit> ActivateOther(uint documentSerial)
        => from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(documentSerial), subject: documentSerial)).OnMainThread
           from focused in IO.lift(() => RhinoApp.SetFocusToMainWindow(doc)).OnMainThread
           from panel in DarkroomPanel.Interface.Show(doc, expand: true)
           from selected in panel.Session.Show(state => state with { Layout = state.Layout with { Tool = DarkroomInterface.Views } })
           select unit;

    private static IO<Unit> Controlled(RhinoDoc doc, RunAct act)
        => from settings in Settings
           from items in Stored(settings, static store => store.Run(Items(new WorkFilter(Statuses: [WorkStatus.Leased, WorkStatus.Ready]))))
           from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           let own = items.Filter(item => belongs(item.Data))
           let active = own.Filter(static item => item.Status is WorkStatus.Leased).Last
           from local in ExecutionOf(active)
           from action in act is RunAct.Stop
               ? (from cancelled in (active || own.Filter(static item => item.Status is WorkStatus.Ready).Last)
                      .Traverse(item => Release(settings, item.Id, new ReleaseAction.Cancel())).As()
                  from interrupted in local.Traverse(static held => IO.lift(() => ignore(held.Stop.TrySetResult(unit)))).As()
                  from stopped in when(active.IsNone, RenderJob.Current(doc).Bind(static found =>
                      found.Traverse(static held => held.Stop).As().Map(unit))).As()
                  from cleared in After(None)
                  select unit)
               : (from runner in IO.lift(local.ToFin(Fault.Of(RhinoReason.Unsupported, act)))
                  from session in runner.Current
                  from controlled in runner.Toggle(session, act is RunAct.Pause)
                  select unit)
           from changed in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static IO<Option<Execution>> ExecutionOf(Option<WorkItem<QueueJob, QueueProgress>> work)
        => s_executions.ValueIO.Map(active => work.Bind(row => active.Find(row.Id)));

    private static IO<Option<RenderSession>> Current(RhinoDoc doc, Option<WorkItem<QueueJob, QueueProgress>> leased, Option<Execution> local)
        => leased.IsNone ? RenderJob.Current(doc) : local.Map(static runner => runner.Current).IfNone(static () => IO.pure(Option<RenderSession>.None));

    internal static IO<Option<RenderSession>> Capture(RhinoDoc doc)
        => from belongs in IO.lift(() => Belongs(doc)).OnMainThread
           from rendering in s_executions.ValueIO.Map(active => toSeq(active.Values).Find(row => belongs(row.Job)))
           from session in rendering.Map(static row => row.Current).IfNone(() => RenderJob.Current(doc))
           select session;

    private static IO<Unit> Retried(RhinoDoc doc, Guid id)
        => from reading in Read(doc)
           from work in IO.lift(reading.Work.Filter(_ => reading.CanRetry(id)).ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from prior in IO.lift(work.Checkpoint.ToFin(Fault.Of(DarkroomReason.Missing, id)))
           from started in work.Status switch {
               WorkStatus.Leased => Requested(reading.Settings, work.Id, id),
               WorkStatus.Completed or WorkStatus.Cancelled or WorkStatus.DeadLettered =>
                   from entry in IO.lift(work.Data.Entries.Find(shot => shot.Id == id).ToFin(Fault.Of(DarkroomReason.Missing, id)))
                   from current in RenderQueue.Read(doc)
                   let remaining = work.Status is WorkStatus.Completed
                   let edited = current.Entries.Find(held => held.Id == id).IfNone(entry) with { Active = true }
                   let originals = remaining ? work.Data.Entries.Map(held => held.Id == id ? edited : held) : Seq(edited)
                   let continued = remaining ? Some(prior with {
                       Batch = new BatchProgress(prior.Batch.Takes.Map((held, index) => work.Data.Entries[index].Id == id
                           ? new TakeProgress(None, [], None) { PriorFailure = held.PriorFailure } : held).Strict()),
                       Generations = prior.Generations.Remove(id),
                       Grades = [],
                       Rendering = None,
                       Position = None,
                       FrameStarted = None,
                       DeliveringAt = None,
                       RetrySealed = false,
                   }) : None
                   from retried in Started(doc, current with { Entries = originals, Starts = None }, new QueueTarget.Here(),
                       continuation: continued, grades: remaining ? work.Data.GradesAt(work.Checkpoint).Remove(id) : [])
                   select unit,
               _ => IO.fail<Unit>(Fault.Of(DarkroomReason.Missing, id)),
           }
           select started;

    private static IO<Unit> Requested(QueueSettings settings, WorkId batch, Guid entry)
        => from accepted in Stored(settings, store => store.Run(Operation.Transaction(scoped =>
               from current in scoped.Run(Items(new WorkFilter(Id: Some(batch))))
               from ready in IO.lift(Fault.Unless(current.Exists(item => item.Status is WorkStatus.Leased
                   && item.Checkpoint.Exists(progress => !progress.RetrySealed
                       && progress.Batch.Takes.At(item.Data.Entries.FindIndex(shot => shot.Id == entry)).Exists(static take => take.SkippedAt.IsSome))),
                   DarkroomReason.Busy, batch))
               let key = entry.ToString("N")
               from submitted in scoped.Run(Work.Enqueue(RetryQueue(batch), key, entry, DictionaryCodec.Info<Guid>(), 1, dedupe: Some(new Dedupe(key))))
               select unit)))
           from changed in s_beats.SwapIO(static count => count + 1)
           select unit;

    private static BatchProgress Reopened(QueueJob job, BatchProgress progress, HashSet<Guid> requested)
        => new(progress.Takes.Map((take, index) => take.SkippedAt.IsSome && requested.Contains(job.Entries[index].Id)
            ? take with { SkippedAt = None, Attempts = 0 } : take).Strict());

    private static IO<Unit> Started(RhinoDoc doc, RenderQueue queue, QueueTarget target, Option<QueueProgress> continuation = default,
        HashMap<Guid, EncodedBytes> grades = default)
        => from camera in CameraRows.Stop(doc)
           from settings in Settings
           from draft in QueueJob.Of(doc, queue)
           let requested = draft with { DeliverOnComplete = target is QueueTarget.JobFile, Continuation = continuation, Target = Some(target), Failure = Some(settings.Failure), Grades = grades }
           from now in Clock
           from another in target is QueueTarget.Here or QueueTarget.OtherRhino { Quits: false }
               ? Stored(settings, static store => store.Run(Items(new WorkFilter(Statuses: [WorkStatus.Leased]))))
                   .Bind(items => Other(items.Filter(item => item.Data.Document != draft.Document), settings, now))
               : IO.pure(Option<OtherRunSummary>.None)
           from plan in QueuePlan.Inspect(doc, requested, settings)
           from findings in QueueChecks.Find(plan, requested, target, settings, another.IsSome ? Seq(StandardCheck.RhinoIdle) : [])
           let refused = Refused(findings)
           let runnable = plan.Entries.Exists(row => !refused.ContainsKey(row.Index))
           let job = requested with {
               Omitted = toHashMap(requested.Entries.Map((entry, index) => refused.Find(index).Map(reason => (entry.Id, reason))).Somes()),
               Grades = grades + toHashMap(plan.Entries.Map(static row => (row.Entry.Id, row.FrozenGrade))),
           }
           from accepted in IO.lift(runnable ? Global(findings).Accepted : findings.Accepted)
           from nonempty in IO.lift(() => Fault.Unless(!job.Entries.IsEmpty, DarkroomReason.NoActiveEntries, doc.Name)).OnMainThread
           from cautioned in IO.lift(() => Session.Logger.Iter(logger => findings.Found.Iter(found => Cautioned(logger, found.Reason.Message))))
           from ran in target switch {
               QueueTarget.Here => Submitted(doc, job, settings),
               QueueTarget.JobFile file => Packed(doc, job, file),
               QueueTarget.OtherRhino other => HandedOver(doc, job, other, settings),
           }
           select unit;

    private static IO<Unit> Packed(RhinoDoc doc, QueueJob job, QueueTarget.JobFile file)
        => from packed in job.Packed(doc, file.Folder, file.Stem)
           let text = DarkroomWords.Write(LocalText.Culture, "Queue.FileSaved", ("file", packed.File.To()))
           from logged in IO.lift(() => RhinoApp.WriteLine(text)).OnMainThread
           from panel in DarkroomPanel.Interface.Show(doc)
           from told in panel.Session.Tell(new Toast(text) {
               Action = Some((DarkroomWords.Write(LocalText.Culture, "Files.ShowInFinder"), FileViewer.Reveal([packed.File]))),
           })
           select unit;

    // --- [PREVIEWS]

    private static IO<Unit> Previewed(RhinoDoc doc, QueuedRender draft)
        => from camera in CameraRows.Stop(doc)
           from settings in Settings
           from queue in RenderQueue.Read(doc)
           let entry = queue.Equivalent(draft).Map(existing => draft with { Id = existing.Id }).IfNone(draft)
           from view in DarkroomState.ViewOf(doc).Read
           from current in LookLibrary.ReadWithGrade(doc)
           from grade in current.Looks.Resolve(doc, entry.Look, current.Grade.Stack)
           let moment = int.Clamp(view.Head.Bind(held => held.CameraFrame.Filter(frame => frame.Entry == entry.Id).Map(static frame => frame.Frame)
               || held.Entry.Filter(id => id == entry.Id).Map(_ => held.Moment)).IfNone(0), 0, int.Max(0, entry.Frames - 1))
           from job in entry.JobFor(doc)
           from selected in entry.PreviewMoment(doc, moment, job.Camera)
           from accepted in Accept(doc, job.ForMoment(selected.Moment, selected.Previous), settings)
           from added in unless(queue.Entries.Exists(held => held.Id == entry.Id), RenderQueue.Of(doc).Write(new Rasm.Presentation.Editing.Commit<RenderQueue>(
               DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), current => current.Added(entry)))).As()
           from started in Preview(
               from stamp in DocumentEvents.Stamp(doc)
               from saved in job.Take(doc, selected.Moment, selected.Previous, take =>
                   KeptFrames.Capture(take, entry.Id, settings.KeptSide, grade, Some(stamp)))
               from shown in ShowPrint(doc, saved.Entry, moment)
               select unit)
           select unit;

    private static IO<Unit> Patched(RhinoDoc doc, QueuedRender entry, KeptGeneration source, RenderRegion.Share area)
        => from camera in CameraRows.Stop(doc)
           from settings in Settings
           from matching in IO.lift(Fault.Unless(source.Entry == entry.Id, RhinoReason.Mismatched, (entry.Id, source)))
           from started in Preview(
               from found in KeptFrames.Find(doc, source, KeptSize.Print)
               from prior in use(IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, source))))
               from region in RenderSettingsSource.Read(doc, settings => use(() => settings.SafeFrame)
                   .Bind(safe => IO.lift(area.Of(prior.Camera.Pixels, safe))).Bracket())
               from cropped in IO.lift(prior.Camera.Cropped(region))
               let tile = entry.Job with {
                   View = Some<RenderView>(new RenderView.Active()),
                   Camera = Some(cropped),
                   Size = Some<RenderSize>(new RenderSize.Fixed(region.Size)),
                   Start = new RenderStart.Full(),
                   Overscan = 0d,
                   Closes = true,
               }
               from accepted in Accept(doc, tile, settings)
               from stamp in DocumentEvents.Stamp(doc)
               from merged in tile.Take(doc, new RenderMoment(Some(source.Moment), prior.Time), None, take =>
                   from run in DarkroomEffect.Definition.Run(Some(doc), EffectChain.Empty)
                   from rendered in use(GradedFrame.Open(run with { Working = prior.Working }, take))
                   from saved in use(KeptFrames.Patch(source.Entry, source.Moment.To(), prior, rendered, region, settings.KeptSide, Some(stamp)))
                   select unit)
               from shown in ShowPrint(doc, source.Entry, source.Moment.To())
               let share = (double)region.Width * region.Height / ((double)prior.Extent.Width * prior.Extent.Height)
               from said in IO.lift(() => RhinoApp.WriteLine(DarkroomWords.Write(LocalText.Culture, "Pill.Repaired",
                   ("share", share.ToString("P0", LocalText.Culture))))).OnMainThread
               select unit)
           select unit;

    private static IO<Unit> Accept(RhinoDoc doc, RenderJob job, QueueSettings settings)
        => RenderFindings.Of(new RenderPlan(doc, [job], []), Some(RenderCheck.Standard(settings.DiskReserve)))
            .Bind(findings => IO.lift(findings.Accepted));

    private static IO<Unit> ShowPrint(RhinoDoc doc, Guid entry, int moment)
        => DarkroomState.Write(doc, view => view with { Entry = Some(entry), Moment = moment, PinnedPrints = [] });

    private static IO<Unit> Preview(IO<Unit> render)
        => IO.lift(() => ignore(Session.StartAsync(render.Bracket().Ensuring(s_beats.SwapIO(static count => count + 1).Map(unit)))));

    private static IO<Unit> HandedOver(RhinoDoc doc, QueueJob job, QueueTarget.OtherRhino other, QueueSettings settings)
        => from saved in when(other.Quits, QueueChecks.Saved).As()
           from parent in other.Quits ? WorkerId.Current.Map(Some) : IO.pure(Option<WorkerId>.None)
           from packed in (job with { Parent = parent }).Packed(doc, other.Folder, other.Stem)
           from partition in IO.lift(packed.Job.Partition)
           from now in Clock
           from queued in Stored(settings, store => store.Run(Enqueued(packed.Job, partition, settings, now)))
           from key in IO.lift(Variable(JobVariable))
           from opened in RhinoProcess.Open(new RhinoStart {
               Hidden = true,
               BatchMode = true,
               Script = Some(Macro.Of(QueueCommands.RenderJob)),
               Environment = toHashMap(Seq((Key: key, Value: packed.File.To()))),
           })
           from quit in when(other.Quits, RhinoProcess.Quit.OnMainThread).As()
           select unit;

    private static IO<Unit> Resumed(WorkId id, string partition, QueueSettings settings)
        => from requeued in Stored(settings, store => store.Run(Operation.Transaction(scoped =>
               from items in scoped.Run(Summaries(new WorkFilter(Id: Some(id))))
               from current in IO.lift(items.Head.Filter(static held => held.Status is not WorkStatus.Completed)
                   .ToFin(Fault.Of(DarkroomReason.Missing, id)))
               from released in current.Status switch {
                   WorkStatus.Cancelled or WorkStatus.DeadLettered => scoped.Run(Work.Release(Renders, id, new ReleaseAction.Requeue(None))),
                   WorkStatus.Leased => scoped.Run(Work.Release(Renders, id, new ReleaseAction.Reclaim(Some(settings.Heartbeat.Silence)))),
                   WorkStatus.Ready => IO.pure(value: true),
                   WorkStatus.Completed => IO.pure(value: false),
               }
               from valid in IO.lift(Fault.Unless(released, DarkroomReason.Busy, id))
               select unit)))
           from started in IO.lift(() => ignore(Session.StartAsync(Worked(partition, settings))))
           select unit;

    // --- [RUNS]

    private static IO<Unit> Submitted(RhinoDoc doc, QueueJob job, QueueSettings settings)
        => from saved in job.Snapshot(doc)
           from submitted in (from partition in IO.lift(saved.Partition)
                              from now in Clock
                              from queued in Stored(settings, store => store.Run(Enqueued(saved, partition, settings, now)))
                              select (Partition: partition, Outcome: queued))
               .Ensuring(result => result.Match(Succ: submitted => submitted.Outcome is WriteOutcome<WorkId>.Created ? unitIO : saved.ReleaseSnapshot,
                   Fail: _ => Stored(settings, store => store.Run(Items(new WorkFilter(
                           Partition: saved.Partition.ToOption(),
                           Statuses: [WorkStatus.Ready, WorkStatus.Leased]))))
                       .Bind(items => when(!items.Exists(item => item.Data.Model == saved.Model), saved.ReleaseSnapshot).As())))
               .Bind(submitted => when(submitted.Outcome is WriteOutcome<WorkId>.Created,
                   IO.lift(() => ignore(Session.StartAsync(Worked(submitted.Partition, settings))))).As()
                   >> s_beats.SwapIO(static count => count + 1).Map(unit)).Uninterrupted
           select unit;

    private static IO<Unit> Worked(string partition, QueueSettings settings) {
        IO<Unit> work = IO.liftAsync(env => Task.Run(async () => await OpenStore(settings).Using(store =>
            WorkerId.Current.Bind(worker => Monad.recur(WaitDelay(settings), delay => Leasing(store, worker, partition, settings, delay)).As()))
            .RunAsync(env).ConfigureAwait(false), env.Token));
        return (from token in IO.lift(static () => Guid.CreateVersion7())
                from active in Scopes.Acquired(s_workers.SwapIO(open => open.TryAdd(partition, token)),
                    _ => s_workers.SwapIO(open => open.Find(partition) == Some(token) ? open.Remove(partition) : open).Map(unit))
                from ran in when(active.Find(partition) == Some(token), After(None) >> (settings.KeepAwake ? MachinePower.Awake(nameof(Darkroom), work) : work)).As()
                select unit).Bracket();
    }

    private static NodaTime.Duration WaitDelay(QueueSettings settings)
        => NodaTime.Duration.Min(NodaTime.Duration.FromMilliseconds(250), settings.Heartbeat.Interval);

    private static IO<Next<NodaTime.Duration, Unit>> Backoff(NodaTime.Duration delay, QueueSettings settings)
        => IO.yieldFor(delay.ToTimeSpan()).Map(_ => Next.Loop<NodaTime.Duration, Unit>(
            delay >= settings.Heartbeat.Interval / 2 ? settings.Heartbeat.Interval : delay + delay));

    private static LeaseRunnerOptions RunnerOptions(QueueSettings settings) {
        NodaTime.Duration lease = settings.Heartbeat.Silence;
        NodaTime.Duration interval = settings.Heartbeat.Interval < lease ? settings.Heartbeat.Interval : lease / 2;
        return new(lease, interval, DarkroomPlugIn.Clock) {
            BusyRetryDelay = NodaTime.Duration.Min(NodaTime.Duration.FromMilliseconds(50), interval),
            OnFailure = error => new WorkOutcome.Retry(settings.Delay, Some(error.Message)),
            OnShutdown = static () => new WorkOutcome.Retry(NodaTime.Duration.Zero, Some("worker stopping")),
        };
    }

    private static IO<Next<NodaTime.Duration, Unit>> Leasing(Store store, WorkerId worker, string partition, QueueSettings settings, NodaTime.Duration delay)
        => (store.Run(Operation.Transaction(scoped =>
                from live in scoped.Run(Summaries(new WorkFilter(Statuses: [WorkStatus.Leased])))
                from now in Clock
                from found in live.Exists(item => item.VisibleAt > now) ? IO.pure(Seq<Lease<QueueJob, QueueProgress>>()) :
                    (from ready in scoped.Run(Items(new WorkFilter(Partition: Some(partition), Statuses: [WorkStatus.Ready])))
                     from waiting in ready.Filter(item => item.VisibleAt <= now)
                         .Choose(static item => item.Data.Parent).Distinct()
                         .MapM(Alive)
                     from claimed in waiting.Exists(static alive => alive) ? IO.pure(Seq<Lease<QueueJob, QueueProgress>>())
                         : scoped.Run(Work.Lease(Renders, worker, settings.Heartbeat.Silence, QueueJob.Codec, QueueProgress.Codec,
                             count: 1, partition: Some(partition), maxActive: Some(1)))
                     select claimed)
                select found)).Map(Some)
            | @catch(StorageReason.Contended.IsCauseOf, static _ => IO.pure(Option<Seq<Lease<QueueJob, QueueProgress>>>.None)))
            .Bind(claimed => claimed.Match(
                None: () => Backoff(delay, settings),
                Some: found => found.Head.Match(
                    Some: lease => Leased(store, lease, settings).Map(_ => Next.Loop<NodaTime.Duration, Unit>(WaitDelay(settings))),
                    None: () => store.Run(Summaries(new WorkFilter(Partition: Some(partition), Statuses: [WorkStatus.Ready], Limit: Some(1))))
                        .Bind(rows => !rows.IsEmpty
                            ? Backoff(delay, settings)
                            : IO.pure(Next.Done<NodaTime.Duration, Unit>(unit))))));

    private static IO<Unit> Leased(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings) {
        static IO<T> Stoppable<T>(Task stop, IO<T> body)
            => IO.liftVAsync(async env => {
                using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(env.Token);
                using CancellationTokenSource monitor = new();
                Task watcher = CancelOnStopAsync(stop, linked, monitor.Token);
                try {
                    using EnvIO scoped = EnvIO.New(resources: null, token: linked.Token, source: linked, syncContext: env.SyncContext);
                    return await body.Bracket().RunAsync(scoped).ConfigureAwait(false);
                } catch (OperationCanceledException) when (linked.IsCancellationRequested) {
                    return Errors.Cancelled.Throw<T>();
                } finally {
                    await monitor.CancelAsync().ConfigureAwait(false);
                    await watcher.ConfigureAwait(false);
                }
            });

        static async Task CancelOnStopAsync(Task stop, CancellationTokenSource linked, CancellationToken done) {
            try {
                await stop.WaitAsync(done).ConfigureAwait(false);
                await linked.CancelAsync().ConfigureAwait(false);
            } catch (OperationCanceledException) when (done.IsCancellationRequested) { }
        }

        return from started in Clock
               from held in atomIO((lease.Resume || lease.Data.Continuation).IfNone(() => new QueueProgress(started,
                   new BatchProgress(lease.Data.Entries.Map(entry => new TakeProgress(None, [], None) {
                       PriorFailure = lease.Data.Omitted.Find(entry.Id),
                       SkippedAt = Conversions.Present(lease.Data.Omitted.ContainsKey(entry.Id), started),
                   })))))
               from result in (from run in Scopes.Acquired(IO.lift(() => new Execution(lease.Data))
                                   .Bind(fresh => s_executions.SwapIO(active => active.AddOrUpdate(lease.Id, fresh)).Map(_ => fresh)),
                                   _ => s_executions.SwapIO(active => active.Remove(lease.Id)).Map(unit))
                               from outcome in Work.ExecuteLease(store, lease, RunnerOptions(settings), scope =>
                                   Stoppable(run.Stop.Task, Executed(store, scope, settings, held, run))
                                       .Map<WorkOutcome>(static _ => new WorkOutcome.Complete()))
                               from image in run.Picture.ValueIO
                               select (Outcome: outcome, Image: image)).Bracket()
               from beat in s_beats.SwapIO(static count => count + 1)
               from environment in IO.env
               from origin in IO.lift(() => Origin(lease.Data)).OnMainThread
               from ended in environment.Token.IsCancellationRequested
                   ? IO.fail<Unit>(Errors.Cancelled)
                   : result.Outcome switch {
                       LeaseRunOutcome.Finished { Outcome: var final } => final switch {
                           WorkOutcome.Complete => Succeeded(store, lease, settings, held, result.Image),
                           WorkOutcome.Cancel => CancelledNotice(store, lease, settings, held, origin),
                           WorkOutcome.Retry { Detail: var detail } => DeadLetterNotice(store, lease, settings, detail, origin),
                           WorkOutcome.DeadLetter { Detail: var detail } => DeadLetterNotice(store, lease, settings, Some(detail), origin),
                       },
                       LeaseRunOutcome.Cancelled => CancelledNotice(store, lease, settings, held, origin),
                       LeaseRunOutcome.Lost { Cause: var cause } => NoticeSender.Default.Notify(settings.Notices,
                           new QueueNotice.Failed(cause.IfNone(() => Fault.Of(StorageReason.Fenced, lease.Id))), document: origin),
                   }
               select ended;
    }

    private static IO<Unit> CancelledNotice(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held, Option<RhinoDoc> origin)
        => from state in store.Run(Summaries(new WorkFilter(Id: Some(lease.Id))))
           from progress in held.ValueIO
           from told in NoticeSender.Default.Notify(settings.Notices, Stopped(lease.Data, progress), ResumeAction(state.Head, settings), origin)
           select unit;

    private static IO<Unit> DeadLetterNotice(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Option<string> detail, Option<RhinoDoc> origin)
        => store.Run(Summaries(new WorkFilter(Id: Some(lease.Id), Statuses: [WorkStatus.DeadLettered])))
            .Bind(dead => dead.Head.Traverse(item => NoticeSender.Default.Notify(settings.Notices,
                new QueueNotice.RetriesExhausted(lease.Attempt, (detail || item.Detail).IfNone(() => Fault.Of(StorageReason.Unavailable, lease.Id).Message)),
                ResumeAction(Some(item), settings), origin)).As().Map(unit));

    private static Option<(string Caption, IO<Unit> Run)> ResumeAction(Option<WorkSummary> work, QueueSettings settings)
        => work.Filter(static item => item.Status is WorkStatus.DeadLettered || item.HasCheckpoint)
            .Map(item => (DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Resumed(item.Id, item.Partition, settings)));

    private static IO<Unit> Executed(
        Store store, LeaseScope<QueueJob, QueueProgress> scope, QueueSettings settings, Atom<QueueProgress> held, Execution run)
        => Opened(scope.Lease.Data).Use(doc => (from registered in Scopes.Acquired(run.Document.SwapIO(_ => Some(doc)),
                _ => run.Document.SwapIO(static _ => None).Map(unit))
                                                from closing in DocumentEvents.Closing.In(doc).Subscribe(_ => ignore(run.Stop.TrySetResult(unit)))
                                                from ran in Ran(doc, store, scope, settings, held, run)
                                                from progress in held.ValueIO
                                                from image in CompletionImage(doc, scope.Lease.Data, progress, settings.Notices)
                                                from saved in run.Picture.SwapIO(_ => image)
                                                select unit).Bracket());

    private static QueueNotice.Stopped Stopped(QueueJob job, QueueProgress progress) {
        Seq<(QueuedRender Entry, Option<TakeProgress> Take)> entries = job.Entries.Map((entry, index) => (Entry: entry, Take: progress.Batch.Takes.At(index)));
        Seq<(QueuedRender Entry, Option<TakeProgress> Take)> pending = entries.Filter(static row =>
            !row.Take.Exists(take => take.SkippedAt.IsSome || take.Frames.Count >= row.Entry.Frames));
        Option<(QueuedRender Entry, Option<TakeProgress> Take)> next = pending.Find(row => progress.Rendering == Some(row.Entry.Id)) || pending.Head;
        return new QueueNotice.Stopped(entries.Filter(static row => row.Take.Exists(take => take.Frames.Count >= row.Entry.Frames)).Count, entries.Count,
            next.Map(static row => row.Entry.Frames is 1 ? row.Entry.Label : DarkroomWords.Write(LocalText.Culture, "Run.Next",
                ("frame", row.Take.Map(static take => take.Frames.Count + 1).IfNone(1)), ("view", row.Entry.Label))));
    }

    private static IO<Unit> Ran(RhinoDoc doc, Store store, LeaseScope<QueueJob, QueueProgress> scope, QueueSettings settings, Atom<QueueProgress> held, Execution run)
        => held.Value.DeliveringAt.IsSome ? scope.Lease.Data.Deliver(doc, held.Value) :
            Prepared(doc, scope, settings, held).Bind(plan => Progresses.Metered<Unit>(new ProgressScope.AllDocuments(), nameof(Darkroom),
                scope.Lease.Data.Entries.Sum(static entry => (long)entry.Frames),
                meter => Batched(doc, store, scope, settings, held, run, plan, meter)));

    private static RenderFindings Global(RenderFindings findings) => new(findings.Found.Filter(static finding => finding.Job.IsNone));

    private static HashMap<int, string> Refused(RenderFindings findings)
        => toHashMap(findings.Found.Filter(static finding => finding.Grade is CheckGrade.Refusal)
            .Choose(finding => finding.Job.Map(index => (Index: index, finding.Reason.Message)))
            .GroupBy(static row => row.Index, static row => row.Message)
            .Select(static group => (group.Key, string.Join(Environment.NewLine, group.Distinct()))));

    private static IO<QueuePlan> Prepared(RhinoDoc doc, LeaseScope<QueueJob, QueueProgress> scope, QueueSettings settings, Atom<QueueProgress> held) {
        Lease<QueueJob, QueueProgress> lease = scope.Lease;
        return from progress in held.ValueIO
               let job = lease.Data with { Continuation = Some(progress), Grades = lease.Data.GradesAt(Some(progress)) }
               from draft in QueuePlan.Inspect(doc, job, settings, frame => held.SwapIO(current => current.Kept(frame)).Map(unit))
               from checkedViews in QueueChecks.Find(draft, job, new QueueTarget.Here(), settings)
               from accepted in IO.lift(Global(checkedViews).Accepted)
               from planned in draft.Without(QueueChecks.Refused(checkedViews.Found)).Materialized
               let findings = new RenderFindings(checkedViews.Found + planned.Refusals.Skip(draft.Refusals.Count))
               let refused = Refused(findings)
               let blockedPublication = progress.Batch.Takes.Map(static (take, index) => (take, index))
                   .Exists(row => refused.ContainsKey(row.index) && row.take.Pending.IsSome)
               from available in IO.lift(planned.Batch.Failure is TakeFailure.Stop || blockedPublication ? findings.Accepted : unit)
               from now in Clock
               from checkpoint in Save(scope, held, was => was with {
                   Grades = was.Grades + toHashMap(planned.Entries.Filter(row => !job.Grades.ContainsKey(row.Entry.Id))
                       .Map(static row => (row.Entry.Id, row.FrozenGrade))),
                   Batch = new BatchProgress(was.Batch.Takes.Map((take, index) => refused.Find(index)
                       .Map(reason => take with {
                           Attempts = int.CreateSaturating((long)take.Attempts + 1),
                           SkippedAt = Conversions.Present(planned.Batch.Failure is not TakeFailure.Last || take.Attempts >= planned.Batch.Failure.Retries, now),
                           PriorFailure = Some(reason),
                       }).IfNone(take)).Strict()),
               })
               select planned;
    }

    private static IO<Unit> Batched(
        RhinoDoc doc, Store store, LeaseScope<QueueJob, QueueProgress> scope, QueueSettings settings, Atom<QueueProgress> held, Execution run,
        QueuePlan plan, WorkProgress<Unit> meter) {
        Lease<QueueJob, QueueProgress> lease = scope.Lease;
        IO<Unit> Run(QueuePlan current, RenderBatch batch)
            => current.Entries.IsEmpty ? unitIO : Monad.recur(unit, _ => held.ValueIO
                .Bind(progress => batch.Run(doc, Reported(scope, held, run, meter, current.Entries),
                    Some(new BatchProgress(current.Entries.Map(row => progress.Batch.Takes[row.Index]).Strict()))))
                .Map(static _ => Next.Done<Unit, Unit>(unit))
                | @catch(error => error.Is(Errors.Cancelled) && run.Paused, _ =>
                    run.AwaitTurn.Map(static _ => Next.Loop<Unit, Unit>(unit)))).As();

        return from origin in IO.lift(() => Origin(lease.Data)).OnMainThread
               from announced in when(lease.Attempt is 1 && lease.Resume.IsNone,
                   NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Started(plan.Batch.Takes.Count, plan.Batch.Frames), document: origin)).As()
               from estimated in when(settings.SampleEstimate && lease.Resume.IsNone && lease.Data.Continuation.IsNone && plan.Batch.Frames > plan.Sampled.Frames,
                   from sampled in Run(plan, plan.Sampled)
                   from progress in held.ValueIO
                   from now in Clock
                   let measured = QueueEstimate.Of(lease.Data, progress, now, sampled: true)
                   from told in when(measured.Prediction.IsSome,
                       NoticeSender.Default.Notify(settings.Notices, new QueueNotice.Estimate(measured), document: origin)).As()
                   select unit).As()
               from completed in Monad.recur(plan, current =>
                   from batch in Run(current, current.Batch)
                   from drained in Drained(store, lease, settings, held)
                   from next in drained.RetrySealed ? IO.pure(Next.Done<QueuePlan, Unit>(unit))
                       : Prepared(doc, scope, settings, held).Map(Next.Loop<QueuePlan, Unit>)
                   select next).As()
               from delivered in when(lease.Data.HasSidecars,
                   from now in Clock
                   from delivering in Save(scope, held, was => was with { DeliveringAt = Some(now) })
                   from result in lease.Data.Deliver(doc, delivering)
                   select result).As()
               select unit;
    }

    private static IO<QueueProgress> Drained(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held) {
        LeaseRunnerOptions runner = RunnerOptions(settings);
        return from previous in held.ValueIO
               from result in Monad.recur<IO, (int Attempt, NodaTime.Duration Delay), (QueueProgress Progress, LeaseOutcome Outcome)>(
                   (0, runner.BusyRetryDelay),
                   state => store.Run(Operation.Transaction(scoped =>
                       from requests in scoped.Run(RetryRequests(lease.Id))
                       let batch = Reopened(lease.Data, previous.Batch, toHashSet(requests.Map(static row => row.Data)))
                       let remaining = lease.Data with { Continuation = Some(previous with { Batch = batch }) }
                       let progress = previous with {
                           Batch = batch,
                           Rendering = None,
                           Position = None,
                           FrameStarted = None,
                           RetrySealed = requests.IsEmpty && !batch.Takes.Map(static (_, index) => index).Exists(remaining.Pending),
                       }
                       from persisted in scoped.Run(lease.Checkpoint(progress, Some(settings.Heartbeat.Silence)))
                       from consumed in persisted.Outcome is LeaseOutcome.Applied
                           ? requests.MapM(request => scoped.Run(Work.Release(RetryQueue(lease.Id), request.Id, new ReleaseAction.Cancel()))).Map(unit)
                           : unitIO
                       select (Progress: progress, persisted.Outcome)))
                       .Bind(step => step.Outcome is LeaseOutcome.Busy && state.Attempt < runner.MaxBusyRetries
                           ? IO.yieldFor(state.Delay.ToTimeSpan()).Map(_ => Next.Loop<(int Attempt, NodaTime.Duration Delay), (QueueProgress Progress, LeaseOutcome Outcome)>(
                               (state.Attempt + 1, NodaTime.Duration.Min(NodaTime.Duration.FromSeconds(1), state.Delay + state.Delay))))
                           : IO.pure(Next.Done<(int Attempt, NodaTime.Duration Delay), (QueueProgress Progress, LeaseOutcome Outcome)>(step)))).As()
               from accepted in result.Outcome switch {
                   LeaseOutcome.Applied => unitIO,
                   LeaseOutcome.Cancelled => IO.fail<Unit>(Errors.Cancelled),
                   LeaseOutcome.Lost or LeaseOutcome.Busy => IO.fail<Unit>(Fault.Of(StorageReason.Fenced, result.Outcome)),
               }
               from stored in held.SwapIO(_ => result.Progress).Bind(updated => s_beats.SwapIO(static count => count + 1).Map(_ => updated)).Uninterrupted
               select stored;
    }

    private static Func<BatchEvent, IO<Unit>> Reported(LeaseScope<QueueJob, QueueProgress> scope, Atom<QueueProgress> held, Execution run,
        WorkProgress<Unit> meter, Seq<QueuePlan.PlannedTake> entries) {
        Lease<QueueJob, QueueProgress> lease = scope.Lease;
        TakeProgress Complete(TakeProgress take, int index) => take.FinishedAt.IsSome && take.Frames.Count < lease.Data.Entries[index].Frames ? take with { FinishedAt = None, Attempts = 0 } : take;

        IO<Unit> Checkpoint(Func<QueueProgress, QueueProgress> change)
            => from progress in Save(scope, held, change)
               from reported in IO.lift(() => meter.Report((progress.Batch.Completed, progress.Rendering
                   .Bind(id => lease.Data.Entries.Find(entry => entry.Id == id))
                   .Map(entry => DarkroomWords.Write(LocalText.Culture, "Run.StatusBar", ("owner", nameof(Darkroom)), ("view", entry.Label)))
                   .IfNone(nameof(Darkroom))))).OnMainThread
               select unit;

        return happened => happened switch {
            BatchEvent.Rendering start => from released in run.AwaitTurn
                                          from now in Clock
                                          from written in Checkpoint(was => was with { Rendering = Some(entries[start.Take].Entry.Id), Position = start.Moment.Number, FrameStarted = Some(now) })
                                          select written,
            BatchEvent.Deferred => unitIO,
            BatchEvent.Skipped { Take: var take, Reason: var reason } => IO.lift(() => Session.Logger.Iter(logger => Skipped(logger, entries[take].Index, reason.Message))),
            BatchEvent.Saved { Take: var take, Moment: var moment, Timing: var timing } =>
                from usage in ProcessUsage.Read().Try()
                let peak = usage.ToOption().Bind(static sample => sample.PeakBytes)
                from progress in peak.Match(Some: bytes => held.SwapIO(was => was with { Peak = long.Max(was.Peak, bytes) }), None: () => held.ValueIO)
                from logged in IO.lift(() => Session.Logger.Filter(static logger => logger.IsEnabled(LogLevel.Information)).Iter(logger =>
                    Rendered(logger, entries[take].Index, moment.Number.Map(static number => number.To()).ToNullable(), timing.Setup, timing.Render, timing.Save,
                        progress.Peak, progress.Batch.Completed)))
                select unit,
            BatchEvent.Progressed advanced => Checkpoint(was => {
                HashMap<int, TakeProgress> changed = toHashMap(entries.Zip(advanced.Progress.Takes)
                    .Map(row => (row.First.Index, Complete(row.Second, row.First.Index))));
                return was with {
                    Batch = new BatchProgress(was.Batch.Takes.Map((take, index) => changed.Find(index).IfNone(take)).Strict()),
                    FrameStarted = was.Rendering.Bind(id => entries.Find(row => row.Entry.Id == id).Bind(row => changed.Find(row.Index)))
                        .Exists(take => take.SkippedAt.IsSome || take.Last == (was.Position || Some(SequenceNumber.MinValue))) ? None : was.FrameStarted,
                };
            }),
        };
    }

    private static IO<QueueProgress> Save(LeaseScope<QueueJob, QueueProgress> scope, Atom<QueueProgress> held,
        Func<QueueProgress, QueueProgress> change)
        => from previous in held.ValueIO
           let progress = change(previous)
           from persisted in scope.Checkpoint(progress, renew: true)
           from stored in held.SwapIO(_ => progress).Bind(updated => s_beats.SwapIO(static count => count + 1).Map(_ => updated)).Uninterrupted
           select stored;

    // --- [ENDINGS]

    private static IO<Unit> Succeeded(Store store, Lease<QueueJob, QueueProgress> lease, QueueSettings settings, Atom<QueueProgress> held,
        Option<(string Filename, ReadOnlyMemory<byte> Picture)> image)
        => from released in lease.Data.ReleaseSnapshot | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)))
           from progress in held.ValueIO
           from now in Clock
           let rows = lease.Data.Entries.Zip(progress.Batch.Takes).Strict()
           let ready = rows.Filter(static row => row.Second.Frames.Count == row.First.Frames && row.Second.SkippedAt.IsNone)
           let skipped = rows.Choose(static row => row.Second.Skipped.Map(reason => (Entry: row.First.Label, Reason: reason)))
           let retried = ready.Choose(static row => row.Second.PriorFailure.Map(reason => (Entry: row.First.Label, Reason: reason))).Head
           from pending in HasPending(store)
           from armed in settings.After.Filter(_ => !pending).Traverse(Armed).As()
           from origin in IO.lift(() => Origin(lease.Data)).OnMainThread
           from told in (from announced in NoticeSender.Default.Notify(settings.Notices,
                   new QueueNotice.Complete(ready.Count, rows.Count, progress.Batch.Completed, now - progress.Started, skipped, retried, image),
                   armed.Map(static _ => (Caption: DarkroomWords.Write(LocalText.Culture, "Picture.Cancel"), Run: After(None)))
                       || origin.Map(doc => (Caption: DarkroomWords.Write(LocalText.Culture, "Morning.Review"), Run: ViewRows.Review(doc))), origin)
                         from powered in armed.Traverse(enable => HasPending(store).Bind(queued => IO.lift(() => ignore(enable.TrySetResult(!queued))))).As()
                         select unit).Ensuring(IO.lift(() => armed.Iter(static enable => ignore(enable.TrySetResult(result: false)))))
           select unit;

    private static IO<bool> HasPending(Store store)
        => store.Run(Summaries(new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased], Limit: Some(1))))
            .Map(static rows => !rows.IsEmpty);

    private static IO<TaskCompletionSource<bool>> Armed(MachinePower power)
        => from enable in IO.lift(static () => new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously))
           from fork in Session.Waited(enable.Task.WaitAsync).Bind(allowed => allowed ? power.RunWith(DarkroomPlugIn.Clock) : unitIO).Fork()
           from registered in After(Some(fork))
           select enable;

    private static IO<Option<(string Filename, ReadOnlyMemory<byte> Picture)>> CompletionImage(RhinoDoc doc, QueueJob job, QueueProgress progress, NoticeSettings settings)
        => job.Entries.Zip(progress.Batch.Takes)
            .Find(static row => row.Second.Frames.Count == row.First.Frames && row.Second.SkippedAt.IsNone)
            .Filter(_ => settings.Phone && settings.Topic.IsSome).Bind(row => row.Second.CompletedPositions.Head
                .Bind(moment => progress.Generations.Find(row.First.Id).Bind(frames => frames.Find(moment.To())))
                .Map(frame => (Entry: row.First, Print: frame))).Match(
                Some: row => (from current in LookLibrary.ReadWithGrade(doc)
                              from grade in IO.lift(job.Grade(row.Entry, current.Looks, current.Grade.Stack, Some(progress)))
                              from picture in KeptFrames.PhonePicture(doc, row.Print, grade)
                              select picture)
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error)).Map(Option<(string, ReadOnlyMemory<byte>)>.None)),
                None: static () => IO.pure(Option<(string, ReadOnlyMemory<byte>)>.None));

    // --- [JOBS]

    public static IO<Unit> Offered => Scopes.Released(Scopes.Clear(s_store)) >> WatchCatalog >> Scopes.Forked(Pulse).Map(unit) >> IO.lift(static () => ignore(Session.StartAsync(
        Location.Bind(file => when(File.Exists(file), Offering).As()))));

    public static IO<Unit> Job(CommandRun run)
        => from key in IO.lift(Variable(JobVariable))
           from keyed in IO.lift(() => Conversions.Present(Environment.GetEnvironmentVariable(key)))
           from path in keyed.Match(
               Some: static held => IO.lift(FilePath.From(held)),
               None: () => Prompt.Of(DarkroomWords.Write(LocalText.Culture, "Queue.JobFilePrompt"),
                   new ValueRequest<string>(new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [(nameof(QueueJob), Seq(".json"))] })))
                   .Ask(run.Document)
                   .Bind(static entered => IO.lift(FilePath.From(entered.Value))))
           from job in QueueJob.Read(path)
           from settings in Settings
           let work =
               from partition in IO.lift(job.Partition)
               from now in Clock
               from queued in Stored(settings, store => store.Run(Enqueued(job, partition, settings, now)))
               from worked in Worked(partition, settings)
               from quit in when(keyed.IsSome, RhinoProcess.Quit.OnMainThread).As()
               select unit
           from started in IO.lift(() => ignore(keyed.IsSome
               ? ProcessEnvironment.WithInherited(Session.Activities.Map(static source => source.Name).ToOption(), inherited => Session.StartAsync(
                   work, nameof(Job), inherited.TraceId != default ? Some(new TraceLink(inherited, ActivityKind.Consumer)) : None))
               : Session.StartAsync(work, nameof(Job))))
           select unit;

    private static IO<Unit> Offering
        => from settings in Settings
           from now in Clock
           from worker in WorkerId.Current
           from found in Stored(settings, store =>
               from leased in store.Run(Summaries(new WorkFilter(Statuses: [WorkStatus.Leased])))
               from reclaimed in leased.Filter(item => item.Owner.Exists(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)))
                   .MapM(item => item.Owner.Traverse(static owner => owner.IsLocalAlive()).As()
                       .Bind(alive => when(!alive.Exists(static current => current),
                           store.Run(Work.Release(Renders, item.Id, new ReleaseAction.Reclaim(None))).Map(unit)).As()))
               from all in store.Run(Summaries())
               let latest = all.AsEnumerable().GroupBy(static item => item.Partition, StringComparer.Ordinal)
                   .ToFrozenDictionary(static partition => partition.Key, static partition => partition.Max(static item => item.UpdatedAt), StringComparer.Ordinal)
               let resumable = all.Filter(static item => item.Status is WorkStatus.Ready or WorkStatus.DeadLettered || (item.Status is WorkStatus.Cancelled && item.HasCheckpoint))
                   .Filter(item => latest[item.Partition] == item.UpdatedAt)
               from current in resumable.MapM(item => store.Run(Items(new WorkFilter(Id: Some(item.Id))))).Map(static rows => rows.Flatten().Strict())
               select current)
           from posted in found.MapM(item => NoticeSender.Default.Notify(settings.Notices with { Here = true, Phone = false },
               Stopped(item.Data, item.Checkpoint.IfNone(() => new QueueProgress(now, new BatchProgress([])))),
               Some((Caption: DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Run: Resumed(item.Id, item.Partition, settings)))))
           select unit;

    // --- [STORE]

    private static IO<T> Stored<T>(QueueSettings settings, Func<Store, IO<T>> body)
        => IO.liftAsync(env => Task.Run(async () => await (StoreFor(settings).Bind(body)).RunAsync(env).ConfigureAwait(false), env.Token));

    private static IO<Store> OpenStore(QueueSettings settings)
        => from file in Location
           from path in IO.lift(FilePath.From(file))
           from folder in IO.lift(() => Directory.CreateDirectory(path.Folder.To()))
           from opened in new SqliteAddress(Path: Some(path), BusyTimeout: Some(settings.Heartbeat.Interval / 2)).Open(Clock)
           select opened;

    private static IO<Store> StoreFor(QueueSettings settings)
        => IO.lift(static () => s_store.Value).Bind(held => held.Map(static store => IO.pure(store.Value)).IfNone(() =>
            (from turn in Scopes.Acquired(Session.Waited(token => s_storeGate.WaitAsync(token).ToUnit()),
                 static _ => IO.lift(() => ignore(s_storeGate.Release())))
             from current in IO.lift(static () => s_store.Value)
             from store in current.Map(static open => IO.pure(open.Value)).IfNone(() => Scopes.Replace(s_store,
                 Scopes.Acquired(OpenStore(settings), static opened => IO.liftVAsync(() => opened.DisposeAsync().ToUnit()))).Scoped())
             select store).Bracket()));

    private static IO<string> Location => IO.lift(static () => Session.PlugIn.Map(static plugin => Path.Join(plugin.SettingsDirectory, "queue.db")));

    private static Rasm.Storage.Operation<WriteOutcome<WorkId>> Enqueued(QueueJob job, string partition, QueueSettings settings, Instant now)
        => Work.Enqueue(Renders, partition, job, QueueJob.Codec, settings.Retries + 1, job.Priority,
            Delay(job.Starts, now),
            Some(new Dedupe(partition)));

    internal static Option<NodaTime.Duration> Delay(Option<LocalTime> at, Instant now)
        => at.Bind(time => {
            DateTimeZone zone = DarkroomPlugIn.Zone;
            LocalDate date = now.InZone(zone).Date;
            return Seq(date.At(time), date.PlusDays(1).At(time)).Bind(local => zone.MapLocal(local) switch {
                { Count: 0 } => Seq(zone.AtLeniently(local).ToInstant()),
                { Count: 2 } duplicate => Seq(duplicate.First().ToInstant(), duplicate.Last().ToInstant()),
                var unique => Seq(unique.First().ToInstant()),
            }).Find(start => start > now).Map(start => start - now);
        });

    private static IO<Unit> After(Option<ForkIO<Unit>> next) => s_after.Exchange(_ => next).Bind(static prior => prior.Traverse(static fork => fork.Cancel).As()).Map(static _ => unit);

    private static DocumentSource Opened(QueueJob job)
        => job.Model.Match<DocumentSource>(
            Some: model => new DocumentSource.Window(model) { Close = job.OwnedSnapshot && OperatingSystem.IsMacOS() },
            None: () => new DocumentSource.Keyed(job.Document));

    private static Option<RhinoDoc> Origin(QueueJob job)
        => job.Origin.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())))
            || Optional(RhinoDoc.FromRuntimeSerialNumber(job.Document)).Filter(doc => Belongs(doc)(job))
            || job.Model.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To())));

    private static Func<QueueJob, bool> Belongs(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        return Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()).Match<Func<QueueJob, bool>>(
            Some: path => job => job.Model == Some(path) || job.Origin == Some(path),
            None: () => job => job.Origin.IsNone && job.Document == serial && job.Author.ForAll(static author => author.IsCurrent()));
    }

    private static Fin<string> Variable(string name) => Session.Activities.Map(activities => ProcessEnvironment.Key(Some(activities.Name), name));

    // --- [LOGS]

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue caution: {Caution}")]
    private static partial void Cautioned(ILogger logger, string caution);

    [LoggerMessage(Level = LogLevel.Warning, Message = "render queue take {Take} skipped: {Reason}")]
    private static partial void Skipped(ILogger logger, int take, string reason);

    [LoggerMessage(LogLevel.Information, "render queue take {Take} frame {Frame}: setup {Setup}, render {Render}, save {Save}, peak process memory {Peak} bytes, {Completed} frames saved")]
    private static partial void Rendered(ILogger logger, int take, int? frame, NodaTime.Duration setup,
        NodaTime.Duration render, NodaTime.Duration save, long peak, long completed);
}
