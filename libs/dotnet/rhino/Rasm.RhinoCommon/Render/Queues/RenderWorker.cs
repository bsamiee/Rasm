using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Text.Json;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record QueueEvent(QueuedJob Job) {
    public sealed record Started(QueuedJob Job, QueueReading Queue) : QueueEvent(Job);
    public sealed record Rendering(QueuedJob Job) : QueueEvent(Job);
    public sealed record Saved(QueuedJob Job, FrameTiming Timing, Seq<FilePath> Files) : QueueEvent(Job);
    public sealed record Failed(QueuedJob Job, Error Reason, bool Again) : QueueEvent(Job);
    public sealed record Forecast(QueuedJob Job, QueueReading Queue) : QueueEvent(Job);
    public sealed record Settled(QueuedJob Job, QueueReading Queue) : QueueEvent(Job);
    public sealed record Lost(QueuedJob Job, Option<Error> Reason) : QueueEvent(Job);
}

public sealed record RenderWorker(RenderQueue Queue, Seq<RenderProgram> Programs) {
    private enum Step { Rendered, Waiting, Over }

    private static readonly NamePart s_machine = NamePart.Create("render");

    public required TimeProvider Clock { get; init; }
    public JobFailure Failure { get; init; } = new JobFailure.Last();
    [Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(3);
    public NodaTime.Duration Silence { get; init; } = NodaTime.Duration.FromSeconds(30);
    [Range(0, int.MaxValue)] public int Lead { get; init; }
    public IO<bool> Stays { get; init; } = IO.pure(value: false);
    public Option<FolderPath> Tiles { get; init; }
    public Func<FilePath, DocumentSource> Open { get; init; } = static path => new DocumentSource.Window(path) { Close = OperatingSystem.IsMacOS() };
    public Func<QueueEvent, IO<Unit>> Report { get; init; } = static _ => unitIO;

    internal HashSet<string> Partitions => toHashSet(Programs.Bind(static program => program.Partitions));

    // --- [CONTROL]

    public static HostEvent<Unit> Changed => JobTurn.Changed;

    public static IO<Seq<QueuedJob>> Running => JobTurn.All;

    public static IO<bool> Control(Guid id, SessionControl control) => JobTurn.Control(id, control);

    // --- [WORK]

    public static IO<QueueReading> Render(RhinoDoc doc, TimeProvider clock, Seq<(string Title, JobPlan Plan)> views, Func<RenderWorker, RenderWorker>? settings = null)
        => IO.lift(static () => FolderPath.From(Directory.CreateTempSubdirectory(nameof(RenderQueue)).FullName)).Using(folder => {
            RenderQueue queue = RenderQueue.In(folder);
            RenderProgram<int, int> program = new(nameof(Render), 1, DictionaryCodec.Info<int>(), DictionaryCodec.Info<int>(), (_, turn) => IO.pure(views[turn.Work].Plan));
            RenderWorker worker = new(queue, [program]) { Clock = clock, Open = _ => new DocumentSource.Live(doc) };
            return from jobs in IO.lift(views.Map((view, index) => program.Job(view.Title, view.Plan.Planned.Count, index)).Traverse(identity).As())
                   from submitted in queue.Submitted(doc, jobs, copied: false)
                   from ran in (settings?.Invoke(worker) ?? worker).Run
                   from reading in queue.Read(program)
                   select reading;
        }, RenderQueue.Removed);

    public IO<Unit> Run
        => (from scope in IO.env
            from worker in WorkerId.Current
            from models in Scopes.Acquired(IO.lift(() => new OpenModel(scope, Open)), static model => model.Close)
            from ran in Queue.Use(store => Abandoned(store, worker) >> Swept(store) >> +Monad.recur(HashSet<WorkId>(), passed => Served(store, worker, models, passed)))
            select ran).Bracket();

    private IO<Unit> Abandoned(Store store, WorkerId worker)
        => store.Run(Work.Inspect(Queue.Name, new WorkFilter(Statuses: [WorkStatus.Leased]))).Bind(rows => rows.IterM(row =>
            row.Owner.Filter(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase)).Traverse(static owner => owner.IsLocalAlive()).As()
                .Bind(alive => when(alive.Exists(static running => !running), store.Run(Work.Release(Queue.Name, row.Id, new ReleaseAction.Reclaim(None))).Map(unit)).As())));

