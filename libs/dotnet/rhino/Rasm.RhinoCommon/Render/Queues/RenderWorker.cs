using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Text.Json;
using Microsoft.VisualStudio.Threading;
using NodaTime;
using Rasm.RhinoCommon.Documents;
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
    public sealed record Started(QueuedJob Job, Seq<QueuedJob> Queue) : QueueEvent(Job);
    public sealed record Rendering(QueuedJob Job) : QueueEvent(Job);

    public sealed record Saved(QueuedJob Job, Seq<FilePath> Files) : QueueEvent(Job) {
        [Description("Every job with its times, once each job queued with this one rendered its lead")] public Option<Seq<QueuedJob>> Forecast { get; init; }
    }

    public sealed record Failed(QueuedJob Job, Error Reason, bool Again) : QueueEvent(Job);
    public sealed record Settled(QueuedJob Job, Seq<QueuedJob> Queue) : QueueEvent(Job);
}

public enum JobFailure {
    [Description("Try the job again after the others")] Last,
    [Description("Leave the job out")] Skip,
    [Description("Cancel what was queued with the job")] Stop,
}

public sealed record RenderWorker(RenderQueue Queue, Seq<RenderProgram> Programs) {
    private enum Step { Rendered, Waiting, Over }

    private sealed record Place(FolderPath Folder, string Queue, HashSet<string> Programs);

    private sealed record Round(RenderWorker Worker) {
        internal Step Step { get; init; }
        internal HashSet<WorkId> Passed { get; init; }
        internal int Missed { get; init; }
    }

    private static readonly NamePart s_machine = NamePart.Create("render");
    private static readonly Ref<HashMap<Place, Option<RenderWorker>>> s_workers = Ref(HashMap<Place, Option<RenderWorker>>());

    public required TimeProvider Clock { get; init; }
    public JobFailure Failure { get; init; }

    [Description("Tries after a frame failed, at once or after the other jobs"), Range(0, int.MaxValue)]
    public int FrameRetries { get => Failure is JobFailure.Last ? int.Max(1, field) : field; init; }

