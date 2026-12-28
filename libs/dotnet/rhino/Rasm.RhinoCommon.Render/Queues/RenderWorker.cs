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
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Notices;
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
        internal HashSet<Guid> Passed { get; init; }
        [Description("Jobs that failed here while another machine was at work. They are left to it for as long as it is")]
        internal HashSet<Guid> Left { get; init; }
        internal int Missed { get; init; }
        internal int Blocked { get; init; }
    }

    private static readonly NamePart s_machine = NamePart.Create("render");
    private static readonly Ref<HashMap<Place, Option<RenderWorker>>> s_workers = Ref(HashMap<Place, Option<RenderWorker>>());

    public required TimeProvider Clock { get; init; }
    public JobFailure Failure { get; init; }
    [Description("Tries after a frame failed")][Range(0, int.MaxValue)] public int FrameRetries { get => Failure is JobFailure.Last ? int.Max(1, field) : field; init; }
    [Description("Tries after a job failed to open, and after the folder of the queue failed to answer")][Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(3);
    [Description("How long a machine can stop answering before another takes its job")] public NodaTime.Duration Silence { get; init; } = NodaTime.Duration.FromSeconds(30);
    [Description("Frames of every job to render before any job goes on")][Range(0, int.MaxValue)] public int Lead { get; init; }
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

    public static IO<bool> Working(FolderPath folder) => s_workers.ValueIO.Map(held => toSeq(held.Keys).Exists(place => place.Folder == folder));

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
                   from models in Scopes.Acquired(IO.lift(() => new OpenModel(scope, Open, Clock)), static model => model.Close)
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
           let states = toHashMap(jobs.Map(static job => (job.Id, job.Status)))
           from removed in tiles.Filter(path => Guid.TryParseExact(Path.GetFileName(path), "N", out Guid id)
                   && states.Find(id).Match(Some: static status => status is WorkStatus.Completed or WorkStatus.Cancelled, None: () => Tiles.IsNone))
               .IterM(static path => IO.lift(FolderPath.From(path)).Bind(RenderQueue.Removed))
           select unit;

    private IO<Next<Round, Unit>> Served(Store store, WorkerId owner, OpenModel models, Round round) {
        IO<Round> Later(Error error, NodaTime.Duration wait, Round next) => IO.lift(() => Session.Failed(error)) >> Waited(wait).Map(_ => next with { Step = Step.Rendered });
        IO<Round> taken = Alone(from now in Queue.Now
                                from open in Queue.Unfinished(store)
                                from stays in Stays
                                let due = toSeq(open.Filter(row => row.VisibleAt <= now).OrderByDescending(static row => row.Priority).ThenBy(static row => row.VisibleAt).ThenBy(static row => row.Id))
                                let first = due.Head.Filter(row => !Partitions.Contains(row.Partition) && !round.Passed.Contains(row.Id))
                                let own = due.Filter(row => Partitions.Contains(row.Partition)).Strict()
                                let next = own.Head.Filter(_ => first.IsNone && !(Accompanied(open, now, owner) && own.ForAll(row => round.Left.Contains(row.Id))))
                                from done in next.Match(
                                    Some: row => Claimed(store, owner, models, round.Passed, row),
                                    None: () => IO.pure((Step: stays || open.Exists(row => Partitions.Contains(row.Partition)) ? Step.Waiting : Step.Over, Left: Option<Guid>.None)))
                                select new Round(this) {
                                    Step = done.Step,
                                    Passed = first.Fold(round.Passed, static (held, row) => held.TryAdd(row.Id)),
                                    Left = done.Left.Fold(round.Left, static (held, id) => held.TryAdd(id)),
                                })
            | @catch(Blocked, error => Later(error, Delay * (round.Blocked + 1), round with { Blocked = round.Blocked + 1 }))
            | @catch(error => round.Missed < Retries && Unreachable(error), error => Later(error, Silence, round with { Missed = round.Missed + 1 }));
        return from done in taken
               from waited in when(done.Step is Step.Waiting, Waited(Interval)).As()
               from asked in s_workers.Exchange(held => (held.Find(Here).Flatten().IsSome, done.Step) switch {
                   (true, _) => held.SetItem(Here, Option<RenderWorker>.None),
                   (false, Step.Over) => held.Remove(Here),
                   (false, Step.Rendered or Step.Waiting) => held,
               }).Map(held => held.Find(Here).Flatten())
               select asked.IsNone && done.Step is Step.Over ? Next.Done<Round, Unit>(unit) : Next.Loop<Round, Unit>(done with { Worker = asked.IfNone(this), Left = asked.IsSome ? [] : done.Left });
    }

    private IO<Unit> Waited(NodaTime.Duration span) => IO.liftAsync(env => Task.Delay(span.ToTimeSpan(), Clock, env.Token).ToUnit());

    private static bool Unreachable(Error error)
        => error.HasException<IOException>() || Seq(StorageReason.Unavailable, StorageReason.NotFound, StorageReason.AccessDenied, StorageReason.Contended).Exists(reason => reason.IsCauseOf(error));

    [Description("Whether this machine alone stands in the way for now, by a folder without room or one it cannot write, or a renderer at work for someone else")]
    internal static bool Blocked(Error error) => error.Only(RhinoReason.Unwritable, RhinoReason.Taken) || StorageReason.Full.IsCauseOf(error);

    [Description("Whether another machine renders from the queue now")]
    internal static bool Accompanied(Seq<WorkItem<Unit, Unit>> open, Instant now, WorkerId owner)
        => open.Exists(row => row.VisibleAt > now && row.Owner.Exists(other => !string.Equals(other.Host, owner.Host, StringComparison.OrdinalIgnoreCase)));

    private static IO<T> Alone<T>(IO<T> body)
        => IO.lift(static () => FolderPath.From(Path.Join(RhinoApp.GetDataDirectory(localUser: true, forceDirectoryCreation: true), s_machine.To())))
            .Bind(folder => FilePublication.Serialized(new FolderAddress(folder), s_machine, body));

    private IO<(Step Step, Option<Guid> Left)> Claimed(Store store, WorkerId owner, OpenModel models, HashSet<Guid> passed, WorkItem<Unit, Unit> next) {
        return from found in store.Run(Work.Lease(Queue.Name, owner, Silence, RenderQueue.Codec, RenderQueue.Codec, partition: Some(next.Partition)))
               from ran in found.Head.Traverse(RunLease).As()
               select (ran.IsSome ? Step.Rendered : Step.Waiting, ran.Flatten());

        IO<Option<Guid>> RunLease(Lease<JsonElement, JsonElement> lease)
            => RenderQueue.Decoded(lease.Id, lease.Data, lease.Resume)
                .Bind(job => Programs.Find(program => program.Partitions.Exists(name => string.Equals(name, next.Partition, StringComparison.Ordinal)))
                    .ToFin(Fault.Of(RhinoReason.Missing, next.Partition)).Map(program => (Program: program, Job: job)))
                .Match(
                    Succ: read => IO.lift(() => RenderQueue.Located(read.Job)).OnMainThread.Bind(job =>
                        use(() => new JobTurn(this, store, lease, job, read.Program, owner, passed, next.VisibleAt)).Bind(turn => turn.Run(models)).Bracket()),
                    Fail: error => store.Run(lease.Finish(WorkOutcome.DeadLetter(error.Message))).Map(static _ => false))
                .Map(left => Conversions.Present(left, lease.Id));
    }
}