    private IO<Unit> Swept(Store store)
        => from folder in IO.lift(Tiles.Map(Fin.Succ).IfNone(() => Queue.Tiles))
           from held in IO.lift(() => Directory.Exists(folder.To()) ? toSeq(Directory.EnumerateDirectories(folder.To())).Strict() : [])
           from jobs in store.Run(Work.Inspect(Queue.Name))
           let states = toHashMap(jobs.Map(static job => (job.Id.To(), job.Status)))
           from removed in held.Filter(path => Guid.TryParseExact(Path.GetFileName(path), "N", out Guid id)
                   && states.Find(id).Match(Some: static status => status is WorkStatus.Completed or WorkStatus.Cancelled, None: () => Tiles.IsNone))
               .IterM(static path => IO.lift(FolderPath.From(path)).Bind(RenderQueue.Removed))
           select unit;

    private IO<Next<HashSet<WorkId>, Unit>> Served(Store store, WorkerId worker, OpenModel models, HashSet<WorkId> passed)
        => from taken in Alone(Taken(store, worker, models, passed))
           from waited in when(taken.Step is Step.Waiting, IO.liftAsync(env => Task.Delay(Interval.ToTimeSpan(), Clock, env.Token).ToUnit())).As()
           select taken.Step is Step.Over ? Next.Done<HashSet<WorkId>, Unit>(unit) : Next.Loop<HashSet<WorkId>, Unit>(taken.Passed);

    private static IO<T> Alone<T>(IO<T> body)
        => IO.lift(static () => FolderPath.From(Path.Join(RhinoApp.GetDataDirectory(localUser: true, forceDirectoryCreation: true), s_machine.To())))
            .Bind(folder => FilePublication.Serialized(new FolderAddress(folder), s_machine, body));

    private IO<(Step Step, HashSet<WorkId> Passed)> Taken(Store store, WorkerId worker, OpenModel models, HashSet<WorkId> passed)
        => from now in Queue.Now
           from open in store.Run(Work.Inspect(Queue.Name, new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased])))
           from stays in Stays
           let due = toSeq(open.Filter(row => row.VisibleAt <= now).OrderByDescending(static row => row.Priority).ThenBy(static row => row.VisibleAt).ThenBy(static row => row.Id))
           let first = due.Head.Filter(row => !Partitions.Contains(row.Partition) && !passed.Contains(row.Id))
           from step in (first.IsSome, due.Find(row => Partitions.Contains(row.Partition))) switch {
               (false, { IsSome: true } own) => own.Traverse(row => Claimed(store, worker, models, passed, row.Partition)).As().Map(static step => step.IfNone(Step.Waiting)),
               _ => IO.pure(stays || open.Exists(row => Partitions.Contains(row.Partition)) ? Step.Waiting : Step.Over),
           }
           select (step, first.Fold(passed, static (held, row) => held.TryAdd(row.Id)));

    private IO<Step> Claimed(Store store, WorkerId worker, OpenModel models, HashSet<WorkId> passed, string partition)
        => from found in store.Run(Work.Lease(Queue.Name, worker, Silence, RenderQueue.Codec, RenderQueue.Codec, partition: Some(partition)))
           from ran in found.Head.Traverse(lease => RenderQueue.Decoded(lease.Id, lease.Data, lease.Resume)
                   .Bind(job => Programs.Find(program => program.Partitions.Exists(name => string.Equals(name, partition, StringComparison.Ordinal)))
                       .ToFin(Fault.Of(RhinoReason.Missing, partition)).Map(program => (Program: program, Job: job)))
                   .Match(
                       Succ: held => use(() => new JobTurn(this, store, lease, held.Job, held.Program, worker, passed)).Bind(turn => turn.Run(models)).Bracket(),
                       Fail: error => store.Run(lease.Finish(new WorkOutcome.DeadLetter(error.Message))).Map(unit))).As()
           select ran.IsSome ? Step.Rendered : Step.Waiting;
}