    [Description("Tries after a job failed to open, and after the folder of the queue failed to answer"), Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(3);
    [Description("How long a machine can stop answering before another takes its job")] public NodaTime.Duration Silence { get; init; } = NodaTime.Duration.FromSeconds(30);
    [Description("Frames of every job to render before any job goes on"), Range(0, int.MaxValue)] public int Lead { get; init; }
    public IO<bool> Stays { get; init; } = IO.pure(value: false);
    public Option<FolderPath> Tiles { get; init; }
    public Func<FilePath, DocumentSource> Open { get; init; } = static path => new DocumentSource.Window(path) { Close = OperatingSystem.IsMacOS() };
    public Func<QueueEvent, IO<Unit>> Report { get; init; } = static _ => unitIO;

    internal HashSet<string> Partitions => toHashSet(Programs.Bind(static program => program.Partitions));

    internal Fin<FolderPath> Scratch => Tiles.Map(Fin.Succ).IfNone(() => Queue.Tiles);

    private Place Here => new(Queue.Folder, Queue.Name, Partitions);

    // --- [CONTROL]

    public static HostEvent<Unit> Changed => JobTurn.Changed;

    public static IO<Seq<QueuedJob>> Running => JobTurn.All;

    public static IO<bool> Working(FolderPath folder) => s_workers.ValueIO.Map(held => held.Keys.Exists(place => place.Folder == folder));

    public static IO<bool> Control(Guid id, SessionControl control) => JobTurn.Control(id, control);

    // --- [WORK]

    public static IO<Seq<QueuedJob>> Render(RhinoDoc doc, TimeProvider clock, Seq<(string Title, JobPlan Plan)> views, Func<RenderWorker, RenderWorker>? settings = null)
        => IO.lift(static () => FolderPath.From(Directory.CreateTempSubdirectory(nameof(RenderQueue)).FullName)).Using(folder => {
            RenderQueue queue = RenderQueue.In(folder);
            RenderProgram<int, int> program = new(nameof(Render), 1, (_, turn) => IO.pure(views[turn.Work].Plan));
            RenderWorker worker = new(queue, [program]) { Clock = clock, Open = _ => new DocumentSource.Live(doc) };
            return from jobs in IO.lift(views.Map((view, index) => program.Job(view.Title, view.Plan.Planned.Count, index)).Traverse(identity).As())
                   from submitted in queue.Submitted(doc, jobs, copied: false)
                   from ran in (settings?.Invoke(worker) ?? worker).Run
                   from rendered in queue.Read(program)
                   select rendered;
        }, RenderQueue.Removed);

    [Description("Renders until the queue is empty. Where a worker of this Rhino already does, that one looks again with these settings and this call ends")]
    public IO<Unit> Run
        => s_workers.Exchange(held => held.AddOrUpdate(Here, _ => Some(this), Option<RenderWorker>.None)).Using(
            prior => prior.ContainsKey(Here) ? unitIO
                : (from scope in IO.env
                   from owner in WorkerId.Current
                   from models in Scopes.Acquired(IO.lift(() => new OpenModel(scope, Open)), static model => model.Close)
                   from ran in Queue.Use(store => Cleaned(store, owner) >> +Monad.recur(new Round(this), round => round.Worker.Served(store, owner, models, round)))
                   select ran).Bracket(),
            (prior, result) => when(result.IsFail && !prior.ContainsKey(Here), s_workers.Exchange(held => held.Remove(Here)).Map(unit)));

    private IO<Unit> Cleaned(Store store, WorkerId worker)
        => from folder in IO.lift(Scratch)
           from tiles in IO.lift(() => Directory.Exists(folder.To()) ? toSeq(Directory.EnumerateDirectories(folder.To())).Strict() : [])
           from jobs in store.Run(Work.Inspect(Queue.Name))
           from gone in jobs.FilterM(job => job.Owner.Filter(owner => string.Equals(owner.Host, worker.Host, StringComparison.OrdinalIgnoreCase))
               .Match(Some: static owner => owner.IsLocalAlive().Map(static alive => !alive), None: static () => IO.pure(value: false)))
           from reclaimed in gone.IterM(job => store.Run(Work.Release(Queue.Name, job.Id, new ReleaseAction.Reclaim(Interval + Interval))).Map(unit))
           let states = toHashMap(jobs.Map(static job => (job.Id.To(), job.Status)))
           from removed in tiles.Filter(path => Guid.TryParseExact(Path.GetFileName(path), "N", out Guid id)
                   && states.Find(id).Match(Some: static status => status is WorkStatus.Completed or WorkStatus.Cancelled, None: () => Tiles.IsNone))
               .IterM(static path => IO.lift(FolderPath.From(path)).Bind(RenderQueue.Removed))
           select unit;

    private IO<Next<Round, Unit>> Served(Store store, WorkerId owner, OpenModel models, Round round) {
        IO<Round> taken = Alone(Taken(store, owner, models, round))
            | @catch(error => round.Missed < Retries && Unreachable(error), error => IO.lift(() => Session.Failed(error)) >> Waited(Silence).Map(_ => round with { Step = Step.Rendered, Missed = round.Missed + 1 }));
        return from done in taken
               from waited in when(done.Step is Step.Waiting, Waited(Interval)).As()
               from asked in s_workers.Exchange(held => Asked(held).IsSome ? held.SetItem(Here, Option<RenderWorker>.None) : done.Step is Step.Over ? held.Remove(Here) : held).Map(Asked)
               select asked.IsNone && done.Step is Step.Over ? Next.Done<Round, Unit>(unit) : Next.Loop<Round, Unit>(done with { Worker = asked.IfNone(this) });
    }

    private Option<RenderWorker> Asked(HashMap<Place, Option<RenderWorker>> workers) => workers.Find(Here).Flatten();

    private IO<Unit> Waited(NodaTime.Duration span) => IO.liftAsync(env => Task.Delay(span.ToTimeSpan(), Clock, env.Token).ToUnit());

    private static bool Unreachable(Error error)
        => error.HasException<IOException>() || Seq(StorageReason.Unavailable, StorageReason.NotFound, StorageReason.AccessDenied, StorageReason.Contended).Exists(reason => reason.IsCauseOf(error));

    private static IO<T> Alone<T>(IO<T> body)
        => IO.lift(static () => FolderPath.From(Path.Join(RhinoApp.GetDataDirectory(localUser: true, forceDirectoryCreation: true), s_machine.To())))
            .Bind(folder => FilePublication.Serialized(new FolderAddress(folder), s_machine, body));

    private IO<Round> Taken(Store store, WorkerId owner, OpenModel models, Round round)
        => from now in Queue.Now
           from open in Queue.Unfinished(store)
           from stays in Stays
           let due = toSeq(open.Filter(row => row.VisibleAt <= now).OrderByDescending(static row => row.Priority).ThenBy(static row => row.VisibleAt).ThenBy(static row => row.Id))
           let first = due.Head.Filter(row => !Partitions.Contains(row.Partition) && !round.Passed.Contains(row.Id))
           from step in (first.IsSome, due.Find(row => Partitions.Contains(row.Partition))) switch {
               (false, { IsSome: true } own) => own.Traverse(row => Claimed(store, owner, models, round.Passed, row)).As().Map(static step => step.IfNone(Step.Waiting)),
               _ => IO.pure(stays || open.Exists(row => Partitions.Contains(row.Partition)) ? Step.Waiting : Step.Over),
           }
           select new Round(this) { Step = step, Passed = first.Fold(round.Passed, static (held, row) => held.TryAdd(row.Id)) };

    private IO<Step> Claimed(Store store, WorkerId owner, OpenModel models, HashSet<WorkId> passed, WorkSummary next)
        => from found in store.Run(Work.Lease(Queue.Name, owner, Silence, RenderQueue.Codec, RenderQueue.Codec, partition: Some(next.Partition)))
           from ran in found.Head.Traverse(lease => RenderQueue.Decoded(lease.Id, lease.Data, lease.Resume)
                   .Bind(read => Programs.Find(program => program.Partitions.Exists(name => string.Equals(name, next.Partition, StringComparison.Ordinal)))
                       .ToFin(Fault.Of(RhinoReason.Missing, next.Partition)).Map(program => (Program: program, read.Job, read.Progress)))
                   .Match(
                       Succ: read => IO.lift(() => RenderQueue.Located(read.Job)).OnMainThread.Bind(job =>
                           use(() => new JobTurn(this, store, lease, job, read.Progress, read.Program, owner, passed, next.VisibleAt)).Bind(turn => turn.Run(models)).Bracket()),
                       Fail: error => store.Run(lease.Finish(new WorkOutcome.DeadLetter(error.Message))).Map(unit))).As()
           select ran.IsSome ? Step.Rendered : Step.Waiting;
}

internal sealed class OpenModel(EnvIO scope, Func<FilePath, DocumentSource> source) {
    private readonly Atom<Option<(FilePath Path, uint Serial, Owned<RhinoDoc> Held)>> _open = Atom(Option<(FilePath Path, uint Serial, Owned<RhinoDoc> Held)>.None);