internal sealed class OpenModel(EnvIO scope, Func<FilePath, DocumentSource> source, TimeProvider clock) {
    private readonly Ref<Option<(FilePath Path, Owned<RhinoDoc> Held)>> _open = Ref(Option<(FilePath Path, Owned<RhinoDoc> Held)>.None);

    internal IO<Unit> Close => _open.Exchange(static _ => None).Bind(static prior => prior.Traverse(static open => open.Held.Release).As().Map(unit)).Uninterrupted;

    internal IO<RhinoDoc> At(FilePath path)
        => from held in _open.ValueIO
           from live in IO.lift(() => held.Filter(open => open.Path == path && open.Held.Value.IsLive)).OnMainThread
           from document in live.Match(Some: static open => IO.pure(open.Held.Value), None: () => Close >> Opened(path))
           select document;

    private IO<RhinoDoc> Opened(FilePath path)
        => from opened in Scopes.Owned(Scopes.Started<RhinoDoc>(ready => source(path).Use(doc =>
               ready(doc) >> IO.liftAsync(env => Task.Delay(Timeout.InfiniteTimeSpan, clock, env.Token).ToUnit())))).Scoped(Some(scope))
           from kept in _open.Exchange(_ => Some((path, opened)))
           select opened.Value;
}

internal sealed class JobTurn(RenderWorker worker, Store store, Lease<JsonElement, JsonElement> lease, QueuedJob opening, RenderProgram program, WorkerId owner, HashSet<Guid> passed,
    Instant place) : IDisposable {
    private static readonly Atom<HashMap<Guid, JobTurn>> s_running = Atom(HashMap<Guid, JobTurn>());
    private static readonly Atom<long> s_changes = Atom(0L);

    private readonly Atom<QueuedJob> _job = Atom(opening with { Started = opening.Started || Some(lease.ExpiresAt - worker.Silence), Paused = false });
    private readonly AsyncManualResetEvent _going = new(initialState: true);
    private readonly Atom<Option<RhinoDoc>> _document = Atom(Option<RhinoDoc>.None);
    private readonly Atom<Option<WorkOutcome>> _yields = Atom(Option<WorkOutcome>.None);
    private readonly Atom<(Option<Error> Blocked, bool Left)> _refused = Atom((Blocked: Option<Error>.None, Left: false));
    private readonly Atom<HashMap<SequenceNumber, QueuedFrame>> _drawn = Atom(HashMap<SequenceNumber, QueuedFrame>());
    private readonly CancellationTokenSource _stop = new();
    private readonly SemaphoreSlim _saving = new(1);
    private readonly long _taken = worker.Clock.GetTimestamp();

    private QueuedJob Job => Shown(None);
    private int Tries => lease.Attempt >= _job.Value.Attempt ? lease.Attempt - _job.Value.Attempt : lease.Attempt;
    private Fin<FolderPath> Tiles => RenderQueue.JobTiles(worker.Scratch, opening.Id);
    private WorkOutcome Returned => WorkOutcome.Retry(place - lease.ExpiresAt - Elapsed(_taken, worker.Clock.GetTimestamp()));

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
        => _job.Value with { State = new JobState.Rendering(owner) { Frame = _job.Value.Frame, Document = _document.Value, Session = session, Paused = !_going.IsSet } };

    private IO<Unit> Toggle(bool pause) {
        IO<Unit> hold = when(pause, IO.lift(_going.Reset)).As();
        return IO.lift(() => _going.IsSet).Bind(going => !going ? unless(pause, IO.lift(_going.Set)).As() : Rendering.Bind(session => session.Match(
            Some: open => open.Control(pause ? SessionControl.Pause : SessionControl.Resume).Map(unit)
                | @catch(static error => error.Only(RhinoReason.Unavailable), _ => hold)
                | @catch(static error => error.Only(RhinoReason.Unsupported), _ => (hold >> open.Control(SessionControl.Stop).Map(unit)).Ensuring(ended => when(ended.IsFail, IO.lift(_going.Set)))),
            None: () => hold)));
    }

    private IO<Unit> Released(LeaseScope<JsonElement, JsonElement> scope)
        => IO.lift(() => _going.IsSet).Bind(going => unless(going,
            from paused in Save(scope, static job => job with { Paused = true, Frame = None })
            from resumed in Session.Waited(token => _going.WaitAsync(token).ToUnit())
            from again in Save(scope, static job => job with { Paused = false })
            select unit).As());

    // --- [LEASE]

    [Description("Whether the job failed here and is left to the machines beside this one")]
    internal IO<bool> Run(OpenModel models)
        => (from registered in Scopes.Acquired(s_running.SwapIO(running => running.AddOrUpdate(opening.Id, this)).Map(unit) >> Signalled,
                _ => s_running.SwapIO(running => running.Find(opening.Id).Exists(turn => ReferenceEquals(turn, this)) ? running.Remove(opening.Id) : running).Map(unit) >> Signalled)
            from before in worker.Queue.Read(store, worker.Programs)
            from told in worker.Report(new QueueEvent.Started(before.Find(job => job.Id == opening.Id).IfNone(() => Job), before))
            from outcome in Work.ExecuteLease(store, lease, new WorkerOptions(worker.Silence, worker.Interval, worker.Clock) {
                OnFailure = error => WorkOutcome.Retry(worker.Delay, Some(error.Message)),
                OnShutdown = () => Returned,
            }, scope => Rendered(scope, models))
            from settled in Settled(outcome, models)
            from refused in _refused.ValueIO
            from free in refused.Blocked.Match(Some: IO.fail<Unit>, None: static () => unitIO)
            select refused.Left).Bracket();

    private Seq<QueuedJob> Submitted(Seq<QueuedJob> jobs) => jobs.Filter(job => job.Submission == opening.Submission);

    private IO<Unit> Settled(LeaseRunOutcome outcome, OpenModel models)
        => outcome.Lease is LeaseOutcome.Lost ? worker.Report(new QueueEvent.Failed(Job, Fault.Of(StorageReason.Fenced, (opening.Title, owner.Host), inner: outcome.Cause), Again: true)) :
            from after in worker.Queue.Read(store, worker.Programs)
            let job = after.Find(found => found.Id == opening.Id).IfNone(() => Job)
            let together = Submitted(after).Strict()
            from finished in when(job.Ended, IO.lift(worker.Queue.Model(opening.Submission)).Bind(models.At).Bind(doc => On(doc)(job).Finish)
                | @catch(RhinoResults.NotCancelled, static error => IO.lift(() => Session.Failed(error)))).As()
            from tiles in when(job.State is JobState.Finished or JobState.Cancelled, IO.lift(Tiles).Bind(RenderQueue.Removed)).As()
            from model in when(together.Count >= opening.Together && together.ForAll(static found => found.State is JobState.Finished),
                IO.lift(worker.Queue.Model(opening.Submission)).Bind(static file => IO.lift(() => File.Delete(file.To())))).As()
            from told in worker.Report(new QueueEvent.Settled(job, after))
            select unit;

    private Func<QueuedJob, (IO<JobPlan> Plan, IO<Unit> Finish)> On(RhinoDoc doc) => program.On(doc, _job.ValueIO.Map(static job => job.Kept), Keep);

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

    private static bool Recoverable(Error error) => RhinoResults.NotCancelled(error) && !StorageReason.Fenced.IsCauseOf(error);

    private IO<WorkOutcome> Outcome(LeaseScope<JsonElement, JsonElement> scope, OpenModel models)
        => Tries > int.Max(worker.Retries, worker.FrameRetries) + 1
            ? IO.pure(WorkOutcome.DeadLetter(_job.Value.Failure.IfNone(() => Fault.Of(RhinoReason.Unfinished, (opening.Title, Tries)).Message)))
            : (from path in IO.lift(worker.Queue.Model(opening.Submission))
               from doc in models.At(path)
               from outcome in Rendered(scope, doc)
               select outcome)
                | @catch(Recoverable, error => Failed(scope, error, worker.Retries));

    private IO<WorkOutcome> Rendered(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc)
        => (from shown in Scopes.Acquired(_document.SwapIO(_ => Some(doc)), _ => _document.SwapIO(static _ => None).Map(unit))
            from closing in DocumentEvents.Closing.In(doc).Within(_ => _yields.SwapIO(_ => Conversions.Present(RhinoApp.IsClosing, Returned)).Map(unit) >> Stopped)
            from plan in On(doc)(Job).Plan
            from rendered in RhinoApp.IsRunningHeadless ? Planned(scope, doc, plan, new WorkProgress<Unit>(opening.Frames))
                : WorkProgress.Metered<Unit>(opening.Title, opening.Frames, meter => Planned(scope, doc, plan, meter))
            select WorkOutcome.Complete).Bracket()
            | @catch(error => error.Is(Errors.Cancelled) && _yields.Value.IsSome, _ => IO.lift(() => _yields.Value.IfNone(Returned)))
            | @catch(Recoverable, error => Failed(scope, error, worker.Failure is JobFailure.Last ? worker.FrameRetries : 0));

    [Description("Gives the job back to be tried after the others, or gives it up. A try does not count while this machine is blocked, or while another one is at work and can take the job. A worker that leaves out failed jobs, or stops for them, counts each try from the first frame on")]
    private IO<WorkOutcome> Failed(LeaseScope<JsonElement, JsonElement> scope, Error error, int most) {
        (int tried, QueuedJob held, bool blocked) = (Tries, _job.Value, RenderWorker.Blocked(error));
        bool begun = held.Frame.IsSome || held.Saved > opening.Saved;
        return from now in worker.Queue.Now
               from open in worker.Queue.Unfinished(store)
               let left = !blocked && (worker.Failure is JobFailure.Last || !begun) && RenderWorker.Accompanied(open, now, owner)
               let again = blocked || left || tried <= most
               from failed in Save(scope, job => job with { Failure = Some(error.Message), Frame = None, Attempt = lease.Attempt - tried + (blocked || left ? 1 : 0) })
               from others in when(!again && worker.Failure is JobFailure.Stop, worker.Queue.Read(store, worker.Programs).Bind(jobs => Submitted(jobs)
                   .Filter(job => job.Id != opening.Id && !job.Ended).IterM(job => worker.Queue.Cancel(job.Id).Map(unit)))).As()
               from noted in _refused.SwapIO(_ => (Conversions.Present(blocked, error), left))
               from logged in unless(blocked, IO.lift(() => Session.Failed(error))).As()
               from told in worker.Report(new QueueEvent.Failed(Job, error, again))
               select again ? WorkOutcome.Retry(worker.Delay, Some(error.Message)) : WorkOutcome.DeadLetter(error.Message);
    }

    // --- [FRAMES]

    private IO<Unit> Planned(LeaseScope<JsonElement, JsonElement> scope, RhinoDoc doc, JobPlan plan, WorkProgress<Unit> meter) {
        return IO.lift(() => plan.Continues(_job.Value)).Bind(_ => Monad.recur(0, retry => _job.ValueIO.Bind(start =>
            Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false), Pass()).Map(static _ => Next.Done<int, Unit>(unit))
                | @catch(error => error.Is(Errors.Cancelled) && !_going.IsSet, _ => Released(scope).Map(_ => Next.Loop<int, Unit>(retry)))
                | @catch(Recoverable, error => Again(error, _job.Value.Rendered.Count > start.Rendered.Count ? 0 : retry)))).As());

        IO<Next<int, Unit>> Again(Error error, int retry)
            => worker.Failure is JobFailure.Last || retry >= worker.FrameRetries || RenderWorker.Blocked(error) ? IO.fail<Next<int, Unit>>(error)
                : worker.Report(new QueueEvent.Failed(Job, error, Again: true)).Map(_ => Next.Loop<int, Unit>(retry + 1));

        IO<Unit> Pass()
            => from recovered in _job.ValueIO.Bind(prior => (from destination in prior.Destination
                                                             from pending in prior.Pending
                                                             select pending.Recover(destination.Folder, worker.Clock).Bind(files => Save(scope, files.Match(
                                                                 Some: receipts => Saved(pending.Number.IfNone(SequenceNumber.MinValue), made => made with { Files = receipts }),
                                                                 None: static () => static job => job with { Pending = None }))).Map(unit)).IfNone(unitIO))
               from destination in plan.Output.Traverse(output => _job.Value.Destination.Match(Some: IO.pure, None: () => output.Address(doc))).As()
               let saved = toHashSet(_job.Value.Rendered.Map(static frame => frame.Number))
               from produced in plan.Planned.Filter(frame => !saved.Contains(frame.Position)).IterM(frame => Produced(destination, frame))
               select unit;

        IO<Unit> Produced(Option<OutputAddress> destination, JobFrame frame)
            => from stored in +Monad.recur(HashSet<SequenceNumber>(), read => Made(destination, frame).Map(Next.Done<HashSet<SequenceNumber>, (Seq<FilePath> Files, Seq<FileReceipt> Receipts, NodaTime.Duration Save)>)
                   | @catch(error => Awaited(error, frame, read).IsSome, error => IO.lift(Awaited(error, frame, read).ToFin(error))
                       .Bind(other => Drawn(other, static _ => unitIO).Bind(_ => Cleared(other)).Map(_ => Next.Loop<HashSet<SequenceNumber>, (Seq<FilePath> Files, Seq<FileReceipt> Receipts, NodaTime.Duration Save)>(read.TryAdd(other.Position))))))
               from saved in Save(scope, Saved(frame.Position, made => made with { Save = made.Save + stored.Save, Files = stored.Receipts }))
               from cleared in Cleared(frame)
               from forecast in Forecast(saved.Rendered.Count)
               from announced in worker.Report(new QueueEvent.Saved(Job, stored.Files) { Forecast = forecast })
               from going in Yielding(saved.Rendered.Count)
               select unit;

        IO<(Seq<FilePath> Files, Seq<FileReceipt> Receipts, NodaTime.Duration Save)> Made(Option<OutputAddress> destination, JobFrame frame)
            => (plan.RecoverFiles?.Invoke(frame) ?? IO.pure(Option<Seq<StagedFile>>.None)).Bind(ready => ready.Match(
                Some: files => Stored(destination, frame, files), None: () => Drawn(frame, files => Stored(destination, frame, files))));

        Option<JobFrame> Awaited(Error error, JobFrame frame, HashSet<SequenceNumber> read)
            => plan.RecoverFiles is null ? None
                : error.Faults<RhinoReason>().Filter(static fault => fault.HasReason(RhinoReason.Missing)).Choose(static fault => fault.SubjectAs<(string Sequence, SequenceNumber Number)>())
                    .Bind(absent => plan.Planned.Filter(held => held.Position == absent.Number)).Find(other => other.Position != frame.Position && !read.Contains(other.Position));

        IO<T> Drawn<T>(JobFrame frame, Func<Seq<StagedFile>, IO<T>> then)
            => from tiles in IO.lift(Tiled(frame))
               from released in Released(scope)
               from opened in IO.lift(worker.Clock.GetTimestamp)
               from now in worker.Queue.Now
               from begun in Save(scope, job => job with { Frame = Some(new QueuedFrame(frame.Position, owner, now)) })
               from shown in IO.lift(() => meter.Report((begun.Rendered.Count, opening.Title))).OnMainThread
               from told in worker.Report(new QueueEvent.Rendering(Job))
               from started in IO.lift(worker.Clock.GetTimestamp)
               from done in plan.Job.At(frame, plan.Planned.TakeWhile(held => held.Position != frame.Position).Last.Bind(static held => held.Camera)).Render(doc, view =>
                   from rendered in IO.lift(worker.Clock.GetTimestamp)
                   from files in plan.Files(frame, view)
                   from kept in IO.lift(worker.Clock.GetTimestamp)
                   from timed in _drawn.SwapIO(held => held.AddOrUpdate(frame.Position, new QueuedFrame(frame.Position, owner, now) {
                       Setup = Elapsed(opened, started), Render = Elapsed(started, rendered), Save = Elapsed(rendered, kept),
                   }))
                   from after in then(files)
                   select after, Some(tiles))
               select done;

        IO<(Seq<FilePath> Files, Seq<FileReceipt> Receipts, NodaTime.Duration Save)> Stored(Option<OutputAddress> destination, JobFrame frame, Seq<StagedFile> files)
            => from opened in IO.lift(worker.Clock.GetTimestamp)
               from published in Published(destination, frame, files)
               from committed in IO.lift(worker.Clock.GetTimestamp)
               select (published.Files, published.Receipts, Elapsed(opened, committed));

        Fin<FolderPath> Tiled(JobFrame frame) => Tiles.Bind(folder => NamePart.From(frame.Position.To().ToString(CultureInfo.InvariantCulture)).Bind(name => folder.Subfolder([name])));

        IO<Unit> Cleared(JobFrame frame) => IO.lift(Tiled(frame)).Bind(RenderQueue.Removed) | @catch(static error => IO.lift(() => Session.Failed(error)));

        IO<(Seq<FilePath> Files, Seq<FileReceipt> Receipts)> Published(Option<OutputAddress> destination, JobFrame frame, Seq<StagedFile> files)
            => (from output in plan.Output
                from folder in destination
                select StagedFile.Publish(_job.Value.OutputVersion.Fold(output, static (target, version) => target with { Version = new OutputVersioning.Pinned(version) }), folder, files, frame.Number,
                    journal: Some<(TimeProvider, Func<StagedFrame, Option<OutputVersion>, IO<Unit>>)>((worker.Clock, (staged, version) =>
                        Save(scope, job => job with { Destination = Some(folder), Pending = Some(staged), OutputVersion = version || job.OutputVersion }).Map(unit))))
                    .Map(static published => (Files: published.Files.Map(static row => row.Path).Strict(), Receipts: published.Receipt.Map(static staged => staged.Manifest.Receipts).IfNone([]))))
                .IfNone(static () => IO.pure((Files: Seq<FilePath>(), Receipts: Seq<FileReceipt>())));
    }

    private Func<QueuedJob, QueuedJob> Saved(SequenceNumber number, Func<QueuedFrame, QueuedFrame> made)
        => job => job with {
            Rendered = job.Rendered.Add(made((_drawn.Value.Find(number) || job.Frame.Filter(held => held.Number == number)).IfNone(new QueuedFrame(number, owner, job.Started.IfNone(place))))),
            Frame = None,
            Pending = None,
            Attempt = lease.Attempt,
        };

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
                    && waiting.Exists(row => row.Priority == priority && row.Checkpoint.IsNone && worker.Partitions.Contains(row.Partition)), WorkOutcome.Retry())
            from yielded in when(next.IsSome, _yields.SwapIO(_ => next).Map(unit) >> IO.fail<Unit>(Errors.Cancelled)).As()
            select unit;

    // --- [PROGRESS]

    private IO<Unit> Keep(Func<Option<EncodedBytes>, Fin<EncodedBytes>> change)
        => IO.lift(() => change(_job.Value.Kept)).Bind(next => _job.SwapIO(job => job with { Kept = Some(next) })).Map(unit);

    private IO<QueuedJob> Save(LeaseScope<JsonElement, JsonElement> scope, Func<QueuedJob, QueuedJob> change)
        => (from turn in Scopes.Acquired(IO.liftAsync(env => _saving.WaitAsync(env.Token).ToUnit()), _ => IO.lift(() => ignore(_saving.Release())))
            from next in _job.SwapIO(change)
            from saved in scope.Checkpoint(RenderQueue.Encoded(next))
            from told in Signalled
            select next).Bracket();
}