internal sealed class OpenModel(EnvIO scope, Func<FilePath, DocumentSource> source) {
    private readonly Atom<Option<(FilePath Path, uint Serial, Owned<RhinoDoc> Held)>> _open = Atom(Option<(FilePath Path, uint Serial, Owned<RhinoDoc> Held)>.None);

    internal IO<Unit> Close
        => _open.ValueIO.Bind(held => _open.SwapIO(static _ => None) >> held.Traverse(static open => open.Held.Release).As().Map(unit)).Uninterrupted;

    internal IO<RhinoDoc> At(FilePath path)
        => from held in _open.ValueIO
           from live in IO.lift(() => held.Filter(open => open.Path == path && RhinoDoc.FromRuntimeSerialNumber(open.Serial) is { IsClosing: false })).OnMainThread
           from document in live.Match(
               Some: static open => IO.pure(open.Held.Value),
               None: () => from closed in Close
                           from opened in Scopes.Owned(Scopes.Started<RhinoDoc>(ready => source(path).Use(doc => ready(doc) >> IO.liftAsync(static env => Task.Delay(Timeout.InfiniteTimeSpan, env.Token).ToUnit())))).Scoped(Some(scope))
                           from kept in _open.SwapIO(_ => Some((path, opened.Value.RuntimeSerialNumber, opened)))
                           select opened.Value)
           select document;
}

internal sealed class JobTurn(RenderWorker worker, Store store, Lease<JsonElement, JsonElement> lease, QueuedJob opening, RenderProgram program, WorkerId owner, HashSet<WorkId> passed) : IDisposable {
    private static readonly Atom<HashMap<Guid, JobTurn>> s_running = Atom(HashMap<Guid, JobTurn>());
    private static readonly Atom<long> s_changes = Atom(0L);

    private readonly Atom<JobProgress> _progress = Atom(opening.Progress.IfNone(() => new JobProgress(worker.Clock.GetCurrentInstant())));
    private readonly Atom<Option<TaskCompletionSource<Unit>>> _pause = Atom(Option<TaskCompletionSource<Unit>>.None);
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private readonly Atom<bool> _yields = Atom(value: false);
    private readonly CancellationTokenSource _stop = new();
    private readonly SemaphoreSlim _saving = new(1);

    private bool Paused => _pause.Value.IsSome;

    private QueuedJob Job => opening with {
        Progress = Some(_progress.Value),
        State = Paused ? new JobState.Waiting(new JobWait.Person()) : new JobState.Rendering(owner) { Frame = _progress.Value.Frame, Document = _document.Value },
    };

    private int Tries => lease.Attempt >= _progress.Value.Attempt ? lease.Attempt - _progress.Value.Attempt : lease.Attempt;

    private Fin<FolderPath> Tiles => worker.Tiles.Map(Fin.Succ).IfNone(() => worker.Queue.Tiles).Bind(folder => folder.Subfolder([NamePart.Create(opening.Id.ToString("N"))]));

    public void Dispose() {
        _stop.Dispose();
        _saving.Dispose();
    }

