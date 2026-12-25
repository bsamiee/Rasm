using System.Threading.Channels;
using Darkroom.Queue.Planning;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Sqlite;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Darkroom.Queue.Runs;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class QueueStore {
    private sealed record StoreRevision((long Length, DateTime Created, DateTime Written) Database, (long Length, DateTime Created, DateTime Written) Journal);

    private sealed record CatalogRead(StoreRevision Revision, Instant Checked, Option<Instant> Updated, Seq<WorkItem<QueueJob, QueueProgress>> Items);

    internal const string Name = "renders";

    private static readonly Ref<Option<Store>> s_store = Ref(Option<Store>.None);
    private static readonly SemaphoreSlim s_opening = new(1);
    private static readonly Atom<long> s_changes = Atom(0L);

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_changes).Signal();

    private static readonly Atom<Option<CatalogRead>> s_catalog = Atom(Option<CatalogRead>.None);
    private static readonly SemaphoreSlim s_catalogGate = new(1);
    private static readonly Channel<Unit> s_catalogChanged = Channel.CreateBounded<Unit>(new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropWrite });

    internal static IO<Unit> Signal => s_changes.SwapIO(static revision => revision + 1).Map(unit);

    internal static IO<Unit> Watch
        => Session.AfterWork(s_store.Exchange(static _ => None)
                .Bind(static held => held.Traverse(static store => IO.liftVAsync(() => store.DisposeAsync().ToUnit())).As().Map(unit)))
            >> WatchCatalog >> Scopes.Forked(s_catalog.ValueIO.Bind(static cached =>
            cached.Exists(static held => held.Items.Exists(static item => item.Status is WorkStatus.Leased or WorkStatus.Ready))
                ? DarkroomSettings.Stored.Read.Bind(static settings => IO.yieldFor(settings.Queue.Heartbeat.Interval.ToTimeSpan())) >> Signal
                : IO.liftVAsync(static env => s_catalogChanged.Reader.ReadAsync(env.Token))).Repeat()).Map(unit);

    internal static Operation<Seq<WorkItem<QueueJob, QueueProgress>>> Items(WorkFilter? filter = null) => Work.Inspect(Name, QueueJob.Codec, QueueProgress.Codec, Optional(filter));

    internal static Operation<Seq<WorkSummary>> Summaries(WorkFilter? filter = null) => Work.Inspect(Name, Optional(filter));

    internal static string RetryQueue(WorkId batch) => $"{Name}/{batch.To():N}";

    internal static Operation<Seq<WorkItem<Guid, Guid>>> RetryRequests(WorkId batch)
        => Work.Inspect<Guid, Guid>(RetryQueue(batch), DictionaryCodec.Info<Guid>(), DictionaryCodec.Info<Guid>(), new WorkFilter(Status: Some(WorkStatus.Ready)));

    internal static IO<Unit> Release(QueueSettings settings, WorkId id, ReleaseAction action) => Use(settings, store => store.Run(Work.Release(Name, id, action))).Map(unit);

    internal static IO<T> Use<T>(QueueSettings settings, Func<Store, IO<T>> body)
        => IO.liftAsync(env => Task.Run(() => StoreFor(settings).Bind(body).RunAsync(env).AsTask(), env.Token));

    internal static IO<Store> Open(QueueSettings settings)
        => from path in Location
           from folder in IO.lift(() => Directory.CreateDirectory(path.Folder.To()))
           from opened in new SqliteAddress(Path: Some(path), BusyTimeout: Some(settings.Heartbeat.Interval / 2)).Open(IO.lift(static () => DarkroomPlugIn.Now))
           select opened;

    private static IO<Store> StoreFor(QueueSettings settings) {
        IO<Option<Store>> current = s_store.ValueIO;
        IO<Store> opened = Open(settings).Transferring(store => s_store.Exchange(_ => Some(store)).Map(_ => store)).Uninterrupted;
        IO<Store> waiting = (Scopes.Acquired(IO.liftAsync(static env => s_opening.WaitAsync(env.Token).ToUnit()),
            static _ => IO.lift(() => ignore(s_opening.Release()))) >> current.Bind(held => held.Match(
                Some: IO.pure, None: () => opened))).Bracket();
        return current.Bind(held => held.Match(Some: IO.pure, None: () => waiting));
    }

    internal static IO<FilePath> Location => IO.lift(static () => Session.PlugIn.Bind(static plugin => FilePath.From(Path.Join(plugin.SettingsDirectory, "queue.db"))));

    internal static IO<(string Partition, WriteOutcome<WorkId> Outcome)> Submit(QueueJob job, QueueSettings settings)
        => from partition in IO.lift(job.Partition)
           from now in IO.lift(static () => DarkroomPlugIn.Now)
           from queued in Use(settings, store => store.Run(Work.Enqueue(Name, partition, job, QueueJob.Codec, settings.Retries + 1, job.Priority,
               QueueRun.Delay(job.Starts, now), Some(new Dedupe(partition)))))
           select (partition, queued);

    private static IO<Unit> WatchCatalog
        => from path in Location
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
           from watching in (marks.Signal() + moved.Signal() + overflow.Signal()).PerTurn().Within(static _ => Signal)
           from enabled in IO.lift(() => ignore(watch.EnableRaisingEvents = true))
           select unit;

    internal static IO<Seq<WorkItem<QueueJob, QueueProgress>>> Catalog(QueueSettings settings)
        => from revision in Revision
           from current in s_catalog.ValueIO
           from items in current.Filter(held => held.Revision == revision).Match(Some: held => IO.pure(held.Items), None: () => Catalogued(settings))
           select items;

    private static IO<Seq<WorkItem<QueueJob, QueueProgress>>> Catalogued(QueueSettings settings) {
        IO<Seq<WorkItem<QueueJob, QueueProgress>>> read =
            (from turn in Scopes.Acquired(IO.liftAsync(static env => s_catalogGate.WaitAsync(env.Token).ToUnit()),
             static _ => IO.lift(() => ignore(s_catalogGate.Release())))
             from revision in Revision
             from now in IO.lift(static () => DarkroomPlugIn.Now)
             from cached in s_catalog.ValueIO
             let prior = cached.Filter(held => held.Checked <= now && held.Revision.Database.Created == revision.Database.Created)
             from items in cached.Filter(held => held.Revision == revision).Match(Some: held => IO.pure(held.Items), None: () =>
                 from updated in revision.Database == default && revision.Journal == default ? IO.pure(Seq<WorkItem<QueueJob, QueueProgress>>())
                     : Use(settings, store => store.Run(Items(new WorkFilter(UpdatedSince: prior.Bind(static held => held.Updated)))))
                 let replaced = toHashSet(updated.Map(static item => item.Id))
                 from observed in s_catalog.SwapIO(current => Some(Updated(current, revision, now, updated, replaced)))
                 from woken in IO.lift(() => ignore(s_catalogChanged.Writer.TryWrite(unit)))
                 select observed.Map(static held => held.Items).IfNone([]))
             select items).Bracket();
        return IO.liftAsync(env => Task.Run(() => read.RunAsync(env).AsTask(), env.Token));

        static CatalogRead Updated(Option<CatalogRead> current, StoreRevision revision, Instant now,
            Seq<WorkItem<QueueJob, QueueProgress>> updated, HashSet<WorkId> replaced) {
            Option<CatalogRead> prior = current.Filter(held => held.Checked <= now && held.Revision.Database.Created == revision.Database.Created);
            Seq<WorkItem<QueueJob, QueueProgress>> merged = prior.Map(static held => held.Items).IfNone([])
                .Filter(item => !replaced.Contains(item.Id)) + updated;
            Option<Instant> latest = updated.Map(static item => item.UpdatedAt).Max<Seq, Instant>() || prior.Bind(static held => held.Updated);
            return new CatalogRead(revision, now, latest, Recent(merged));
        }
    }

    private static Seq<WorkItem<QueueJob, QueueProgress>> Recent(Seq<WorkItem<QueueJob, QueueProgress>> rows) {
        (Seq<WorkItem<QueueJob, QueueProgress>> active, Seq<WorkItem<QueueJob, QueueProgress>> other) =
            rows.Partition(static row => row.Status is WorkStatus.Ready or WorkStatus.Leased);
        return toSeq((active + toSeq(other.GroupBy(static item => {
            Option<FilePath> origin = item.Data.Origin || Conversions.Present(!item.Data.OwnedSnapshot, item.Data.Model).Flatten();
            return (Path: origin, Serial: origin.IsNone ? item.Data.Document : 0u, Author: origin.IsNone ? item.Data.Author : None);
        })).Choose(static group => Optional(group.MaxBy(static item => item.Id.To())))).OrderBy(static item => item.Id.To())).Strict();
    }

    private static IO<StoreRevision> Revision => Location.Bind(file => IO.liftAsync(env => Task.Run(() =>
        new StoreRevision(FileRevision(file.To()), FileRevision(file.To() + "-wal")), env.Token)));

    private static (long Length, DateTime Created, DateTime Written) FileRevision(string path)
        => new FileInfo(path) is { Exists: true } file ? (file.Length, file.CreationTimeUtc, file.LastWriteTimeUtc) : default;
}
