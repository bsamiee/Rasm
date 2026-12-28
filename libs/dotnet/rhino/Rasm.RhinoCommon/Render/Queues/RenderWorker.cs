using System.ComponentModel.DataAnnotations;
using System.Text.Json;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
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
