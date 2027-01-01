using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Files;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class FolderQueues(FolderAddress address, IO<Instant> now) {
    private static readonly FileExtension s_work = FileExtension.Create(".work");

    private static readonly StoreCodec<WorkRow> s_codec = StoreCodec.Json<WorkRow>(
        new JsonSerializerOptions(StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver())) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Skip });

    // --- [SUBMISSION]

    internal Fin<Execution<WriteOutcome<Guid>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Exclusive(queue, (folder, at) =>
            dedupe.Match(
                Some: stated => Rows(folder).Map(rows => rows.Find(row => Reserves(row, partition, stated.Key))),
                None: static () => IO.pure(Option<WorkRow>.None))
            .Bind(holder => holder.Filter(row => row.Holds(at)).Match(
                Some: static row => IO.pure(new WriteOutcome<Guid>(row.Id, Deduplicated: true)),
                None: () => Created(folder, holder, id => new WorkRow(queue, id, partition, WorkStatus.Ready, priority, at + delay.IfNone(NodaTime.Duration.Zero), at,
                    data.Kind, data.Bytes.ToArray(), maxAttempts) {
                    DedupeKey = dedupe.Map(static stated => stated.Key).ValueUnsafe(),
                    DedupeFor = dedupe.Bind(static stated => stated.For).ToNullable(),
                    HeldKey = dedupe.Map(static stated => stated.Key).ValueUnsafe(),
                }, at))));

    private IO<WriteOutcome<Guid>> Created(FolderPath folder, Option<WorkRow> spent, Func<Guid, WorkRow> stated, Instant at)
        => from id in IO.lift(Guid () => Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()))
           from released in spent.Traverse(row => Written(folder, row with { HeldKey = null })).As()
           from written in Written(folder, stated(id))
           select new WriteOutcome<Guid>(id);

    // --- [LEASES]

    internal Fin<Execution<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive)
        => Exclusive(queue, (folder, at) =>
            from found in Rows(folder)
            from token in IO.lift(Guid () => Guid.CreateVersion7(Instant.Max(at, NodaConstants.UnixEpoch).ToDateTimeOffset()))
            let rows = found.Filter(row => partition.ForAll(stated => string.Equals(row.Partition, stated, StringComparison.Ordinal))).Strict()
            let lapsed = rows.Filter(row => row.Status is WorkStatus.Leased && row.VisibleAt <= at).Map(row => row.Reopened(at)).Strict()
            let active = rows.Filter(row => row.Status is WorkStatus.Leased && row.VisibleAt > at)
            let picked = Picked(lapsed + rows.Filter(row => row.VisibleAt <= at), active, count, maxActive)
            let claimed = toHashSet(picked.Map(static row => row.Id))
            let changes = lapsed.Filter(row => !claimed.Contains(row.Id)) + picked.Map(row => row.Leased(worker, token, at, lease))
            from written in changes.FoldM(Seq<WorkRow>(), (done, row) => Written(folder, row).Map(_ => done.Add(row))
                .MapFail(error => StorageFailure.Interrupted(done.Map<object>(held => held.Status is WorkStatus.Leased ? held.Held(token) : held.Id), error)))
            select written.Filter(static row => row.Status is WorkStatus.Leased).Map(row => row.Held(token)).Strict());

    private static Seq<WorkRow> Picked(Seq<WorkRow> due, Seq<WorkRow> active, int count, Option<int> maxActive) {
        Seq<WorkRow> ordered = toSeq(due.Filter(static row => row.Status is WorkStatus.Ready && !row.CancelRequested && row.Attempts < row.MaxAttempts)
            .OrderByDescending(static row => row.Priority).ThenBy(static row => row.VisibleAt).ThenBy(static row => row.Id));
        return maxActive.Match(
            Some: limit => ordered.FoldWhile(
                (Rows: Seq<WorkRow>(), Held: LanguageExt.HashMap.createRange(active.CountBy(static row => row.Partition, StringComparer.Ordinal))),
                (state, row) => state.Held.Find(row.Partition).IfNone(0) switch {
                    var taken when taken < limit => (state.Rows.Add(row), state.Held.AddOrUpdate(row.Partition, taken + 1)),
                    _ => state,
                },
                step => step.State.Rows.Count < count).Rows,
            None: () => ordered.Take(count).Strict());
    }

    internal Fin<Execution<LeaseTransition>> Apply(string queue, Guid id, DeliveryToken token, LeaseUpdate update)
        => Exclusive(queue, (folder, at) => Row(Located(folder, id)).Bind(found => found.Filter(row => row.Fence == token.Fence && row.Token == token.Token).Match(
            Some: row => row switch {
                { Status: WorkStatus.Leased } when row.VisibleAt > at => Advanced(folder, row.Updated(update, at),
                    update is { Checkpoint.IsNone: true, Outcome.IsNone: true } ? Durability.Atomic : address.Durability),
                { Status: WorkStatus.Cancelled } => IO.pure(new LeaseTransition(LeaseOutcome.Cancelled, None)),
                _ => IO.pure(new LeaseTransition(LeaseOutcome.Lost, None)),
            },
            None: static () => IO.pure(new LeaseTransition(LeaseOutcome.Lost, None)))));

    private IO<LeaseTransition> Advanced(FolderPath folder, WorkRow row, Durability durability)
        => Written(folder, row, durability).Map(_ => new LeaseTransition(
            row.CancelRequested ? LeaseOutcome.Cancelled : LeaseOutcome.Applied,
            row.Status is WorkStatus.Leased ? Some(row.VisibleAt) : None));

    internal Fin<Execution<bool>> Release(string queue, Guid id, ReleaseAction action)
        => Exclusive(queue, (folder, at) =>
            from found in Row(Located(folder, id))
            let released = found.Bind(row => row.Released(action, at))
            from free in released.Bind(static row => Optional(row.HeldKey).Map(key => (Row: row, Key: key))).Match(
                Some: held => Rows(folder).Map(rows => !rows.Exists(row => row.Id != id && Reserves(row, held.Row.Partition, held.Key) && row.Holds(at))),
                None: static () => IO.pure(value: true))
            from unique in IO.lift(Fault.Unless(free, StorageReason.Taken, (Queue: queue, Id: id)))
            from written in released.Traverse(row => Written(folder, row)).As()
            select released.IsSome);

    // --- [INSPECTION]

    internal Fin<Execution<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(string queue, WorkFilter filter)
        => address.ResolvedFolder(queue).Map(folder => Execution.Direct(NativeFiles.Answered(queue,
            from at in now
            from rows in filter.Id.Match(Some: id => Row(Located(folder, id)).Map(static row => row.ToSeq()), None: () => Rows(folder))
            let ordered = toSeq(rows.Filter(row => Admitted(row, filter, at)).OrderBy(static row => row.Id))
            select filter.Limit.Fold(ordered, static (kept, limit) => kept.Take(limit)).Map(static row => row.Described()).Strict())));

    private static bool Admitted(WorkRow row, WorkFilter filter, Instant at)
        => (filter.Status.IsEmpty || filter.Status.Exists(status => status == row.Status))
            && filter.Partition.ForAll(partition => string.Equals(row.Partition, partition, StringComparison.Ordinal))
            && filter.StaleAfter.ForAll(span => row.HeartbeatAt <= at - span)
            && filter.After.ForAll(cursor => row.Id > cursor)
            && filter.UpdatedSince.ForAll(since => row.UpdatedAt >= since);

    // --- [MAINTENANCE]

    internal Fin<Execution<Seq<MaintenanceStep>>> Maintain(Maintenance policy, bool inspect)
        => Fault.Unless(policy.SilentSubscribers.IsNone, StorageReason.Unsupported, (Engine: typeof(FolderInterpreter), policy.SilentSubscribers)).Map(_ =>
            Execution.Direct(NativeFiles.Answered(address.Root, address.Root.Files([s_work], SearchOption.AllDirectories)
                .Bind(files => files.Map(static file => file.Folder).Distinct().MapM(folder => Maintained(folder, policy, inspect)))
                .Map(static steps => steps.Flatten().Strict()))));

    private IO<Seq<MaintenanceStep>> Maintained(FolderPath folder, Maintenance policy, bool inspect)
        => FolderLocks.Locked(folder, address,
            from at in now
            from files in folder.Files([s_work])
            from read in files.MapM(static file => FilePublication.Read(file, s_codec).Try().runFin.As().Map(row => (File: file, Row: row)))
            let subject = Path.GetRelativePath(address.Root.To(), folder.To())
            let spent = read.Filter(held => held.Row.Exists(row => row.Exists(found => Spent(found, policy, at)))).Map(static held => held.File).Strict()
            from removed in unless(inspect, spent.IterM(static file => IO.lift(() => File.Delete(file.To())))).As()
            select read.Choose(static held => held.Row.Match(Succ: static _ => Option<MaintenanceStep>.None,
                    Fail: error => Some<MaintenanceStep>(new MaintenanceStep.Finding(held.File.To(), error.Message)))).Strict()
                + (spent.IsEmpty ? Seq<MaintenanceStep>() : Seq<MaintenanceStep>(new MaintenanceStep.Removed(subject, spent.Count))));

    private static bool Spent(WorkRow row, Maintenance policy, Instant at)
        => row.Status is not (WorkStatus.Ready or WorkStatus.Leased) && policy.FinishedWork.Exists(kept => row.UpdatedAt <= at - kept)
            && (row.HeldKey is null || !row.Holds(at));

    // --- [FILES]

    private static FilePath Located(FolderPath folder, Guid id) => folder[NamePart.Create(id.ToString("N")), s_work];

    private static bool Reserves(WorkRow row, string partition, string key)
        => string.Equals(row.Partition, partition, StringComparison.Ordinal) && string.Equals(row.HeldKey, key, StringComparison.Ordinal);

    private static IO<Option<WorkRow>> Row(FilePath file)
        => FilePublication.Read(file, s_codec) | @catch(StorageReason.Unreadable.IsCauseOf, static _ => IO.pure(Option<WorkRow>.None));

    private static IO<Seq<WorkRow>> Rows(FolderPath folder) => folder.Files([s_work]).Bind(static files => files.ChooseM(Row));

    private IO<Unit> Written(FolderPath folder, WorkRow row, Option<Durability> durability = default)
        => FilePublication.Write(Located(folder, row.Id), row, s_codec, durability: durability.IfNone(address.Durability))
            .MapFail(error => !error.IsType<StorageFailure>() && StorageReason.Contended.IsCauseOf(error) ? new StorageFailure(WriteDisposition.NotStarted, row.Id, error) : error);

    private Fin<Execution<T>> Exclusive<T>(string queue, Func<FolderPath, Instant, IO<T>> body)
        => address.ResolvedFolder(queue).Map(folder => Execution.Direct(NativeFiles.Answered(queue,
            IO.lift(() => address.Confined(folder.To())).Bind(_ => FolderLocks.Locked(folder, address, now.Bind(at => body(folder, at))))), static value => value));
}
