using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderQueue(StoreAddress Address, FolderPath Folder, IO<Instant> Now) {
    private static readonly JsonSerializerOptions s_options = new(RhinoJson.Options) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip };
    private static readonly ExecutionPolicy s_policy = new(Retry: Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(6));
    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly NamePart s_models = NamePart.Create("models");
    private static readonly NamePart s_tiles = NamePart.Create("tiles");

    internal static StoreCodec<JsonElement> Codec { get; } = StoreCodec.Json<JsonElement>(s_options);

    public string Name { get; init; } = "renders";

    public static RenderQueue In(FolderPath folder) {
        FolderAddress address = new(folder);
        return new RenderQueue(address, folder, address.Clock);
    }

    // --- [CODECS]

    internal static Fin<(QueuedJob Job, Option<JobProgress> Progress)> Decoded(WorkId id, JsonElement data, Option<JsonElement> checkpoint)
        => from job in RhinoJson.Decoded(nameof(QueuedJob), () => data.Deserialize<QueuedJob>(s_options))
           from progress in checkpoint.Traverse(static saved => RhinoJson.Decoded(nameof(JobProgress), () => saved.Deserialize<JobProgress>(s_options))).As()
           select (Job: progress.Fold(job with { Id = id.To() }, static (held, saved) => held.At(saved)), Progress: progress);

    internal static JsonElement Encoded<T>(T value) => JsonSerializer.SerializeToElement(value, s_options);

    // --- [FILES]

    public Fin<FilePath> Model(Guid submission) => Folder.Subfolder([s_models]).Map(models => models[NamePart.Create(submission.ToString("N")), s_model]);

    internal Fin<FolderPath> Tiles => Folder.Subfolder([s_tiles]);

    public IO<long> Bytes
        => IO.liftAsync(env => Task.Run(() => new DirectoryInfo(Folder.To()) switch {
            { Exists: true } folder => folder.EnumerateFiles("*", SearchOption.AllDirectories).Sum(static file => file.Length),
            _ => 0L,
        }, env.Token));

    // --- [SUBMISSION]

    public IO<Seq<QueuedJob>> Submit(RhinoDoc doc, params Seq<QueuedJob> jobs) => Submitted(doc, jobs, copied: true);

    internal IO<Seq<QueuedJob>> Submitted(RhinoDoc doc, Seq<QueuedJob> jobs, bool copied)
        => from author in WorkerId.Current
           from source in IO.lift(() => Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption())).OnMainThread
           let submission = Guid.CreateVersion7()
           let stated = jobs.Map(job => job with { Submission = submission, Together = jobs.Count, Source = source, Document = doc.RuntimeSerialNumber, Author = Some(author) }).Strict()
           from model in IO.lift(Model(submission))
           from folder in IO.lift(() => Directory.CreateDirectory(model.Folder.To()))
           from written in when(copied, doc.Write([new DocumentFile(model, ModelFormat.Default)], FileWriteMode.CreateNew).Map(unit)).As()
           from outcomes in Use(store => Enqueued(store, stated))
               .Ensuring(result => unless(result.Exists(static rows => rows.Exists(static row => row is WriteOutcome<WorkId>.Created)), IO.lift(() => File.Delete(model.To()))).As())
           select stated.Zip(outcomes).Map(static row => row.First with { Id = row.Second.Value.To() }).Strict();

    private IO<Seq<WriteOutcome<WorkId>>> Enqueued(Store store, Seq<QueuedJob> jobs)
        => jobs.FoldM(Seq<WriteOutcome<WorkId>>(), (held, job) =>
            store.Run(Work.Enqueue(Name, RenderProgram.Partition(job.Program, job.Version), Encoded(job), Codec, int.MaxValue, job.Priority,
                    Some(job.Delay + NodaTime.Duration.FromTicks(10L * held.Count)), job.Key.Map(static key => new Dedupe(key)))).Map(held.Add)
            | @catch(error => held.Filter(static done => done is WriteOutcome<WorkId>.Created)
                .IterM(done => store.Run(Work.Release(Name, done.Value, new ReleaseAction.Cancel())).Map(unit)) >> IO.fail<Seq<WriteOutcome<WorkId>>>(error))).Uninterrupted;

    // --- [READS]

    public IO<Seq<QueuedJob>> Read(params Seq<RenderProgram> programs) => Use(store => Read(store, programs));

    internal IO<Seq<QueuedJob>> Read(Store store, Seq<RenderProgram> programs)
        => from jobs in Forecast(store, programs)
           from running in RenderWorker.Running
           from known in IO.lift(() => jobs.Map(job => Located(job.Ended ? job : running.Find(drawn => drawn.Id == job.Id).Map(drawn => job with { State = drawn.State }).IfNone(job))).Strict()).OnMainThread
           select known;

    internal IO<Seq<QueuedJob>> Forecast(Store store, Seq<RenderProgram> programs)
        => from now in Now
           from items in store.Run(Work.Inspect(Name, Codec, Codec))
           select QueueForecast.Of(items, now, toHashSet(programs.Bind(static program => program.Partitions)));

    internal static QueuedJob Located(QueuedJob job)
        => job with {
            Origin = job.Author.Filter(static author => author.IsCurrent()).Bind(_ => RhinoDoc.Live(job.Document))
                || job.Source.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To()))),
        };

    internal IO<Seq<WorkSummary>> Unfinished(Store store) => store.Run(Work.Inspect(Name, new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased])));

    public HostEvent<Unit> Changed(NodaTime.Duration interval)
        => new HostEvent<Unit>(Name, deliver => Scopes.Attached(
            from watched in Scopes.Forked(Address.Use(Now, store => store.Run(ChangeNotice.Watch(Name)).Bind(notices =>
                notices.ReduceIO(unit, (_, _) => IO.lift(() => deliver(unit)).Map(static _ => Reduced.Continue(unit))))))
            from seen in IO.lift(static () => Atom((Files: Seq<(string Name, DateTime Written, long Length)>(), Open: true)))
            from polled in Scopes.Forked((IO.yieldFor(interval.ToTimeSpan()) >> Moved(seen).Bind(moving => when(moving, IO.lift(() => deliver(unit))).As())).Repeat())
            select unit)).PerTurn().Signal();

    private IO<bool> Moved(Atom<(Seq<(string Name, DateTime Written, long Length)> Files, bool Open)> seen)
        => (from prior in seen.ValueIO
            from files in IO.liftAsync(env => Task.Run(() => toSeq(new DirectoryInfo(Path.Join(Folder.To(), Name)).EnumerateFiles().OrderBy(static file => file.Name, StringComparer.Ordinal)
                .Select(static file => (file.Name, file.LastWriteTimeUtc, file.Length))).Strict(), env.Token))
            from open in files == prior.Files ? IO.pure(prior.Open) : Use(Unfinished).Map(static rows => !rows.IsEmpty)
            from kept in seen.SwapIO(_ => (files, open))
            select open || files != prior.Files)
            | @catch(static error => error.HasException<IOException>(), static _ => IO.pure(value: false));

    // --- [CONTROL]

    public IO<bool> Cancel(Guid id)
        => from marked in Released(id, new ReleaseAction.Cancel())
           from stopped in RenderWorker.Control(id, SessionControl.Stop)
           select marked || stopped;

    public IO<bool> Resume(Guid id) => Released(id, new ReleaseAction.Requeue(None));

    public IO<bool> Prioritize(Guid id, int priority) => Released(id, new ReleaseAction.Prioritize(priority));

    [Description("Puts the jobs before all others, in the order given")]
    public IO<bool> MoveToFront(params Seq<Guid> ids)
        => Use(store => Unfinished(store).Bind(open => {
            int most = open.Filter(row => !ids.Exists(id => id == row.Id.To())).Fold(0, static (top, row) => int.Max(top, row.Priority));
            return ids.Map((id, index) => (Row: open.Find(row => row.Id.To() == id), Priority: int.CreateSaturating((long)most + ids.Count - index)))
                .MapM(next => next.Row.Match(
                    Some: row => store.Run(Work.Release(Name, row.Id, new ReleaseAction.Prioritize(next.Priority))),
                    None: static () => IO.pure(value: false)))
                .Map(static moved => moved.ForAll(identity));
        }));

    private IO<bool> Released(Guid id, ReleaseAction action) => IO.lift(WorkId.From(id)).Bind(job => Use(store => store.Run(Work.Release(Name, job, action))));

    public IO<Unit> Clear(NodaTime.Duration keep = default)
        => from before in Use(store => store.Run(Work.Inspect(Name, Codec, Codec)))
           from cleared in Use(store => store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention(FinishedWork: keep))))
           from after in Use(store => store.Run(Work.Inspect(Name, Codec, Codec)))
           let left = toHashSet(after.Map(static item => item.Id))
           let models = Submissions(after)
           from tiles in before.Filter(item => !left.Contains(item.Id)).IterM(item => IO.lift(Tiles.Bind(folder => folder.Subfolder([NamePart.Create(item.Id.To().ToString("N"))]))).Bind(Removed))
           from copies in toSeq(Submissions(before).Except(models)).IterM(submission => IO.lift(Model(submission)).Bind(static model => IO.lift(() => File.Delete(model.To()))))
           select unit;

    private static HashSet<Guid> Submissions(Seq<WorkItem<JsonElement, JsonElement>> items)
        => toHashSet(items.Choose(static item => Decoded(item.Id, item.Data, None).ToOption().Map(static read => read.Job.Submission)));

    internal static IO<Unit> Removed(FolderPath folder) => when(Directory.Exists(folder.To()), IO.lift(() => Directory.Delete(folder.To(), recursive: true))).As();

    // --- [STORE]

    internal IO<T> Use<T>(Func<Store, IO<T>> body) => IO.liftAsync(env => Task.Run(() => Address.Use(Now, body, s_policy).RunAsync(env).AsTask(), env.Token));
}
