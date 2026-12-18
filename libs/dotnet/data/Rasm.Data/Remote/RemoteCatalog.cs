using System.IO.Pipelines;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Remote;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RemoteCatalog {
    internal const StoreCapabilities Forwarded = StoreCapabilities.ReadTransaction | StoreCapabilities.WriteTransaction
        | StoreCapabilities.Batch | StoreCapabilities.Documents | StoreCapabilities.DeleteDocument | StoreCapabilities.Values | StoreCapabilities.Rows
        | StoreCapabilities.MutateRows | StoreCapabilities.Maintain | StoreCapabilities.Events | StoreCapabilities.Queues | StoreCapabilities.Blobs
        | StoreCapabilities.PresignBlob | StoreCapabilities.Stages | StoreCapabilities.Search | StoreCapabilities.Cache | StoreCapabilities.Watch
        | StoreCapabilities.Follow | StoreCapabilities.Publish | StoreCapabilities.BatchMatching | StoreCapabilities.ReadyWatch;

    private readonly HashMap<string, Entry> _entries;
    private readonly RemoteLimits _limits;

    private RemoteCatalog(HashMap<string, Entry> entries, RemoteLimits limits) => (_entries, _limits) = (entries, limits);

    public static RemoteCatalog Empty { get; } = new(HashMap<string, Entry>(), RemoteLimits.Default);

    public RemoteCatalog WithType<T>(StoreCodec<T> codec) where T : class => new(_entries.AddOrUpdate(Named<T>(), new Entry<T>(codec)), _limits);

    public Fin<RemoteCatalog> WithLimits(RemoteLimits limits) => limits.Validated().Map(valid => new RemoteCatalog(_entries, valid));

    internal static string Named<T>() => typeof(T).FullName ?? typeof(T).Name;

    internal Option<StoreCodec<T>> Codec<T>() where T : class => _entries.Find(Named<T>()).Bind(static entry => entry is Entry<T> typed ? Some(typed.Codec) : None);

    public IO<Unit> Handle(Store target, PipeReader input, PipeWriter output)
        => Frame.Read(input, _limits)
            .Bind(frame => {
                RemoteLimits receiving = (frame switch {
                    Frame.Hello hello => hello.Receiving,
                    Frame.Run run => run.Receiving,
                    Frame.Open open => open.Receiving,
                    Frame.Welcome or Frame.Ran or Frame.Chunk or Frame.Noticed or Frame.Closed or Frame.UploadCommitted => null,
                }) ?? RemoteLimits.Default;
                return IO.lift(receiving.Validated()).Map(peer => (Frame: frame, Sending: _limits.SendingTo(peer)));
            })
            .Map(exchange => Dispatch(target, input, output, exchange.Frame, exchange.Sending)
                .IfFail(error => Refused(output, error, exchange.Sending)))
            .IfFail(error => IO.pure(Refused(output, error, _limits)))
            .Flatten()
            .Map(static _ => unit);

    private IO<bool> Dispatch(Store target, PipeReader input, PipeWriter output, Frame frame, RemoteLimits sending)
        => (frame is Frame.Open { Stream: StreamRequest.WriteBlob }
            ? unitIO
            : Frame.Ended(input))
            .Bind(_ => frame switch {
                Frame.Hello { Version: Frame.Protocol } => new Frame.Welcome(
                    target.Interpreter.Capabilities & Forwarded, toSeq(_entries.Keys), Frame.SupportedFeatures, _limits).Written(output, sending),
                Frame.Run run => IO.lift(run.Validated(_limits))
                    .Bind(commands => target.Run(run.Scope.Fold(commands.Traverse(Planned).As(), static (operations, scope) => operations.In(scope))))
                    .Bind(values => new Frame.Ran(values).Written(output, sending)),
                Frame.Open { Stream: StreamRequest.ReadBlob read } => target.Run(Blob.Read(
                        read.Key, (meta, content) => Ack(new Reply.Blobs([meta])).Streamed(output, sending,
                            () => Frame.Pump(content, output, sending).Map(static pumped => pumped.Open)), read.Read))
                    .Bind(found => found.Match(Some: IO.pure, None: () => Ack(new Reply.Blobs([])).Written(output, sending))),
                Frame.Open { Stream: StreamRequest.WriteBlob write } => target.Run(Blob.Write(
                        write.Target,
                        new BlobSource.Writer(destination => Frame.ReceiveUpload(input, destination, write.RequireTerminator, _limits)),
                        Some(write.Headers), write.When))
                    .Bind(outcome => Ack(new Reply.File(outcome)).Written(output, sending)),
                Frame.Open { Stream: StreamRequest.Watch watch } => target.Run(ChangeNotice.Watch(watch.Channel, watch.Prefix))
                    .Bind(source => Notices(source, output, sending)),
                Frame.Open { Stream: StreamRequest.Follow follow } => target.Run(ChangeNotice.Follow(follow.Subscriber, follow.Channels))
                    .Bind(source => Notices(source, output, sending)),
                Frame.Open { Stream: StreamRequest.Subscribe watch } => target.Run(ChangeNotice.Subscribe(watch.Channel, watch.Prefix))
                    .Using(subscription => Notices(subscription.Notices, output, sending)),
                Frame.Hello or Frame.Welcome or Frame.Ran or Frame.Chunk or Frame.Noticed or Frame.Closed or Frame.UploadCommitted
                    => IO.fail<bool>(Fault.Of(DataReason.Unsupported, frame.GetType())),
            });

    private static IO<bool> Refused(PipeWriter output, Error error, RemoteLimits sending)
        => DataReason.IsCancelled(error)
            ? IO.fail<bool>(error)
            : new Frame.Closed(Refusal.Of(error)).Written(output, sending)
                .IfFail(cause => DataReason.Invalid.IsCauseOf(cause)
                    ? new Frame.Closed([new Refusal(DataReason.Invalid, nameof(RemoteLimits.MaxFrameBytes), None)]).Written(output, sending)
                    : IO.fail<bool>(cause));

    private static Frame.Ran Ack(Reply value) => new([value]);

    private static IO<bool> Notices(Source<ChangeNotice> source, PipeWriter output, RemoteLimits sending)
        => Ack(new Reply.Void()).Streamed(output, sending, () => source.ReduceIO(state: true,
            (_, notice) => new Frame.Noticed(notice).Written(output, sending)
                .Map(static heard => heard ? Reduced.Continue(value: true) : Reduced.Done(value: false))));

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
            Command.ListDocumentValues list => Page.Listed(Some(list.Page), (target, page) => target.ListDocumentValues(list.Collection, page))
                .Map<Reply>(static docs => new Reply.DocumentValues(docs)),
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
            Command.RecoverStages recover => StagedSet.Recover(recover.Prefix, recover.StaleAfter, recover.When, recover.Stage)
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

        internal override Operation<Reply> Plan(Command.WriteRows write) => Lift(write.Rows.Traverse(Codec.Decode).As().Map(decoded => Tables.Write(write.Mode, decoded).Map(Count)));

        internal override Operation<Reply> Plan(Command.UpdateRows update)
            => Lift((update.Where.Bind<T>(), update.Updates.Traverse(Field).As())
                .Apply(static (bound, fields) => Tables.Update(bound, fields).Map(Count))
                .As());

        internal override Operation<Reply> Plan(Command.DeleteRows delete) => Lift(delete.Where.Bind<T>().Map(static bound => Tables.Delete(bound).Map(Count)));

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

        private static Fin<(ColumnRef<T> Column, SortOrder Order)> Order((string Column, SortOrder Order) item) => ColumnRef<T>.Named(item.Column).Map(column => (Column: column, item.Order));

        private static Fin<FieldUpdate<T>> Field((string Column, Option<FilterValue> Value) item) => ColumnRef<T>.Named(item.Column).Map(column => new FieldUpdate<T>(column, item.Value));

        private static Reply Count(long rows) => new Reply.Count(Some(rows));
    }
}
