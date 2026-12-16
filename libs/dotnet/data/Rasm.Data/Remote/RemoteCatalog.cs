using System.IO.Pipelines;
using Rasm.Data.Files;
using Rasm.Data.Records;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record FilterExpression {
    internal sealed record All(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Any(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Not(FilterExpression Term) : FilterExpression;

    internal sealed record Compare(string Column, CompareOp Op, FilterValue Value) : FilterExpression;

    internal sealed record In(string Column, Seq<FilterValue> Values) : FilterExpression;

    internal sealed record IsNull(string Column) : FilterExpression;

    internal static FilterExpression From<T>(Filter<T> filter) where T : class
        => filter switch {
            Filter<T>.All { Terms: var terms } => new All(terms.Map(static term => From(term))),
            Filter<T>.Any { Terms: var terms } => new Any(terms.Map(static term => From(term))),
            Filter<T>.Not { Term: var term } => new Not(From(term)),
            Filter<T>.Compare { Column: var column, Op: var op, Value: var value } => new Compare(column.MemberName, op, value),
            Filter<T>.In { Column: var column, Values: var values } => new In(column.MemberName, values),
            Filter<T>.IsNull { Column: var column } => new IsNull(column.MemberName),
        };

    internal Fin<Filter<T>> Bind<T>() where T : class
        => this switch {
            All { Terms: var terms } => terms.Traverse(static term => term.Bind<T>()).As().Map<Filter<T>>(static bound => new Filter<T>.All(bound)),
            Any { Terms: var terms } => terms.Traverse(static term => term.Bind<T>()).As().Map<Filter<T>>(static bound => new Filter<T>.Any(bound)),
            Not { Term: var term } => term.Bind<T>().Map<Filter<T>>(static bound => new Filter<T>.Not(bound)),
            Compare { Column: var column, Op: var op, Value: var value } => ColumnRef<T>.Named(column).Map<Filter<T>>(bound => new Filter<T>.Compare(bound, op, value)),
            In { Column: var column, Values: var values } => ColumnRef<T>.Named(column).Map<Filter<T>>(bound => new Filter<T>.In(bound, values)),
            IsNull { Column: var column } => ColumnRef<T>.Named(column).Map<Filter<T>>(static bound => new Filter<T>.IsNull(bound)),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Command {
    internal sealed record GetDocument(string Collection, string Key) : Command;

    internal sealed record PutDocument(string Collection, string Key, EncodedBytes Content, Option<int> Version, Option<Precondition> When) : Command;

    internal sealed record DeleteDocument(string Collection, string Key, Option<Precondition> When) : Command;

    internal sealed record ListDocuments(string Collection, Page Page) : Command;

    internal sealed record GetValue(string Keyspace, string Key) : Command;

    internal sealed record SetValue(string Keyspace, string Key, EncodedBytes Value, Option<Precondition> When, Option<NodaTime.Duration> Expiry) : Command;

    internal sealed record RemoveValue(string Keyspace, string Key, Option<Precondition> When) : Command;

    internal sealed record ScanValues(string Keyspace, Page Page) : Command;

    internal sealed record SelectRows(string Type, Option<FilterExpression> Where, Seq<(string Column, SortOrder Order)> Order, Option<int> Limit) : Command;

    internal sealed record WriteRows(string Type, WriteMode Mode, Seq<EncodedBytes> Rows) : Command;

    internal sealed record UpdateRows(string Type, FilterExpression Where, Seq<(string Column, Option<FilterValue> Value)> Updates) : Command;

    internal sealed record DeleteRows(string Type, FilterExpression Where) : Command;

    internal sealed record Reconcile(SchemaMode Mode) : Command;

    internal sealed record Maintain(MaintenanceMode Mode, Retention Retention) : Command;

    internal sealed record AppendEvents(string Type, StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags) : Command;

    internal sealed record ReadEvents(string Type, Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit) : Command;

    internal sealed record Enqueue(string Queue, string Partition, EncodedBytes Data, int Priority, int MaxAttempts, Option<NodaTime.Duration> Delay, Option<Dedupe> Dedupe)
        : Command;

    internal sealed record Lease(string Queue, WorkerId Worker, NodaTime.Duration Duration, int Count, Option<string> Partition) : Command;

    internal sealed record UpdateLease(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action) : Command;

    internal sealed record Release(string Queue, WorkId Id, ReleaseAction Action) : Command;

    internal sealed record Inspect(string Queue, WorkFilter Where) : Command;

    internal sealed record HeadBlob(string Key) : Command;

    internal sealed record WriteBlob(BlobTarget Target, ReadOnlyMemory<byte> Data, BlobHeaders Headers, Option<Precondition> When) : Command;

    internal sealed record CopyBlob(BlobTarget Target, string SourceKey, BlobHeaders Headers, Option<Precondition> When) : Command;

    internal sealed record DeleteBlob(string Key, Option<Precondition> When) : Command;

    internal sealed record ListBlobs(Page Page) : Command;

    internal sealed record PresignBlob(string Key, PresignMethod Method, NodaTime.Duration Expiry) : Command;

    internal sealed record PrepareStage(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries) : Command;

    internal sealed record SealStage(Guid StageId, string Prefix, DigestKind Digest) : Command;

    internal sealed record CommitStage(Guid StageId, string Prefix, Option<Precondition> When) : Command;

    internal sealed record DiscardStage(Guid StageId, string Prefix) : Command;

    internal sealed record RecoverStages(string Prefix, NodaTime.Duration StaleAfter, Option<Precondition> When) : Command;

    internal sealed record QueryIndex(string Type, SearchMode Mode, Option<FilterExpression> Filter, int Limit) : Command;

    internal sealed record RebuildIndex(string Type) : Command;

    internal sealed record EvictKey(string Region, string Key) : Command;

    internal sealed record EvictTag(string Region, string Tag) : Command;

    internal sealed record Publish(string Channel, string Message) : Command;
}

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record Reply {
    internal static Fin<T> At<T>(Seq<Reply> values, int index) where T : Reply
        => index >= 0 && index < values.Count && values[index] is T reply
            ? reply
            : Fault.Of(DataReason.Unreadable, (Expected: typeof(T), Index: index, Received: values.Count));

    internal static Fin<RecordedEvent<TResult>> Convert<T, TResult>(RecordedEvent<T> recorded, Func<T, Fin<TResult>> convert)
        where T : class where TResult : class
        => convert(recorded.Data).Map(data => new RecordedEvent<TResult>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags));

    internal static Fin<Hit<TResult>> Convert<T, TResult>(Hit<T> hit, Func<T, Fin<TResult>> convert) where T : class where TResult : class
        => convert(hit.Value).Map(value => new Hit<TResult>(value, hit.Score, hit.Highlights));

    internal sealed record Void : Reply;

    internal sealed record Flag(bool Value) : Reply;

    internal sealed record Count(Option<long> Value) : Reply;

    internal sealed record Revised(Revision Value) : Reply;

    internal sealed record Document(Option<Stored<EncodedBytes>> Value) : Reply;

    internal sealed record Documents(Seq<Stored<Unit>> Value) : Reply;

    internal sealed record Entry(Option<(EncodedBytes Value, Revision Revision)> Value) : Reply;

    internal sealed record Strings(Seq<string> Value) : Reply;

    internal sealed record Encoded(Seq<EncodedBytes> Value) : Reply;

    internal sealed record SchemaSteps(Seq<SchemaStep> Value) : Reply;

    internal sealed record MaintenanceSteps(Seq<MaintenanceStep> Value) : Reply;

    internal sealed record Receipt(StreamReceipt Value) : Reply;

    internal sealed record Events(Seq<RecordedEvent<EncodedBytes>> Value) : Reply;

    internal sealed record Work(WriteOutcome<WorkId> Value) : Reply;

    internal sealed record Leases(Seq<Lease<EncodedBytes, EncodedBytes>> Value) : Reply;

    internal sealed record LeaseStatus(LeaseOutcome Value) : Reply;

    internal sealed record WorkItems(Seq<WorkItem<EncodedBytes, EncodedBytes>> Value) : Reply;

    internal sealed record Blobs(Seq<BlobMeta> Value) : Reply;

    internal sealed record File(WriteOutcome<FileReceipt> Value) : Reply;

    internal sealed record Link(Uri Value) : Reply;

    internal sealed record Manifests(Seq<StageManifest> Value) : Reply;

    internal sealed record Hits(Seq<Hit<EncodedBytes>> Value) : Reply;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RemoteCatalog {
    internal const StoreCapabilities Forwarded = ~(StoreCapabilities.InteractiveTransaction | StoreCapabilities.LocalCache | StoreCapabilities.BatchStreams);

    private readonly HashMap<string, Entry> _entries;

    private RemoteCatalog(HashMap<string, Entry> entries) => _entries = entries;

    public static RemoteCatalog Empty { get; } = new(HashMap<string, Entry>());

    public RemoteCatalog WithType<T>(StoreCodec<T> codec) where T : class => new(_entries.AddOrUpdate(Named<T>(), new Entry<T>(codec)));

    internal static string Named<T>() => typeof(T).FullName ?? typeof(T).Name;

    internal Option<StoreCodec<T>> Codec<T>() where T : class => _entries.Find(Named<T>()).Bind(static entry => entry is Entry<T> typed ? Some(typed.Codec) : None);

    public IO<Unit> Handle(Store target, PipeReader input, PipeWriter output)
        => Frame.Read(input)
            .Bind(frame => Dispatch(target, input, output, frame))
            .IfFail(error => new Frame.Closed(Refusal.Of(error)).Written(output))
            .Map(static _ => unit);

    private IO<bool> Dispatch(Store target, PipeReader input, PipeWriter output, Frame frame)
        => frame switch {
            Frame.Hello { Version: Frame.Protocol } => new Frame.Welcome(target.Interpreter.Capabilities & Forwarded, toSeq(_entries.Keys)).Written(output),
            Frame.Run run => target.Run(run.Scope.Fold(run.Commands.Traverse(Planned).As(), static (commands, scope) => commands.In(scope)))
                .Bind(values => new Frame.Ran(values).Written(output)),
            Frame.Open { Stream: StreamRequest.ReadBlob read } => Streamed(target, Blob.Read(
                    read.Key, (meta, content) => Ack(new Reply.Blobs([meta])).Streamed(output, writer => Frame.Pump(content, writer)), read.Read))
                .Bind(found => Acknowledged(found, output)),
            Frame.Open { Stream: StreamRequest.WriteBlob write } => Streamed(target, Blob.Write(
                    write.Target, new BlobSource.Writer(destination => Frame.Received<Frame.Chunk>(input, identity)
                        .ReduceIO(unit, (_, chunk) => IO.liftVAsync(env => destination.WriteAsync(chunk.Bytes, env.Token).ToUnit()).Map(static _ => Reduced.Unit))),
                    Some(write.Headers), write.When))
                .Bind(outcome => Ack(new Reply.File(outcome)).Written(output)),
            Frame.Open { Stream: StreamRequest.Watch watch } => Notices(target.Run(ChangeNotice.Watch(watch.Channel, watch.Prefix)), output),
            Frame.Open { Stream: StreamRequest.Follow follow } => Notices(target.Run(ChangeNotice.Follow(follow.Subscriber, follow.Channels)), output),
            Frame.Hello or Frame.Welcome or Frame.Ran or Frame.Chunk or Frame.Noticed or Frame.Closed => IO.fail<bool>(Fault.Of(DataReason.Unsupported, frame)),
        };

    private static Frame.Ran Ack(Reply value) => new([value]);

    private static IO<bool> Acknowledged(Option<bool> found, PipeWriter output)
        => found.Match(Some: static sent => IO.pure(sent), None: () => Ack(new Reply.Blobs([])).Written(output));

    private static IO<T> Streamed<T>(Store target, Operation<T> operation) => target.Run(operation with { Replay = Replay.Once });

    private static IO<bool> Notices(IO<Source<ChangeNotice>> notices, PipeWriter output) {
        return notices.Bind(Send);

        IO<bool> Send(Source<ChangeNotice> source)
            => Ack(new Reply.Void()).Streamed(output, writer => source.ReduceIO(state: true, (_, notice) => new Frame.Noticed(notice).Written(writer)
                .Map(static heard => heard ? Reduced.Continue(value: true) : Reduced.Done(value: false))));
    }

    private static Fin<IO<IO<Reply>>> Wrapped<T>(Fin<IO<IO<T>>> plan, Func<T, Reply> wrap) => plan.Map(stage => stage.Map(read => read.Map(wrap)));

    private static Operation<Reply> Lift(Fin<Operation<Reply>> planned) => planned.IfFail(static error => new Operation<Reply>(Replay.Idempotent, (_, _, _) => error));

    private static Operation<Reply> Encoded<T>(Operation<T> op, Func<T, Fin<Reply>> encode)
        => new(op.Replay, (target, scope, policy) => op.Plan(target, scope, policy).Then(value => IO.lift(encode(value))));

    private static Operation<Reply> Leased(Command.Lease lease) {
        Operation<Reply> claim = Fault
            .Unless(lease.Count >= 1 && lease.Duration > NodaTime.Duration.Zero, DataReason.Invalid, (lease.Queue, lease.Count, Lease: lease.Duration))
            .Writing(Replay.Atomic, (target, _) => Wrapped(
                target.Lease(lease.Queue, lease.Worker, lease.Duration, lease.Count, lease.Partition),
                static leases => new Reply.Leases(leases)));
        return new(Replay.Atomic, (target, scope, policy) => scope.IsNone && target.Capabilities.HasFlag(StoreCapabilities.WriteTransaction)
            ? claim.In(new Scope.WriteTransaction()).Plan(target, scope, policy)
            : claim.Plan(target, scope, policy));
    }

    private Operation<Reply> Typed(Command command, string type, Func<Entry, Operation<Reply>> run)
        => Lift(_entries.Find(type).ToFin(Fault.Of(DataReason.Unsupported, (Command: command.GetType(), Type: type))).Map(run));

    private Operation<Reply> Planned(Command command)
        => command switch {
            Command.GetDocument get => new Operation<Reply>(
                Replay.Idempotent,
                (target, _, _) => Wrapped(target.GetDocument(get.Collection, get.Key), static doc => new Reply.Document(doc))),
            Command.PutDocument put => Document.Put(put.Collection, put.Key, put.Content, put.When, put.Version)
                .Map<Reply>(static revision => new Reply.Revised(revision)),
            Command.DeleteDocument delete => Document.Delete(delete.Collection, delete.Key, delete.When)
                .Map<Reply>(static deleted => new Reply.Flag(deleted)),
            Command.ListDocuments list => Document.List(list.Collection, Some(list.Page)).Map<Reply>(static docs => new Reply.Documents(docs)),
            Command.GetValue get => new Operation<Reply>(
                Replay.Idempotent,
                (target, _, _) => Wrapped(target.GetValue(get.Keyspace, get.Key), static entry => new Reply.Entry(entry))),
            Command.SetValue set => KeyValue.Set(set.Keyspace, set.Key, () => set.Value, set.When, set.Expiry)
                .Map<Reply>(static revision => new Reply.Revised(revision)),
            Command.RemoveValue remove => KeyValue.Remove(remove.Keyspace, remove.Key, remove.When).Map<Reply>(static removed => new Reply.Flag(removed)),
            Command.ScanValues scan => KeyValue.Scan(scan.Keyspace, Some(scan.Page)).Map<Reply>(static keys => new Reply.Strings(keys)),
            Command.SelectRows select => Typed(command, select.Type, entry => entry.Plan(select)),
            Command.WriteRows write => Typed(command, write.Type, entry => entry.Plan(write)),
            Command.UpdateRows update => Typed(command, update.Type, entry => entry.Plan(update)),
            Command.DeleteRows delete => Typed(command, delete.Type, entry => entry.Plan(delete)),
            Command.Reconcile reconcile => StoreSchema.Reconcile(reconcile.Mode).Map<Reply>(static steps => new Reply.SchemaSteps(steps)),
            Command.Maintain maintain => Maintenance.Run(maintain.Mode, maintain.Retention).Map<Reply>(static steps => new Reply.MaintenanceSteps(steps)),
            Command.AppendEvents append => Typed(command, append.Type, entry => entry.Plan(append)),
            Command.ReadEvents read => Typed(command, read.Type, entry => entry.Plan(read)),
            Command.Enqueue enqueue => Fault
                .Unless(
                    enqueue.MaxAttempts >= 1
                        && enqueue.Delay.ForAll(static span => span >= NodaTime.Duration.Zero)
                        && enqueue.Dedupe.ForAll(static held => !string.IsNullOrEmpty(held.Key) && held.For.ForAll(static span => span >= NodaTime.Duration.Zero)),
                    DataReason.Invalid,
                    (enqueue.Queue, enqueue.MaxAttempts, enqueue.Delay, enqueue.Dedupe))
                .Writing(enqueue.Dedupe.IsSome ? Replay.Idempotent : Replay.Atomic, (target, _) => Wrapped(
                    target.Enqueue(enqueue.Queue, enqueue.Partition, enqueue.Data, enqueue.Priority, enqueue.MaxAttempts, enqueue.Delay, enqueue.Dedupe),
                    static work => new Reply.Work(work))),
            Command.Lease lease => Leased(lease),
            Command.UpdateLease update => Fault
                .Unless(
                    update.Action switch {
                        LeaseAction.Renew { Extension: var extension } => extension > NodaTime.Duration.Zero,
                        LeaseAction.Checkpoint => true,
                        LeaseAction.Finish { Outcome: WorkOutcome.Retry { Delay: var delay } } => delay >= NodaTime.Duration.Zero,
                        LeaseAction.Finish { Outcome: WorkOutcome.Complete or WorkOutcome.DeadLetter or WorkOutcome.Cancel } => true,
                    },
                    DataReason.Invalid,
                    (update.Queue, update.Id, update.Action))
                .Writing(update.Action.IsIdempotent ? Replay.Idempotent : Replay.Atomic, (target, _) => Wrapped(
                    target.UpdateLease(update.Queue, update.Id, update.Token, update.Action),
                    static outcome => new Reply.LeaseStatus(outcome))),
            Command.Release release => Work.Release(release.Queue, release.Id, release.Action).Map<Reply>(static released => new Reply.Flag(released)),
            Command.Inspect inspect => Fault
                .Unless(
                    inspect.Where.Limit.ForAll(static limit => limit >= 1) && inspect.Where.StaleAfter.ForAll(static span => span >= NodaTime.Duration.Zero),
                    DataReason.Invalid,
                    (inspect.Queue, inspect.Where))
                .Reading((target, _) => Wrapped(target.Inspect(inspect.Queue, inspect.Where), static items => new Reply.WorkItems(items))),
            Command.HeadBlob head => Blob.Head(head.Key).Map<Reply>(static found => new Reply.Blobs(found.ToSeq())),
            Command.WriteBlob write => Blob.Write(write.Target, new BlobSource.Bytes(write.Data), Some(write.Headers), write.When)
                .Map<Reply>(static file => new Reply.File(file)),
            Command.CopyBlob copy => Blob.Write(copy.Target, new BlobSource.Stored(copy.SourceKey), Some(copy.Headers), copy.When)
                .Map<Reply>(static file => new Reply.File(file)),
            Command.DeleteBlob delete => Blob.Delete(delete.Key, delete.When).Map<Reply>(static deleted => new Reply.Flag(deleted)),
            Command.ListBlobs list => Blob.List(Some(list.Page)).Map<Reply>(static blobs => new Reply.Blobs(blobs)),
            Command.PresignBlob presign => Blob.Presign(presign.Key, presign.Method, presign.Expiry).Map<Reply>(static link => new Reply.Link(link)),
            Command.PrepareStage prepare => StagedSet.Prepare(prepare.StageId, prepare.Prefix, prepare.Entries)
                .Map<Reply>(static manifest => new Reply.Manifests([manifest])),
            Command.SealStage seal => Operation.Write(Replay.Idempotent, target => target.SealStage(seal.StageId, seal.Prefix, seal.Digest))
                .Map<Reply>(static manifest => new Reply.Manifests([manifest])),
            Command.CommitStage commit => Operation.Write(Replay.Idempotent, target => target.CommitStage(commit.StageId, commit.Prefix, commit.When))
                .Map<Reply>(static manifest => new Reply.Manifests([manifest])),
            Command.DiscardStage discard => Operation.Write(Replay.Idempotent, target => target.DiscardStage(discard.StageId, discard.Prefix))
                .Map<Reply>(static _ => new Reply.Void()),
            Command.RecoverStages recover => StagedSet.Recover(recover.Prefix, recover.StaleAfter, recover.When)
                .Map<Reply>(static manifests => new Reply.Manifests(manifests)),
            Command.QueryIndex query => Typed(command, query.Type, entry => entry.Plan(query)),
            Command.RebuildIndex rebuild => Typed(command, rebuild.Type, entry => entry.Plan(rebuild)),
            Command.EvictKey evict => Cache.Evict(evict.Region, evict.Key).Map<Reply>(static _ => new Reply.Void()),
            Command.EvictTag evict => Cache.EvictTag(evict.Region, evict.Tag).Map<Reply>(static _ => new Reply.Void()),
            Command.Publish publish => ChangeNotice.Publish(publish.Channel, publish.Message).Map<Reply>(static count => new Reply.Count(count)),
        };

    private abstract record Entry {
        internal abstract Operation<Reply> Plan(Command.SelectRows select);

        internal abstract Operation<Reply> Plan(Command.WriteRows write);

        internal abstract Operation<Reply> Plan(Command.UpdateRows update);

        internal abstract Operation<Reply> Plan(Command.DeleteRows delete);

        internal abstract Operation<Reply> Plan(Command.AppendEvents append);

        internal abstract Operation<Reply> Plan(Command.ReadEvents read);

        internal abstract Operation<Reply> Plan(Command.QueryIndex query);

        internal abstract Operation<Reply> Plan(Command.RebuildIndex rebuild);
    }

    private sealed record Entry<T>(StoreCodec<T> Codec) : Entry where T : class {
        internal override Operation<Reply> Plan(Command.SelectRows select)
            => Lift((
                    select.Where.Traverse(static filter => filter.Bind<T>()).As(),
                    select.Order.Traverse(Order).As())
                .Apply((bound, ordered) => Encoded(
                    Tables.Select(bound, ordered, select.Limit),
                    rows => rows.Traverse(Codec.Encode).As().Map<Reply>(static encoded => new Reply.Encoded(encoded))))
                .As());

        internal override Operation<Reply> Plan(Command.WriteRows write)
            => Lift(write.Rows.Traverse(Codec.Decode).As().Map(decoded => Tables.Write(write.Mode, decoded).Map<Reply>(Count)));

        internal override Operation<Reply> Plan(Command.UpdateRows update)
            => Lift((update.Where.Bind<T>(), update.Updates.Traverse(Field).As())
                .Apply(static (bound, fields) => Tables.Update(bound, fields).Map<Reply>(Count))
                .As());

        internal override Operation<Reply> Plan(Command.DeleteRows delete) => Lift(delete.Where.Bind<T>().Map(static bound => Tables.Delete(bound).Map<Reply>(Count)));

        internal override Operation<Reply> Plan(Command.AppendEvents append)
            => Lift(append.Events.Traverse(Codec.Decode).As()
                .Map(decoded => Events.Append(append.Stream, decoded, append.When, append.Tags).Map<Reply>(static receipt => new Reply.Receipt(receipt))));

        internal override Operation<Reply> Plan(Command.ReadEvents read)
            => Encoded(
                Events.Read<T>(read.Stream, read.Tags, read.FromSequence, read.Limit),
                events => events.Traverse(recorded => Reply.Convert(recorded, Codec.Encode)).As().Map<Reply>(static encoded => new Reply.Events(encoded)));

        internal override Operation<Reply> Plan(Command.QueryIndex query)
            => Lift(query.Filter.Traverse(static held => held.Bind<T>()).As().Map(bound => Encoded(
                SearchIndex.Query(query.Mode, query.Limit, bound),
                hits => hits.Traverse(hit => Reply.Convert(hit, Codec.Encode)).As().Map<Reply>(static encoded => new Reply.Hits(encoded)))));

        internal override Operation<Reply> Plan(Command.RebuildIndex rebuild) => SearchIndex.Rebuild<T>().Map<Reply>(static _ => new Reply.Void());

        private static Fin<(ColumnRef<T> Column, SortOrder Order)> Order((string Column, SortOrder Order) item)
            => ColumnRef<T>.Named(item.Column).Map(column => (Column: column, item.Order));

        private static Fin<FieldUpdate<T>> Field((string Column, Option<FilterValue> Value) item)
            => ColumnRef<T>.Named(item.Column).Map(column => new FieldUpdate<T>(column, item.Value));

        private static Reply Count(long rows) => new Reply.Count(Some(rows));
    }
}