    internal IO<Unit> Close
        => _open.ValueIO.Bind(held => _open.SwapIO(static _ => None) >> held.Traverse(static open => open.Held.Release).As().Map(unit)).Uninterrupted;

    internal IO<RhinoDoc> At(FilePath path)
        => from held in _open.ValueIO
           from live in IO.lift(() => held.Filter(open => open.Path == path && RhinoDoc.Live(open.Serial).IsSome)).OnMainThread
           from document in live.Match(
               Some: static open => IO.pure(open.Held.Value),
               None: () => from closed in Close
                           from opened in Scopes.Owned(Scopes.Started<RhinoDoc>(ready => source(path).Use(doc => ready(doc) >> IO.liftAsync(static env => Task.Delay(Timeout.InfiniteTimeSpan, env.Token).ToUnit())))).Scoped(Some(scope))
                           from kept in _open.SwapIO(_ => Some((path, opened.Value.RuntimeSerialNumber, opened)))
                           select opened.Value)
           select document;
}

internal sealed class JobTurn(RenderWorker worker, Store store, Lease<JsonElement, JsonElement> lease, QueuedJob opening, Option<JobProgress> held, RenderProgram program, WorkerId owner,
    HashSet<WorkId> passed, Instant place) : IDisposable {
    private static readonly Atom<HashMap<Guid, JobTurn>> s_running = Atom(HashMap<Guid, JobTurn>());
    private static readonly Atom<long> s_changes = Atom(0L);

    private readonly Atom<JobProgress> _progress = Atom(held.IfNone(() => new JobProgress(lease.ExpiresAt - worker.Silence)) with { Paused = false });
    private readonly AsyncManualResetEvent _going = new(initialState: true);
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private readonly Atom<Option<WorkOutcome>> _yields = Atom(Option<WorkOutcome>.None);
    private readonly CancellationTokenSource _stop = new();
    private readonly SemaphoreSlim _saving = new(1);
    private readonly long _taken = worker.Clock.GetTimestamp();

    private QueuedJob Job => Shown(None);

    private int Tries => lease.Attempt >= _progress.Value.Attempt ? lease.Attempt - _progress.Value.Attempt : lease.Attempt;

    private Fin<FolderPath> Tiles => worker.Scratch.Bind(folder => folder.Subfolder([NamePart.Create(opening.Id.ToString("N"))]));

    private WorkOutcome Returned => new WorkOutcome.Retry(place - lease.ExpiresAt - Elapsed(_taken, worker.Clock.GetTimestamp()));

    public void Dispose() {
        _stop.Dispose();
        _saving.Dispose();
    }

    // --- [CONTROL]

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_changes).Signal();

