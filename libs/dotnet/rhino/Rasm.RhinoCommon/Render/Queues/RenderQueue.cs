using System.Text.Json;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Render.Queues;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderQueue(StoreAddress Address, FolderPath Folder, IO<Instant> Now) {
    private static readonly JsonSerializerOptions s_options = new(DictionaryCodec.Options) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip };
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

    internal static Fin<QueuedJob> Decoded(WorkId id, JsonElement data, Option<JsonElement> checkpoint)
        => from job in DictionaryCodec.Decoded(nameof(QueuedJob), () => data.Deserialize<QueuedJob>(s_options))
           from progress in checkpoint.Traverse(static saved => DictionaryCodec.Decoded(nameof(JobProgress), () => saved.Deserialize<JobProgress>(s_options))).As()
           select job with { Id = id.To(), Progress = progress };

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
           from now in Now
           let submission = Guid.CreateVersion7()
           let stated = jobs.Map(job => job with { Submission = submission, Source = source, Document = doc.RuntimeSerialNumber, Author = Some(author) }).Strict()
           from model in IO.lift(Model(submission))
           from folder in IO.lift(() => Directory.CreateDirectory(model.Folder.To()))
           from written in when(copied, doc.Write([new DocumentFile(model, ModelFormat.Default)], FileWriteMode.CreateNew).Map(unit)).As()
           from outcomes in Use(store => Enqueued(store, stated, now))
               .Ensuring(result => unless(result.Exists(static rows => rows.Exists(static row => row is WriteOutcome<WorkId>.Created)), IO.lift(() => File.Delete(model.To()))).As())
           select stated.Zip(outcomes).Map(static row => row.First with { Id = row.Second.Value.To() }).Strict();

    private IO<Seq<WriteOutcome<WorkId>>> Enqueued(Store store, Seq<QueuedJob> jobs, Instant now)
        => jobs.FoldM(Seq<WriteOutcome<WorkId>>(), (held, job) =>
            store.Run(Work.Enqueue(Name, RenderProgram.Partition(job.Program, job.Version), Encoded(job), Codec, int.MaxValue, job.Priority,
                    Some((job.State is JobState.Waiting { For: JobWait.Start { At: var at } } ? NodaTime.Duration.Max(NodaTime.Duration.Zero, at - now) : NodaTime.Duration.Zero)
                        + NodaTime.Duration.FromTicks(10L * held.Count)), job.Key.Map(static key => new Dedupe(key)))).Map(held.Add)
            | @catch(error => held.Filter(static done => done is WriteOutcome<WorkId>.Created)
                .IterM(done => store.Run(Work.Release(Name, done.Value, new ReleaseAction.Cancel())).Map(unit)) >> IO.fail<Seq<WriteOutcome<WorkId>>>(error))).Uninterrupted;

    // --- [READS]

    public IO<QueueReading> Read(params Seq<RenderProgram> programs)
        => from reading in Use(store => Read(store, programs))
           from running in RenderWorker.Running
           select reading with { Jobs = reading.Jobs.Map(job => job.Ended ? job : running.Find(held => held.Id == job.Id).Map(held => job with { State = held.State }).IfNone(job)).Strict() };

    internal IO<QueueReading> Read(Store store, Seq<RenderProgram> programs)
        => from now in Now
           from items in store.Run(Work.Inspect(Name, Codec, Codec))
           select QueueReading.Of(items, now, toHashSet(programs.Bind(static program => program.Partitions)));

    public HostEvent<Unit> Changed(NodaTime.Duration interval)
        => new(Name, deliver => Scopes.Attached(
            from jobs in IO.lift(() => NamePart.From(Name).Bind(name => Folder.Subfolder([name])).Map(static folder => Directory.CreateDirectory(folder.To())))
            from watch in Scopes.Acquired(IO.lift(() => new FileSystemWatcher(jobs.FullName) {
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.Size,
            }), static watcher => IO.lift(watcher.Dispose))
            let files = HostEvent.Of<FileSystemEventArgs>(handler => watch.Changed += handler.Invoke, handler => watch.Changed -= handler.Invoke)
                + HostEvent.Of<FileSystemEventArgs>(handler => watch.Created += handler.Invoke, handler => watch.Created -= handler.Invoke)
                + HostEvent.Of<FileSystemEventArgs>(handler => watch.Deleted += handler.Invoke, handler => watch.Deleted -= handler.Invoke)
            let moved = HostEvent.Of<RenamedEventArgs>(handler => watch.Renamed += handler.Invoke, handler => watch.Renamed -= handler.Invoke)
            from subscribed in (files.Signal() + moved.Signal()).PerTurn().Subscribe(_ => deliver(unit))
            from enabled in IO.lift(() => ignore(watch.EnableRaisingEvents = true))
            from seen in IO.lift(static () => Atom((Files: Seq<(string Name, DateTime Written, long Length)>(), Open: true)))
            from polled in Scopes.Forked((IO.yieldFor(interval.ToTimeSpan()) >> Moved(jobs, seen).Bind(moving => when(moving, IO.lift(() => deliver(unit))).As())).Repeat())
            select unit));

    private IO<bool> Moved(DirectoryInfo jobs, Atom<(Seq<(string Name, DateTime Written, long Length)> Files, bool Open)> seen)
        => (from prior in seen.ValueIO
            from files in IO.liftAsync(env => Task.Run(() => toSeq(jobs.EnumerateFiles().OrderBy(static file => file.Name, StringComparer.Ordinal)
                .Select(static file => (file.Name, file.LastWriteTimeUtc, file.Length))).Strict(), env.Token))
            from open in files == prior.Files ? IO.pure(prior.Open)
                : Use(store => store.Run(Work.Inspect(Name, new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased])))).Map(static rows => !rows.IsEmpty)
            from kept in seen.SwapIO(_ => (files, open))
            select open || files != prior.Files)
            | @catch(static error => error.HasException<IOException>(), static _ => IO.pure(value: false));

    // --- [CONTROL]

    public IO<bool> Cancel(Guid id) => Released(id, new ReleaseAction.Cancel());

    public IO<bool> Resume(Guid id) => Released(id, new ReleaseAction.Requeue(None));

    public IO<bool> Prioritize(Guid id, int priority) => Released(id, new ReleaseAction.Prioritize(priority));

    public IO<bool> MoveToFront(Guid id)
        => Use(store => store.Run(Work.Inspect(Name, new WorkFilter(Statuses: [WorkStatus.Ready, WorkStatus.Leased]))).Bind(open => {
            Option<int> top = open.Filter(row => row.Id.To() != id).Fold(Option<int>.None, static (most, row) => Some(int.Max(most.IfNone(row.Priority), row.Priority)));
            return open.Find(row => row.Id.To() == id).Match(
                Some: row => top.Filter(most => most >= row.Priority).Match(
                    Some: most => store.Run(Work.Release(Name, row.Id, new ReleaseAction.Prioritize(int.CreateSaturating(most + 1L)))),
                    None: static () => IO.pure(value: true)),
                None: static () => IO.pure(value: false));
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
        => toHashSet(items.Choose(static item => Decoded(item.Id, item.Data, None).ToOption().Map(static job => job.Submission)));

    internal static IO<Unit> Removed(FolderPath folder) => when(Directory.Exists(folder.To()), IO.lift(() => Directory.Delete(folder.To(), recursive: true))).As();

    // --- [STORE]

    internal IO<T> Use<T>(Func<Store, IO<T>> body) => IO.liftAsync(env => Task.Run(() => Address.Use(Now, body).RunAsync(env).AsTask(), env.Token));
}