    // --- [CONTROL]

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_changes).Signal();

    internal static IO<Seq<QueuedJob>> All
        => s_running.ValueIO.Bind(static running => toSeq(running.Values).MapM(static turn => turn.Rendering.Map(session =>
            turn.Job is { State: JobState.Rendering rendering } job ? job with { State = rendering with { Session = session } } : turn.Job)));

    internal static IO<bool> Control(Guid id, SessionControl control)
        => s_running.ValueIO.Bind(running => running.Find(id).Traverse(turn => control switch {
            SessionControl.Pause => turn.Toggle(pause: true),
            SessionControl.Resume => turn.Toggle(pause: false),
            SessionControl.Stop or SessionControl.Close => turn.Stopped,
        }).As()).Bind(static found => Signalled.Map(_ => found.IsSome));

    private static IO<Unit> Signalled => s_changes.SwapIO(static revision => revision + 1).Map(unit);

    private IO<Unit> Stopped => IO.liftAsync(() => _stop.CancelAsync().ToUnit());

    private IO<Option<RenderSession>> Rendering => _document.ValueIO.Bind(static held => held.Traverse(RenderJob.Current).As().Map(static found => found.Flatten()));

    private IO<Unit> Toggle(bool pause) {
        return _pause.ValueIO.Bind(parked => parked.Match(
            Some: gate => when(!pause, IO.lift(() => ignore(gate.TrySetResult(unit)))).As(),
            None: () => Rendering.Bind(session => session.Match(Some: Apply, None: () => pause ? Hold(None) : unitIO))));

        IO<Unit> Apply(RenderSession session) => session.State.Bind(state => (pause, state) switch {
            (false, { Status: RenderStatus.Paused }) => session.Control(SessionControl.Resume).Map(unit),
            (false, _) or (true, { Status: RenderStatus.Paused }) => unitIO,
            (true, { Status: RenderStatus.Rendering, CanPause: true }) => session.Control(SessionControl.Pause).Map(unit),
            (true, { Status: RenderStatus.Rendering or RenderStatus.Initializing or RenderStatus.Waiting or RenderStatus.Quiescent }) => Hold(Some(session.Control(SessionControl.Stop).Map(unit))),
            (true, _) => Hold(None),
        });
    }

    private IO<Unit> Hold(Option<IO<Unit>> stop)
        => (from gate in IO.lift(static () => new TaskCompletionSource<Unit>(TaskCreationOptions.RunContinuationsAsynchronously))
            from parked in _pause.SwapIO(current => current || Some(gate))
            from stopped in stop.Filter(_ => parked == Some(gate))
                .Traverse(cancel => cancel | @catch(error => Withdraw(gate) >> IO.fail<Unit>(error))).As()
            select unit).Uninterrupted;

    private IO<Unit> Withdraw(TaskCompletionSource<Unit> gate)
        => _pause.SwapMaybeIO(current => Conversions.Present(current == Some(gate), Option<TaskCompletionSource<Unit>>.None)).Map(unit);

    private IO<Unit> Released(LeaseScope<JsonElement, JsonElement> scope)
        => _pause.ValueIO.Bind(parked => parked.Traverse(gate =>
            from held in Save(scope, static progress => progress with { Paused = true, Frame = None })
            from resumed in Session.Waited(gate.Task.WaitAsync).Ensuring(Withdraw(gate))
            from going in Save(scope, static progress => progress with { Paused = false })
            select unit).As().Map(unit));

    // --- [LEASE]

    internal IO<Unit> Run(OpenModel models)
        => (from registered in Scopes.Acquired(s_running.SwapIO(running => running.AddOrUpdate(opening.Id, this)) >> Signalled,
                _ => s_running.SwapIO(running => running.Remove(opening.Id)) >> Signalled)
            from before in worker.Queue.Read(store, worker.Programs)
            from told in worker.Report(new QueueEvent.Started(before.Find(opening.Id).IfNone(() => Job), before))
            from outcome in Work.ExecuteLease(store, lease, new LeaseRunnerOptions(worker.Silence, worker.Interval, worker.Clock) {
                OnFailure = error => new WorkOutcome.Retry(worker.Delay, Some(error.Message)),
                OnShutdown = static () => Yielded,
            }, scope => Rendered(scope, models))
            from settled in Settled(outcome)
            select unit).Bracket();

    private IO<Unit> Settled(LeaseRunOutcome outcome)
        => outcome is LeaseRunOutcome.Lost lost ? worker.Report(new QueueEvent.Lost(Job, lost.Cause)) :
            from after in worker.Queue.Read(store, worker.Programs)
            let job = after.Find(opening.Id).IfNone(() => Job)
            from tiles in when(job.State is JobState.Finished or JobState.Cancelled, IO.lift(Tiles).Bind(RenderQueue.Removed)).As()
            from model in when(after.Submitted(opening.Submission).ForAll(static held => held.State is JobState.Finished),
                IO.lift(worker.Queue.Model(opening.Submission)).Bind(static file => IO.lift(() => File.Delete(file.To())))).As()
            from told in worker.Report(new QueueEvent.Settled(job, after))
            select unit;

    private IO<WorkOutcome> Rendered(LeaseScope<JsonElement, JsonElement> scope, OpenModel models)
        => IO.liftVAsync(async env => {
            using CancellationTokenSource source = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _stop.Token);
            using EnvIO linked = EnvIO.New(resources: null, token: source.Token, source: source, syncContext: env.SyncContext);
            try {
                return await Outcome(scope, models).RunAsync(linked).ConfigureAwait(false);
            } catch (OperationCanceledException) when (source.IsCancellationRequested) {
                return _yields.Value ? Yielded : Errors.Cancelled.Throw<WorkOutcome>();
            }
        });

    private static WorkOutcome Yielded => new WorkOutcome.Retry(NodaTime.Duration.Zero);

    private static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error);

    private IO<WorkOutcome> Outcome(LeaseScope<JsonElement, JsonElement> scope, OpenModel models)
        => Tries > int.Max(worker.Retries, worker.Failure.Retries) + 1
            ? IO.pure<WorkOutcome>(new WorkOutcome.DeadLetter(_progress.Value.Failure.IfNone(() => Fault.Of(RhinoReason.Unfinished, (opening.Title, Tries)).Message)))
            : (from path in IO.lift(worker.Queue.Model(opening.Submission))
               from doc in models.At(path)
               from outcome in Rendered(scope, doc)
               select outcome)
                | @catch(Recoverable, error => Refused(error, Tries <= worker.Retries));

    private IO<WorkOutcome> Rendered(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc)
        => (from shown in Scopes.Acquired(_document.SwapIO(_ => Some(doc)), _ => _document.SwapIO(static _ => None).Map(unit))
            from closing in DocumentEvents.Closing.In(doc).Within(_ => _yields.SwapIO(_ => RhinoApp.IsClosing) >> Stopped)
            from plan in program.Opened(doc, Job, Kept, Keep)
            from rendered in RhinoApp.IsRunningHeadless ? Planned(scope, doc, plan, new WorkProgress<Unit>(opening.Frames))
                : WorkProgress.Metered<Unit>(opening.Title, opening.Frames, meter => Planned(scope, doc, plan, meter))
            from finished in program.Closed(doc, Job, Kept, Keep)
            select (WorkOutcome)new WorkOutcome.Complete()).Bracket()
            | @catch(error => error.Is(Errors.Cancelled) && _yields.Value, static _ => IO.pure(Yielded))
            | @catch(Recoverable, error =>
                from held in Save(scope, held => held with { Failure = Some(error.Message), Frame = None })
                from others in when(worker.Failure is JobFailure.Stop, worker.Queue.Read(store, worker.Programs).Bind(reading => reading.Submitted(opening.Submission)
                    .Filter(job => job.Id != opening.Id && !job.Ended).IterM(job => worker.Queue.Cancel(job.Id).Map(unit)))).As()
                from outcome in Refused(error, worker.Failure is JobFailure.Last && Tries <= worker.Failure.Retries)
                select outcome);

    private IO<WorkOutcome> Refused(Error error, bool again)
        => worker.Report(new QueueEvent.Failed(Job, error, again)).Map<WorkOutcome>(_ => again ? new WorkOutcome.Retry(worker.Delay, Some(error.Message)) : new WorkOutcome.DeadLetter(error.Message));

    // --- [FRAMES]

    private IO<Unit> Planned(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc, JobPlan plan, WorkProgress<Unit> meter) {
        return IO.lift(() => plan.Continues(_progress.Value)).Bind(_ => Monad.recur(0, retry => _progress.ValueIO.Bind(start =>
            Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false), Pass()).Map(static _ => Next.Done<int, Unit>(unit))
                | @catch(error => error.Is(Errors.Cancelled) && Paused, _ => Released(scope).Map(_ => Next.Loop<int, Unit>(retry)))
                | @catch(Recoverable, error => Again(error, _progress.Value.Receipts.Count > start.Receipts.Count ? 0 : retry)))).As());

        IO<Next<int, Unit>> Again(Error error, int retry)
            => worker.Failure is JobFailure.Last || retry >= worker.Failure.Retries ? IO.fail<Next<int, Unit>>(error)
                : worker.Report(new QueueEvent.Failed(Job, error, Again: true)).Map(_ => Next.Loop<int, Unit>(retry + 1));

        IO<Unit> Pass()
            => from recovered in Recovered(scope)
               from destination in plan.Output.Traverse(output => _progress.Value.Destination.Match(Some: IO.pure, None: () => output.Address(doc))).As()
               let completed = toHashSet(_progress.Value.Completed)
               from produced in plan.Planned.Zip(Option<CameraView>.None.Cons(plan.Planned.Map(static frame => frame.Camera)))
                   .Filter(pair => !completed.Contains(pair.First.Position)).IterM(pair => Produced(destination, pair.First, pair.Second))
               select unit;

        IO<Unit> Produced(Option<OutputAddress> destination, JobFrame frame, Option<CameraView> previous)
            => from tiles in IO.lift(Tiles.Bind(folder => NamePart.From(frame.Position.To().ToString(CultureInfo.InvariantCulture)).Bind(name => folder.Subfolder([name]))))
               from ready in plan.RecoverFiles?.Invoke(frame) ?? IO.pure(Option<Seq<StagedFile>>.None)
               from saved in ready.Match(
                   Some: files => Published(destination, frame, files).Bind(published => Save(scope, Advanced(frame.Number, None, published.Receipts))).Map(unit),
                   None: () => Drawn(destination, frame, previous, tiles))
               from cleared in RenderQueue.Removed(tiles) | @catch(static error => IO.lift(() => Session.Failed(error)))
               select unit;

        IO<Unit> Drawn(Option<OutputAddress> destination, JobFrame frame, Option<CameraView> previous, FolderPath tiles)
            => from released in Released(scope)
               from opened in IO.lift(worker.Clock.GetTimestamp)
               from now in worker.Queue.Now
               from begun in Save(scope, held => held with { Frame = Some(new FrameUnderWay(frame.Position, now)) })
               from shown in IO.lift(() => meter.Report((begun.Receipts.Count, opening.Title))).OnMainThread
               from told in worker.Report(new QueueEvent.Rendering(Job))
               from started in IO.lift(worker.Clock.GetTimestamp)
               from drawn in plan.Job.At(frame, previous).Render(doc, view =>
                   from rendered in IO.lift(worker.Clock.GetTimestamp)
                   from files in plan.Files(frame, view)
                   from published in Published(destination, frame, files)
                   from committed in IO.lift(worker.Clock.GetTimestamp)
                   select (Rendered: rendered, Committed: committed, published.Files, published.Receipts), Some(tiles))
               let timing = new FrameTiming(Elapsed(opened, started), Elapsed(started, drawn.Rendered), Elapsed(drawn.Rendered, drawn.Committed))
               from saved in Save(scope, Advanced(frame.Number, Some(timing), drawn.Receipts))
               from announced in worker.Report(new QueueEvent.Saved(Job, timing, drawn.Files))
               from going in Yielding(saved.Receipts.Count)
               select unit;

        IO<(Seq<FilePath> Files, Seq<FileReceipt> Receipts)> Published(Option<OutputAddress> destination, JobFrame frame, Seq<StagedFile> files)
            => (from output in plan.Output
                from place in destination
                select StagedFile.Publish(_progress.Value.Version.Fold(output, static (target, version) => target with { Version = new OutputVersioning.Pinned(version) }), place, files, frame.Number,
                    journal: Some<(TimeProvider, Func<StagedFrame, Option<OutputVersion>, IO<Unit>>)>((worker.Clock, (staged, version) =>
                        Save(scope, held => held with { Destination = Some(place), Pending = Some(staged), Version = version || held.Version }).Map(unit))))
                    .Map(static published => (Files: published.Files.Map(static row => row.Path).Strict(), Receipts: published.Receipt.Map(static staged => staged.Manifest.Receipts).IfNone([]))))
                .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipts: Seq<FileReceipt>())));
    }

    private IO<Unit> Recovered(LeaseScope<JsonElement, JsonElement> scope)
        => _progress.ValueIO.Bind(held => (from place in held.Destination
                                           from pending in held.Pending
                                           select pending.Recover(place.Folder, worker.Clock).Bind(files => Save(scope, files.Match(
                                               Some: receipts => Advanced(pending.Number, None, receipts),
                                               None: static () => static progress => progress with { Pending = None }))).Map(unit)).IfNone(unitIO));

    private Func<JobProgress, JobProgress> Advanced(Option<SequenceNumber> number, Option<FrameTiming> timing, Seq<FileReceipt> files)
        => held => held with { Receipts = held.Receipts.Add(new FrameReceipt(number, timing, files)), Pending = None, Frame = None, Attempt = lease.Attempt };

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(worker.Clock.GetElapsedTime(start, end));

    private IO<Unit> Yielding(int saved)
        => saved >= opening.Frames ? unitIO :
            from now in worker.Queue.Now
            from open in store.Run(Work.Inspect(worker.Queue.Name, new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased])))
            let priority = open.Find(row => row.Id == lease.Id).Map(static row => row.Priority).IfNone(0)
            let waiting = open.Filter(row => row.Status is WorkStatus.Ready && row.VisibleAt <= now && !passed.Contains(row.Id)).Strict()
            let leads = worker.Lead > 0 && saved >= worker.Lead
            from yielded in when(waiting.Exists(row => row.Priority > priority
                    || (leads && row.Priority == priority && !row.HasCheckpoint && worker.Partitions.Contains(row.Partition))),
                _yields.SwapIO(static _ => true) >> IO.fail<Unit>(Errors.Cancelled)).As()
            from told in when(leads && saved == worker.Lead, worker.Queue.Read(store, worker.Programs).Bind(reading =>
                when(reading.Submitted(opening.Submission).ForAll(static job => job.Ended || job.Progress.IsSome),
                    reading.Find(opening.Id).Traverse(job => worker.Report(new QueueEvent.Forecast(job, reading))).As().Map(unit)).As())).As()
            select unit;

    // --- [PROGRESS]

    private IO<Option<EncodedBytes>> Kept => _progress.ValueIO.Map(static held => held.Kept);

    private IO<Unit> Keep(Func<Option<EncodedBytes>, Fin<EncodedBytes>> change)
        => IO.lift(() => change(_progress.Value.Kept)).Bind(next => _progress.SwapIO(held => held with { Kept = Some(next) })).Map(unit);

    private IO<JobProgress> Save(LeaseScope<JsonElement, JsonElement> scope, Func<JobProgress, JobProgress> change)
        => (from turn in Scopes.Acquired(IO.liftAsync(env => _saving.WaitAsync(env.Token).ToUnit()), _ => IO.lift(() => ignore(_saving.Release())))
            from next in _progress.SwapIO(change)
            from saved in scope.Checkpoint(RenderQueue.Encoded(next))
            from told in Signalled
            select next).Bracket();
}
