using System.Text.Json;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Events;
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
    private static readonly Rasm.Storage.ExecutionPolicy s_policy = new(Retry: Schedule.exponential(TimeSpan.FromMilliseconds(50)) | Schedule.recurs(6));
    private static readonly FileExtension s_model = FileExtension.Create(".3dm");
    private static readonly NamePart s_models = NamePart.Create("models");
    private static readonly NamePart s_tiles = NamePart.Create("tiles");

    internal static StoreCodec<JsonElement> Codec { get; } = StoreCodec.Json<JsonElement>(s_options);

    public string Name { get; init; } = "renders";

    public static RenderQueue In(FolderPath folder) {
        FolderAddress address = new(folder);
        return new(address, folder, address.Clock);
    }

    // --- [CODECS]

    internal static Fin<QueuedJob> Decoded(Guid id, JsonElement data, Option<JsonElement> checkpoint)
        => RhinoJson.Decoded(nameof(QueuedJob), () => checkpoint.IfNone(data).Deserialize<QueuedJob>(s_options)).Map(job => job with { Id = id });

    internal static JsonElement Encoded(QueuedJob job) => JsonSerializer.SerializeToElement(job, s_options);

    // --- [FILES]

    public Fin<FilePath> Model(Guid submission)
        => from models in Folder.Subfolder([s_models])
           from name in Part(submission)
           select models[name, s_model];

    internal Fin<FolderPath> Tiles => Folder.Subfolder([s_tiles]);

    internal static Fin<FolderPath> JobTiles(Fin<FolderPath> root, Guid job)
        => root.Bind(folder => Part(job).Bind(name => folder.Subfolder([name])));

    private static Fin<NamePart> Part(Guid id) => NamePart.From(id.ToString("N"));

    public IO<long> Bytes
        => IO.liftAsync(env => Task.Run(() => Directory.Exists(Folder.To())
            ? new DirectoryInfo(Folder.To()).EnumerateFiles("*", SearchOption.AllDirectories).Sum(static file => file.Length) : 0L, env.Token));

    // --- [SUBMISSION]

    public IO<Seq<QueuedJob>> Submit(RhinoDoc doc, params Seq<QueuedJob> jobs) => Submitted(doc, jobs, copied: true);

    internal IO<Seq<QueuedJob>> Submitted(RhinoDoc doc, Seq<QueuedJob> jobs, bool copied)
        => from author in WorkerId.Current
           from source in IO.lift(() => doc.SavedFile).OnMainThread
           let submission = Guid.CreateVersion7()
           let stated = jobs.Map(job => new QueuedJob(job.Program, job.Version, job.Title, job.Frames, job.Work) {
               Weight = job.Weight, Key = job.Key, Priority = job.Priority, Delay = job.Delay,
               Submission = submission, Together = jobs.Count, Source = source, Document = doc.RuntimeSerialNumber, Author = Some(author),
           }).Strict()
           from model in IO.lift(Model(submission))
           from folder in IO.lift(() => Directory.CreateDirectory(model.Folder.To()))
           from written in when(copied, doc.Write([new DocumentFile(model, ModelFormat.Default)], FileWriteMode.CreateNew).Map(unit)).As()
           from outcomes in Use(store => Enqueued(store, stated))
               .Ensuring(result => unless(result.Exists(static rows => rows.Exists(static row => !row.Deduplicated)), IO.lift(() => File.Delete(model.To()))).As())
           select stated.Zip(outcomes).Map(static row => row.First with { Id = row.Second.Value }).Strict();

    private IO<Seq<WriteOutcome<Guid>>> Enqueued(Store store, Seq<QueuedJob> jobs)
        => jobs.FoldM(Seq<WriteOutcome<Guid>>(), (held, job) =>
            store.Run(Work.Enqueue(Name, RenderProgram.Partition(job.Program, job.Version), Encoded(job), Codec, int.MaxValue, job.Priority,
                    Some(job.Delay + NodaTime.Duration.FromTicks(10L * held.Count)), job.Key.Map(static key => new Dedupe(key)))).Map(held.Add)
            | @catch(error => held.Filter(static done => !done.Deduplicated)
                .IterM(done => store.Run(Work.Release(Name, done.Value, new ReleaseAction.Cancel())).Map(unit)) >> IO.fail<Seq<WriteOutcome<Guid>>>(error))).Uninterrupted;

    // --- [READS]

    public IO<Seq<QueuedJob>> Read(params Seq<RenderProgram> programs) => Use(store => Read(store, programs));

    internal IO<Seq<QueuedJob>> Read(Store store, Seq<RenderProgram> programs)
        => from jobs in Forecast(store, programs)
           from running in RenderWorker.Running
           let states = toHashMap(running.Map(static drawn => (drawn.Id, drawn.State)))
           let current = jobs.Map(job => job.Ended ? job : states.Find(job.Id).Map(state => job with { State = state }).IfNone(job))
           from located in IO.lift(() => current.Map(Located).Strict()).OnMainThread
           select located;

    internal IO<Seq<QueuedJob>> Forecast(Store store, Seq<RenderProgram> programs)
        => from now in Now
           from items in store.Run(Work.Inspect(Name, Codec, Codec))
           select QueueForecast.Of(items, now, toHashSet(programs.Bind(static program => program.Partitions)));

    internal static QueuedJob Located(QueuedJob job)
        => job with {
            Origin = job.Author.Filter(static author => author.IsCurrent()).Bind(_ => RhinoDoc.Live(job.Document))
                || job.Source.Bind(static path => Optional(RhinoDoc.FromFilePath(path.To()))),
        };

    internal IO<Seq<WorkItem<Unit, Unit>>> Unfinished(Store store) => store.Run(Work.Inspect(Name, new WorkFilter(Status: [WorkStatus.Ready, WorkStatus.Leased])));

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
                .Select(static file => (file.Name, Written: file.LastWriteTimeUtc, file.Length))).Strict(), env.Token))
            let moved = files != prior.Files
            from open in moved ? Use(Unfinished).Map(static rows => !rows.IsEmpty) : IO.pure(prior.Open)
            from kept in seen.SwapIO(_ => (files, open))
            select open || moved)
            | @catch(static error => error.HasException<IOException>(), static _ => IO.pure(value: false));

    // --- [CONTROL]

    public IO<bool> Cancel(Guid id)
        => from marked in Released(id, new ReleaseAction.Cancel())
           from stopped in RenderWorker.Control(id, SessionControl.Stop)
           select marked || stopped;

    public IO<bool> Resume(Guid id) => Released(id, new ReleaseAction.Requeue(None));

    public IO<bool> Prioritize(Guid id, int priority) => Released(id, new ReleaseAction.Prioritize(priority));

    public IO<bool> MoveToFront(params Seq<Guid> ids)
        => Use(store => Unfinished(store).Bind(open => {
            HashSet<Guid> chosen = toHashSet(ids);
            (Seq<WorkItem<Unit, Unit>> moving, Seq<WorkItem<Unit, Unit>> left) = open.Partition(row => chosen.Contains(row.Id));
            HashSet<Guid> found = toHashSet(moving.Map(static row => row.Id));
            int most = left.Fold(0, static (top, row) => int.Max(top, row.Priority));
            return ids.Map((id, index) => (Id: id, Priority: int.CreateSaturating((long)most + ids.Count - index)))
                .MapM(next => found.Contains(next.Id) ? store.Run(Work.Release(Name, next.Id, new ReleaseAction.Prioritize(next.Priority))) : IO.pure(value: false))
                .Map(static moved => moved.ForAll(identity));
        }));

    private IO<bool> Released(Guid id, ReleaseAction action) => Use(store => store.Run(Work.Release(Name, id, action)));

    public IO<Unit> Clear(NodaTime.Duration keep = default)
        => from before in Use(store => store.Run(Work.Inspect(Name, Codec, Codec)))
           from cleared in Use(store => store.Run(new Maintenance(FinishedWork: keep).Run()))
           from after in Use(store => store.Run(Work.Inspect(Name, Codec, Codec)))
           let left = toHashSet(after.Map(static item => item.Id))
           let models = Submissions(after)
           from tiles in before.Filter(item => !left.Contains(item.Id)).IterM(item => IO.lift(JobTiles(Tiles, item.Id)).Bind(Removed))
           from copies in toSeq(Submissions(before).Except(models)).IterM(submission => IO.lift(Model(submission)).Bind(static model => IO.lift(() => File.Delete(model.To()))))
           select unit;

    private static HashSet<Guid> Submissions(Seq<WorkItem<JsonElement, JsonElement>> items)
        => toHashSet(items.Choose(static item => Decoded(item.Id, item.Data, None).ToOption().Map(static job => job.Submission)));

    internal static IO<Unit> Removed(FolderPath folder) => when(Directory.Exists(folder.To()), IO.lift(() => Directory.Delete(folder.To(), recursive: true))).As();

    // --- [STORE]

    internal IO<T> Use<T>(Func<Store, IO<T>> body) => IO.liftAsync(env => Task.Run(() => Address.Use(Now, body, s_policy).RunAsync(env).AsTask(), env.Token));
}