    internal static IO<Seq<QueuedJob>> All
        => s_running.ValueIO.Bind(static running => toSeq(running.Values).MapM(static turn => turn.Rendering.Map(turn.Shown)));

    internal static IO<bool> Control(Guid id, SessionControl control)
        => s_running.ValueIO.Bind(running => running.Find(id).Traverse(turn => control switch {
            SessionControl.Pause => turn.Toggle(pause: true),
            SessionControl.Resume => turn.Toggle(pause: false),
            SessionControl.Stop or SessionControl.Close => turn.Stopped,
        }).As()).Bind(static found => Signalled.Map(_ => found.IsSome));

    private static IO<Unit> Signalled => s_changes.SwapIO(static revision => revision + 1).Map(unit);

    private IO<Unit> Stopped => IO.liftAsync(() => _stop.CancelAsync().ToUnit());

    private IO<Option<RenderSession>> Rendering => _document.ValueIO.Bind(static open => open.Traverse(RenderJob.Current).As().Map(static found => found.Flatten()));

    private QueuedJob Shown(Option<RenderSession> session)
        => opening.At(_progress.Value) with { State = new JobState.Rendering(owner) { Frame = _progress.Value.Frame, Document = _document.Value, Session = session, Paused = !_going.IsSet } };

    private IO<Unit> Toggle(bool pause) {
        IO<Unit> hold = when(pause, IO.lift(_going.Reset)).As();
        return IO.lift(() => _going.IsSet).Bind(going => !going ? unless(pause, IO.lift(_going.Set)).As() : Rendering.Bind(session => session.Match(
            Some: open => open.Control(pause ? SessionControl.Pause : SessionControl.Resume).Map(unit)
                | @catch(static error => error.Only(RhinoReason.Unavailable), _ => hold)
                | @catch(static error => error.Only(RhinoReason.Unsupported), _ => (hold >> open.Control(SessionControl.Stop).Map(unit)).Ensuring(stopped => when(stopped.IsFail, IO.lift(_going.Set)))),
            None: () => hold)));
    }

    private IO<Unit> Released(LeaseScope<JsonElement, JsonElement> scope)
        => IO.lift(() => _going.IsSet).Bind(going => unless(going,
            from paused in Save(scope, static progress => progress with { Paused = true, Frame = None })
            from resumed in Session.Waited(token => _going.WaitAsync(token).ToUnit())
            from again in Save(scope, static progress => progress with { Paused = false })
            select unit).As());

    // --- [LEASE]

    internal IO<Unit> Run(OpenModel models)
        => (from registered in Scopes.Acquired(s_running.SwapIO(running => running.AddOrUpdate(opening.Id, this)) >> Signalled,
                _ => s_running.SwapIO(running => running.Remove(opening.Id)) >> Signalled)
            from before in worker.Queue.Read(store, worker.Programs)
            from told in worker.Report(new QueueEvent.Started(before.Find(job => job.Id == opening.Id).IfNone(() => Job), before))
            from outcome in Work.ExecuteLease(store, lease, new LeaseRunnerOptions(worker.Silence, worker.Interval, worker.Clock) {
                OnFailure = error => new WorkOutcome.Retry(worker.Delay, Some(error.Message)),
                OnShutdown = () => Returned,
            }, scope => Rendered(scope, models))
            from settled in Settled(outcome)
            select unit).Bracket();

    private Seq<QueuedJob> Submitted(Seq<QueuedJob> jobs) => jobs.Filter(job => job.Submission == opening.Submission);

    private IO<Unit> Settled(LeaseRunOutcome outcome)
        => outcome is LeaseRunOutcome.Lost lost ? worker.Report(new QueueEvent.Failed(Job, Fault.Of(StorageReason.Fenced, (opening.Title, owner.Host), inner: lost.Cause), Again: true)) :
            from after in worker.Queue.Read(store, worker.Programs)
            let job = after.Find(found => found.Id == opening.Id).IfNone(() => Job)
            let together = Submitted(after).Strict()
            from tiles in when(job.State is JobState.Finished or JobState.Cancelled, IO.lift(Tiles).Bind(RenderQueue.Removed)).As()
            from model in when(together.Count >= opening.Together && together.ForAll(static found => found.State is JobState.Finished),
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
                return _yields.Value.IfNone(static () => Errors.Cancelled.Throw<WorkOutcome>());
            }
        });

    private static bool Recoverable(Error error) => !error.Is(Errors.Cancelled) && !error.IsCancellation && !StorageReason.Fenced.IsCauseOf(error);

    private IO<WorkOutcome> Outcome(LeaseScope<JsonElement, JsonElement> scope, OpenModel models)
        => Tries > int.Max(worker.Retries, worker.FrameRetries) + 1
            ? IO.pure<WorkOutcome>(new WorkOutcome.DeadLetter(_progress.Value.Failure.IfNone(() => Fault.Of(RhinoReason.Unfinished, (opening.Title, Tries)).Message)))
            : (from path in IO.lift(worker.Queue.Model(opening.Submission))
               from doc in models.At(path)
               from outcome in Rendered(scope, doc)
               select outcome)
                | @catch(Recoverable, error => Refused(error, Tries <= worker.Retries));

    private IO<WorkOutcome> Rendered(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc)
        => (from shown in Scopes.Acquired(_document.SwapIO(_ => Some(doc)), _ => _document.SwapIO(static _ => None).Map(unit))
            from closing in DocumentEvents.Closing.In(doc).Within(_ => _yields.SwapIO(_ => Conversions.Present(RhinoApp.IsClosing, Returned)) >> Stopped)
            let turn = program.On(doc, _progress.ValueIO.Map(static progress => progress.Kept), Keep)
            from plan in turn(Job).Plan
            from rendered in RhinoApp.IsRunningHeadless ? Planned(scope, doc, plan, new WorkProgress<Unit>(opening.Frames))
                : WorkProgress.Metered<Unit>(opening.Title, opening.Frames, meter => Planned(scope, doc, plan, meter))
            from finished in turn(Job).Finish
            select (WorkOutcome)new WorkOutcome.Complete()).Bracket()
            | @catch(error => error.Is(Errors.Cancelled) && _yields.Value.IsSome, _ => IO.lift(() => _yields.Value.IfNone(Returned)))
            | @catch(Recoverable, error =>
                from failed in Save(scope, progress => progress with { Failure = Some(error.Message), Frame = None })
                from others in when(worker.Failure is JobFailure.Stop, worker.Queue.Read(store, worker.Programs).Bind(jobs => Submitted(jobs)
                    .Filter(job => job.Id != opening.Id && !job.Ended).IterM(job => worker.Queue.Cancel(job.Id).Map(unit)))).As()
                from outcome in Refused(error, worker.Failure is JobFailure.Last && Tries <= worker.FrameRetries)
                select outcome);

    private IO<WorkOutcome> Refused(Error error, bool again)
        => worker.Report(new QueueEvent.Failed(Job, error, again)).Map<WorkOutcome>(_ => again ? new WorkOutcome.Retry(worker.Delay, Some(error.Message)) : new WorkOutcome.DeadLetter(error.Message));

    // --- [FRAMES]

    private IO<Unit> Planned(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc, JobPlan plan, WorkProgress<Unit> meter) {
        return IO.lift(() => plan.Continues(_progress.Value)).Bind(_ => Monad.recur(0, retry => _progress.ValueIO.Bind(start =>
            Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false), Pass()).Map(static _ => Next.Done<int, Unit>(unit))
                | @catch(error => error.Is(Errors.Cancelled) && !_going.IsSet, _ => Released(scope).Map(_ => Next.Loop<int, Unit>(retry)))
                | @catch(Recoverable, error => Again(error, _progress.Value.Rendered.Count > start.Rendered.Count ? 0 : retry)))).As());

        IO<Next<int, Unit>> Again(Error error, int retry)
            => worker.Failure is JobFailure.Last || retry >= worker.FrameRetries ? IO.fail<Next<int, Unit>>(error)
                : worker.Report(new QueueEvent.Failed(Job, error, Again: true)).Map(_ => Next.Loop<int, Unit>(retry + 1));

        IO<Unit> Pass()
            => from recovered in Recovered(scope)
               from destination in plan.Output.Traverse(output => _progress.Value.Destination.Match(Some: IO.pure, None: () => output.Address(doc))).As()
               let saved = toHashSet(_progress.Value.Rendered.Map(static frame => frame.Number))
               from produced in plan.Planned.Zip(Option<CameraView>.None.Cons(plan.Planned.Map(static frame => frame.Camera)))
                   .Filter(pair => !saved.Contains(pair.First.Position)).IterM(pair => Produced(destination, pair.First, pair.Second))
               select unit;

        IO<Unit> Produced(Option<OutputAddress> destination, JobFrame frame, Option<CameraView> previous)
            => from tiles in IO.lift(Tiles.Bind(folder => NamePart.From(frame.Position.To().ToString(CultureInfo.InvariantCulture)).Bind(name => folder.Subfolder([name]))))
               from ready in plan.RecoverFiles?.Invoke(frame) ?? IO.pure(Option<Seq<StagedFile>>.None)
               from saved in ready.Match(
                   Some: files => Published(destination, frame, files).Bind(published => Save(scope, Saved(frame.Position, made => made with { Files = published.Receipts }))).Map(unit),
                   None: () => Drawn(destination, frame, previous, tiles))
               from cleared in RenderQueue.Removed(tiles) | @catch(static error => IO.lift(() => Session.Failed(error)))
               select unit;

        IO<Unit> Drawn(Option<OutputAddress> destination, JobFrame frame, Option<CameraView> previous, FolderPath tiles)
            => from released in Released(scope)
               from opened in IO.lift(worker.Clock.GetTimestamp)
               from now in worker.Queue.Now
               from begun in Save(scope, progress => progress with { Frame = Some(new QueuedFrame(frame.Position, owner, now)) })
               from shown in IO.lift(() => meter.Report((begun.Rendered.Count, opening.Title))).OnMainThread
               from told in worker.Report(new QueueEvent.Rendering(Job))
               from started in IO.lift(worker.Clock.GetTimestamp)
               from drawn in plan.Job.At(frame, previous).Render(doc, view =>
                   from rendered in IO.lift(worker.Clock.GetTimestamp)
                   from files in plan.Files(frame, view)
                   from published in Published(destination, frame, files)
                   from committed in IO.lift(worker.Clock.GetTimestamp)
                   select (Rendered: rendered, Committed: committed, published.Files, published.Receipts), Some(tiles))
               from saved in Save(scope, Saved(frame.Position, made => made with {
                   Setup = Elapsed(opened, started),
                   Render = Elapsed(started, drawn.Rendered),
                   Save = Elapsed(drawn.Rendered, drawn.Committed),
                   Files = drawn.Receipts,
               }))
               from forecast in Forecast(saved.Rendered.Count)
               from announced in worker.Report(new QueueEvent.Saved(Job, drawn.Files) { Forecast = forecast })
               from going in Yielding(saved.Rendered.Count)
               select unit;

        IO<(Seq<FilePath> Files, Seq<FileReceipt> Receipts)> Published(Option<OutputAddress> destination, JobFrame frame, Seq<StagedFile> files)
            => (from output in plan.Output
                from folder in destination
                select StagedFile.Publish(_progress.Value.Version.Fold(output, static (target, version) => target with { Version = new OutputVersioning.Pinned(version) }), folder, files, frame.Number,
                    journal: Some<(TimeProvider, Func<StagedFrame, Option<OutputVersion>, IO<Unit>>)>((worker.Clock, (staged, version) =>
                        Save(scope, progress => progress with { Destination = Some(folder), Pending = Some(staged), Version = version || progress.Version }).Map(unit))))
                    .Map(static published => (Files: published.Files.Map(static row => row.Path).Strict(), Receipts: published.Receipt.Map(static staged => staged.Manifest.Receipts).IfNone([]))))
                .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipts: Seq<FileReceipt>())));
    }

    private IO<Unit> Recovered(LeaseScope<JsonElement, JsonElement> scope)
        => _progress.ValueIO.Bind(prior => (from destination in prior.Destination
                                            from pending in prior.Pending
                                            select pending.Recover(destination.Folder, worker.Clock).Bind(files => Save(scope, files.Match(
                                                Some: receipts => Saved(pending.Number.IfNone(SequenceNumber.MinValue), made => made with { Files = receipts }),
                                                None: static () => static progress => progress with { Pending = None }))).Map(unit)).IfNone(unitIO));

    private Func<JobProgress, JobProgress> Saved(SequenceNumber number, Func<QueuedFrame, QueuedFrame> made) => progress => progress.Saved(number, owner, lease.Attempt, made);

    private NodaTime.Duration Elapsed(long start, long end) => NodaTime.Duration.FromTimeSpan(worker.Clock.GetElapsedTime(start, end));

    private IO<Option<Seq<QueuedJob>>> Forecast(int saved)
        => saved != worker.Lead || saved >= opening.Frames ? IO.pure(Option<Seq<QueuedJob>>.None)
            : worker.Queue.Read(store, worker.Programs).Map(jobs => Conversions.Present(Submitted(jobs).ForAll(static job => job.Ended || job.Started.IsSome), jobs));

    private IO<Unit> Yielding(int saved)
        => saved >= opening.Frames ? unitIO :
            from now in worker.Queue.Now
            from open in worker.Queue.Unfinished(store)
            let priority = open.Find(row => row.Id == lease.Id).Map(static row => row.Priority).IfNone(0)
            let waiting = open.Filter(row => row.Status is WorkStatus.Ready && row.VisibleAt <= now && !passed.Contains(row.Id)).Strict()
            let next = Conversions.Present(waiting.Exists(row => row.Priority > priority), Returned)
                || Conversions.Present(worker.Lead > 0 && saved >= worker.Lead
                    && waiting.Exists(row => row.Priority == priority && !row.HasCheckpoint && worker.Partitions.Contains(row.Partition)), (WorkOutcome)new WorkOutcome.Retry(NodaTime.Duration.Zero))
            from yielded in when(next.IsSome, _yields.SwapIO(_ => next) >> IO.fail<Unit>(Errors.Cancelled)).As()
            select unit;

    // --- [PROGRESS]

    private IO<Unit> Keep(Func<Option<EncodedBytes>, Fin<EncodedBytes>> change)
        => IO.lift(() => change(_progress.Value.Kept)).Bind(next => _progress.SwapIO(progress => progress with { Kept = Some(next) })).Map(unit);

    private IO<JobProgress> Save(LeaseScope<JsonElement, JsonElement> scope, Func<JobProgress, JobProgress> change)
        => (from turn in Scopes.Acquired(IO.liftAsync(env => _saving.WaitAsync(env.Token).ToUnit()), _ => IO.lift(() => ignore(_saving.Release())))
            from next in _progress.SwapIO(change)
            from saved in scope.Checkpoint(RenderQueue.Encoded(next))
            from told in Signalled
            select next).Bracket();
}
