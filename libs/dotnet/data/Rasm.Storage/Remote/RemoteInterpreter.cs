using System.IO.Pipelines;
using NodaTime;
using Rasm.Storage.Caching;
using Rasm.Storage.Digests;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;

namespace Rasm.Storage.Remote;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class RemoteInterpreter(
    IO<Instant> now,
    Connection connection,
    StoreCapabilities capabilities,
    FrozenSet<string> types,
    WireFeatures features,
    RemoteLimits sending,
    Option<Atom<(Seq<Command> Commands, Seq<Reply> Replies)>> scoped = default, bool planning = false) : StoreInterpreter(now) {
    private bool InScope => planning || scoped.IsSome;

    protected internal override StoreCapabilities Capabilities => capabilities;

    protected internal override bool AcceptsDocumentBatchMatching
        => Capabilities.HasFlag(StoreCapabilities.BatchMatching) || features.HasFlag(WireFeatures.DocumentBatchMatching);

    // --- [SCOPES]

    internal override StoreInterpreter ForScopeCheck(Scope scope)
        => InScope ? this : new RemoteInterpreter(Now, connection, capabilities, types, features, sending, planning: true);

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => from _ in IO.lift(Fault.Unless(!InScope, StorageReason.Invalid, (connection.Endpoint, Scope: scope)))
           from held in IO.lift(static () => Atom((Commands: Seq<Command>(), Replies: Seq<Reply>())))
           from execution in IO.lift(() => plan(new RemoteInterpreter(Now, connection, capabilities, types, features, sending, Some(held))))
           from read in execution.Submit()
           let commands = held.Value.Commands
           from replies in commands.IsEmpty ? IO.pure(Seq<Reply>()) : Replied(new Frame.Run(Some(scope), commands))
           from stored in held.SwapIO(state => (state.Commands, replies))
           from value in commands.Exists(static command => command.Writes)
               ? read.MapFail(error => new StorageFailure(WriteDisposition.Committed, (connection.Endpoint, Scope: scope, Replies: replies), error))
               : read
           select value;

    // --- [DOCUMENTS]

    protected internal override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => Value(new Command.GetDocument(collection, key));

    protected internal override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Value(new Command.PutDocument(collection, key, content, version, when));

    protected internal override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Value(new Command.DeleteDocument(collection, key, when));

    protected internal override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => Value(new Command.ListDocuments(collection, page));

    protected internal override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => features.HasFlag(WireFeatures.ListDocumentValues)
            ? Value(new Command.ListDocumentValues(collection, page))
            : InScope
                ? Fault.Of(StorageReason.Unsupported, (connection.Endpoint, Feature: WireFeatures.ListDocumentValues))
                : base.ListDocumentValues(collection, page);

    // --- [VALUES]

    protected internal override Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key)
        => Value(new Command.GetValue(keyspace, key));

    protected internal override Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Value(new Command.SetValue(keyspace, key, value, when, expiry));

    protected internal override Fin<Execution<bool>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Value(new Command.RemoveValue(keyspace, key, when));

    protected internal override Fin<Execution<Seq<string>>> ScanValues(string keyspace, Page page)
        => Value(new Command.ScanValues(keyspace, page));

    // --- [ROWS]

    protected internal override Fin<Execution<Seq<TRow>>> SelectRows<TRow>(RowQuery<TRow> query, Option<Scope> scope)
        => Typed<TRow>().Bind(type => {
            Option<FilterExpression> filter = query.Where.Map(FilterExpression.From);
            ICommand<Reply.Encoded> request = query.After.IsNone && query.Order.ForAll(static sort => sort.Nulls is NullOrder.ProviderDefault)
                ? new Command.SelectRows(type.Name, filter, query.Order.Map(static sort => (sort.Column.MemberName, sort.Order)), query.Limit)
                : new Command.SelectRowsSeek(type.Name, filter, query.Order.Map(static sort => (sort.Column.MemberName, sort.Order, sort.Nulls)),
                    query.After.Map(static cursor => cursor.Values.Map(static part => (part.Column.MemberName, part.Value))), query.Limit);
            return Parsed(request, reply => reply.Value.Traverse(type.Codec.Decode).As());
        });

    protected internal override Fin<Execution<long>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => Typed<TRow>().Bind(type => Counted(new Command.CountRows(type.Name, where.Map(FilterExpression.From))));

    protected internal override Fin<Execution<bool>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => Typed<TRow>().Bind(type => Value(new Command.ExistsRows(type.Name, where.Map(FilterExpression.From))));

    protected internal override Fin<Execution<long>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => from type in Typed<TRow>()
           from encoded in rows.Traverse(type.Codec.Encode).As()
           from plan in Counted(new Command.WriteRows(type.Name, mode, encoded))
           select plan;

    protected internal override Fin<Execution<long>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Typed<TRow>().Bind(type => Counted(new Command.UpdateRows(
                type.Name,
                FilterExpression.From(where),
                updates.Map(static field => (Column: field.Column.MemberName, field.Value)))));

    protected internal override Fin<Execution<long>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Typed<TRow>().Bind(type => Counted(new Command.DeleteRows(type.Name, FilterExpression.From(where))));

    private Fin<Execution<long>> Counted(ICommand<Reply.Count> command) => Parsed(command, count => One(count.Value));

    // --- [MAINTENANCE]

    protected internal override Fin<Execution<Seq<SchemaStep>>> Reconcile(SchemaMode mode) => Value(new Command.Reconcile(mode));

    protected internal override Fin<Execution<Seq<MaintenanceStep>>> Maintain(MaintenanceMode mode, Retention retention)
        => Value(new Command.Maintain(mode, retention));

    // --- [EVENTS]

    protected internal override Fin<Execution<StreamReceipt>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => from type in Typed<TEvent>()
           from encoded in events.Traverse(type.Codec.Encode).As()
           from plan in Value(new Command.AppendEvents(type.Name, stream, encoded, when, tags))
           select plan;

    protected internal override Fin<Execution<Seq<RecordedEvent<TEvent>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => Typed<TEvent>().Bind(type => Parsed(new Command.ReadEvents(type.Name, stream, tags, fromSequence, limit),
            events => events.Value.Traverse(recorded => Reply.Convert(recorded, type.Codec.Decode)).As()));

    // --- [QUEUES]

    protected internal override Fin<Execution<WriteOutcome<WorkId>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Value(new Command.Enqueue(queue, partition, data, priority, maxAttempts, delay, dedupe));

    protected internal override Fin<Execution<Seq<Lease<EncodedBytes, EncodedBytes>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive)
        => Value(maxActive.IsNone
            ? (ICommand<Reply.Leases>)new Command.Lease(queue, worker, lease, count, partition)
            : new Command.LeaseBounded(queue, worker, lease, count, partition, maxActive));

    protected internal override Fin<Execution<LeaseTransition>> ApplyLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => features.HasFlag(WireFeatures.WorkControls)
            ? Value(new Command.ApplyLease(queue, id, token, action))
            : Unary(new Command.UpdateLease(queue, id, token, action), static result => new LeaseTransition(result.Value, None));

    protected internal override Fin<Execution<bool>> Release(string queue, WorkId id, ReleaseAction action)
        => Value(new Command.Release(queue, id, action));

    protected internal override Fin<Execution<Seq<WorkItem<EncodedBytes, EncodedBytes>>>> Inspect(string queue, WorkFilter where)
        => Value(new Command.Inspect(queue, where));

    protected internal override Fin<Execution<Seq<WorkSummary>>> InspectSummary(string queue, WorkFilter where)
        => features.HasFlag(WireFeatures.WorkControls)
            ? Value(new Command.InspectSummary(queue, where))
            : base.InspectSummary(queue, where);

    // --- [BLOBS]

    protected internal override Fin<Execution<Option<BlobMeta>>> HeadBlob(string key) => Parsed(new Command.HeadBlob(key), blobs => AtMostOne(blobs.Value));

    protected internal override Fin<Execution<Option<(BlobMeta Meta, Stream Content)>>> ReadBlob(string key, BlobRead read, Option<Revision> revision = default) {
        return RequireFeature(WireFeatures.PinnedBlobReads, revision.IsSome)
            .Bind(_ => Streamed(StoreCapabilities.Blobs, new StreamRequest.ReadBlob(key, read, revision)))
            .Map(stream => Execution.Direct(connection.Opened(
                new Frame.Open(stream, connection.Receiving), sending, Open, static found => found.IsSome)));

        IO<Option<(BlobMeta Meta, Stream Content)>> Open(Response response, Frame frame)
            => IO.lift(frame.Acknowledged<Reply.Blobs>().Bind(reply => AtMostOne(reply.Value))).Bind(found => found.Match(
                Some: meta => IO.lift(Fault.Unless(revision.ForAll(expected => expected == meta.Revision), StorageReason.Conflict,
                        (Key: key, revision, meta.Revision))
                    .Bind(_ => Download(key, response, read, meta)).Map(Some)),
                None: () => Frame.Ended(response.Body).Map(static _ => Option<(BlobMeta Meta, Stream Content)>.None)));
    }

    protected internal override Fin<Execution<WriteOutcome<FileReceipt>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => source switch {
            BlobSource.Bytes { Data: var data } when InScope || data.Length <= sending.ChunkBytes
                => Value(new Command.WriteBlob(target, data, headers, when)),
            BlobSource.Stored { Key: var key }
                => Value(new Command.CopyBlob(target, key, headers, when)),
            BlobSource.Bytes { Data: var data } => Uploaded(target, headers, when, (writer, _) =>
                Frame.WriteChunks(data, writer, sending).Map(open => (Open: open, ByteCount: (long)data.Length))),
            BlobSource.File { Path: var path } => Uploaded(target, headers, when, (writer, recordProducer) =>
                use(() => path.OpenRead())
                    .IfFail(error => {
                        recordProducer(error);
                        return IO.fail<FileStream>(error);
                    })
                    .Bind(content => Frame.Pump(content, writer, sending, recordProducer))
                    .Bracket()),
            BlobSource.Writer { Encode: var encode } => Uploaded(target, headers, when, (writer, recordProducer) =>
                (from token in cancelToken
                 from stream in use(() => new UploadStream(writer, sending, token))
                 from encoded in IO.lift(() => encode(stream)).Flatten()
                     .IfFail(error => {
                         if (!stream.SinkClosed)
                             recordProducer(error);
                         return IO.fail<Unit>(error);
                     })
                 select (Open: !stream.SinkClosed, ByteCount: stream.Position)).Bracket()),
            BlobSource.Input or BlobSource.PathWriter => Fault.Of(StorageReason.Unsupported, (connection.Endpoint, Source: source.GetType())),
        };

    protected internal override Fin<Execution<bool>> DeleteBlob(string key, Option<Precondition> when)
        => Value(new Command.DeleteBlob(key, when));

    protected internal override Fin<Execution<Seq<BlobMeta>>> ListBlobs(Page page) => Value(new Command.ListBlobs(page));

    protected internal override Fin<Execution<long>> ScanBlobs(Page page, Func<BlobMeta, IO<bool>> continueAfter)
        => features.HasFlag(WireFeatures.BlobScans)
            ? Streamed(StoreCapabilities.Blobs, new StreamRequest.ScanBlobs(page)).Map(stream => Execution.Direct(
                OpenedFrames<Frame.Ran>(stream).Bind(source => source.ReduceIO(0L, (count, frame) => IO.lift(frame.Acknowledged<Reply.Blobs>()
                        .Bind(reply => One(reply.Value.Count is 1 ? reply.Value.Head : None)))
                    .Bind(continueAfter).Map(more => more ? Reduced.Continue(count + 1) : Reduced.Done(count + 1)))).Bracket()))
            : ListBlobs(page).Map(plan => plan.Then(blobs => blobs.FoldWhileM(0L, (count, blob) =>
                continueAfter(blob).Map(more => more ? Next.Loop<long, long>(count + 1) : Next.Done<long, long>(count + 1)))));

    protected internal override Fin<Execution<Uri>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Value(new Command.PresignBlob(key, method, expiry));

    // --- [STAGES]

    protected internal override Fin<Execution<StageManifest>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries,
        Option<StagePointer> pointer = default)
        => pointer.Match(
            Some: held => Parsed(new Command.PreparePublication(stageId, prefix, entries, held), Manifest),
            None: () => Parsed(new Command.PrepareStage(stageId, prefix, entries), Manifest));

    protected internal override Fin<Execution<Option<StageManifest>>> LookupStage(Guid stageId, string prefix)
        => Parsed(new Command.LookupStage(stageId, prefix), reply => AtMostOne(reply.Value));

    protected internal override Fin<Execution<StageManifest>> SealStage(Guid stageId, string prefix, DigestKind digest)
        => Parsed(new Command.SealStage(stageId, prefix, digest), Manifest);

    protected internal override Fin<Execution<StageManifest>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => Parsed(features.HasFlag(WireFeatures.StagePublication)
            ? (ICommand<Reply.Manifests>)new Command.CommitPublication(stageId, prefix, when)
            : new Command.CommitStage(stageId, prefix, when), Manifest);

    protected internal override Fin<Execution<Unit>> DiscardStage(Guid stageId, string prefix)
        => Unary(new Command.DiscardStage(stageId, prefix), static _ => unit);

    protected internal override Fin<Execution<Seq<StageManifest>>> RecoverStages(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, Option<Guid> stage)
        => Value(features.HasFlag(WireFeatures.StagePublication)
            ? (ICommand<Reply.Manifests>)new Command.RecoverPublications(prefix, staleAfter, when, stage)
            : new Command.RecoverStages(prefix, staleAfter, when, stage));

    // --- [SEARCH]

    protected internal override Fin<Execution<Seq<Hit<TRow>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => Typed<TRow>().Bind(type => Parsed(new Command.QueryIndex(type.Name, mode, filter.Map(FilterExpression.From), limit),
            hits => hits.Value.Traverse(hit => Reply.Convert(hit, type.Codec.Decode)).As()));

    protected internal override Fin<Execution<Unit>> RebuildIndex<TRow>()
        => Typed<TRow>().Bind(type => Unary(new Command.RebuildIndex(type.Name), static _ => unit));

    // --- [CACHE]

    protected internal override Fin<Execution<Unit>> RemoveCache<TKey>(string region, TKey key, CacheRemoval mode)
        => (key, mode) switch {
            (string text, CacheRemoval.Evict) => Unary(new Command.EvictKey(region, text), static _ => unit),
            (string text, CacheRemoval.Expire or CacheRemoval.Remove) => Unary(new Command.RemoveCacheKey(region, text, mode), static _ => unit),
            _ => Fault.Of(StorageReason.Unsupported, (connection.Endpoint, Command: nameof(RemoveCache), Key: typeof(TKey))),
        };

    protected internal override Fin<Execution<Unit>> EvictTags(string region, Seq<string> tags)
        => tags.Count switch {
            0 => Fault.Unless(Capabilities.HasFlag(StoreCapabilities.Cache), StorageReason.Unsupported, (connection.Endpoint, Command: typeof(Command.EvictTags)))
                .Map(static _ => Execution.Direct(unitIO)),
            _ when features.HasFlag(WireFeatures.CacheControl) => Unary(new Command.EvictTags(region, tags), static _ => unit),
            _ => tags.Traverse(tag => Unary(new Command.EvictTag(region, tag), static _ => unit))
                .As().Map(static plans => Execution<Unit>.Collect(plans).Map(static _ => unit)),
        };

    // --- [NOTICES]

    protected internal override Fin<Execution<Source<ChangeNotice>>> Watch(string channel, Option<string> prefix) => Notices(StoreCapabilities.Watch, new StreamRequest.Watch(channel, prefix));

    protected internal override Fin<Execution<WatchSubscription>> OpenWatch(string channel, Option<string> prefix)
        => Streamed(StoreCapabilities.ReadyWatch, new StreamRequest.Subscribe(channel, prefix))
            .Map(stream => Execution.Direct(WatchSubscription.FromSource(channel, prefix, OpenedNotices(stream))));

    protected internal override Fin<Execution<Source<ChangeNotice>>> Follow(string subscriber, Seq<string> channels) => Notices(StoreCapabilities.Follow, new StreamRequest.Follow(subscriber, channels));

    protected internal override Fin<Execution<Option<long>>> Publish(string channel, string message)
        => Value(new Command.Publish(channel, message));

    // --- [EXCHANGES]

    private Fin<Execution<TResult>> Value<TResult>(ICommand<IValueReply<TResult>> request)
        => Unary(request, static response => response.Value);

    private Fin<Execution<TResult>> Unary<TReply, TResult>(ICommand<TReply> request, Func<TReply, TResult> read) where TReply : class
        => Parsed<TReply, TResult>(request, value => read(value));

    private Fin<Execution<TResult>> Parsed<TReply, TResult>(ICommand<TReply> request, Func<TReply, Fin<TResult>> read) where TReply : class {
        Command command = request.Payload;
        IO<TResult> ReadSlot(Seq<Reply> replies, int slot)
            => IO.lift(slot >= 0 && slot < replies.Count && request.Read(replies[slot]) is { } reply
                ? read(reply).MapFail(error => Classified(WriteDisposition.Committed, reply, error))
                : Classified(WriteDisposition.Unknown, (connection.Endpoint, Command: command.GetType(), Slot: slot),
                    Fault.Of(StorageReason.Unreadable, (Expected: typeof(TReply), Slot: slot, Received: replies.Count))));

        Error Classified(WriteDisposition disposition, object evidence, Error cause)
            => command.Writes ? new StorageFailure(disposition, evidence, cause) : cause;

        (StoreCapabilities capability, WireFeatures feature, _) = command.Requirements;
        return Fault.Unless(Capabilities.HasFlag(capability), StorageReason.Unsupported, (connection.Endpoint, Command: command.GetType()))
            .Bind(_ => RequireFeature(feature))
            .Map(_ => scoped.Match(
                Some: held => Execution.Deferred(held.SwapIO(state => (state.Commands.Add(command), state.Replies))
                    .Map(staged => IO.lift(() => ReadSlot(held.Value.Replies, staged.Commands.Count - 1)).Flatten())),
                None: () => Execution.Direct(Replied(new Frame.Run(None, [command])).Bind(replies => ReadSlot(replies, 0)),
                    command.Writes ? result => (connection.Endpoint, Command: command.GetType(), Result: result) : null)));
    }

    private Fin<StreamRequest> Streamed(StoreCapabilities required, StreamRequest stream)
        => Fault.Unless(!InScope, StorageReason.Unsupported, (connection.Endpoint, Stream: stream.GetType(), Scope: typeof(Scope)))
            .Bind(_ => Fault.Unless(Capabilities.HasFlag(required), StorageReason.Unsupported, (connection.Endpoint, Stream: stream.GetType())))
            .Map(_ => stream);

    private Fin<Execution<Source<ChangeNotice>>> Notices(StoreCapabilities required, StreamRequest stream)
        => Streamed(required, stream).Map(opened => Execution.Direct(IO.pure(new Source<ChangeNotice>(SourceT
            .liftIO<IO, Source<ChangeNotice>>(OpenedNotices(opened))
            .Bind(static source => source.runSource)))));

    private IO<Source<ChangeNotice>> OpenedNotices(StreamRequest stream)
        => OpenedFrames<Frame.Noticed>(stream).Map(static source => source.Map(static frame => frame.Notice));

    private IO<Source<TFrame>> OpenedFrames<TFrame>(StreamRequest stream) where TFrame : Frame
        => use(connection.Opened(new Frame.Open(stream, connection.Receiving), sending,
                static (response, frame) => IO.lift(frame.Acknowledged<Reply.Void>().Map(_ => response)), static _ => true),
                static response => IO.lift(response.Dispose))
            .Map(response => Frame.Received<TFrame>(response.Body, connection.Refused, connection.Receiving));

    private Fin<Unit> RequireFeature(WireFeatures feature, bool when = true)
        => Fault.Unless(!when || features.HasFlag(feature), StorageReason.Unsupported, (connection.Endpoint, Feature: feature));

    private Fin<Execution<WriteOutcome<FileReceipt>>> Uploaded(
        BlobTarget target,
        BlobHeaders headers,
        Option<Precondition> when,
        Func<PipeWriter, Action<Error>, IO<(bool Open, long ByteCount)>> send)
        => RequireFeature(WireFeatures.UploadTerminator)
            .Bind(_ => Streamed(StoreCapabilities.Blobs, new StreamRequest.WriteBlob(target, headers, when, RequireTerminator: true)))
            .Map(stream => Execution.Direct(IO.liftVAsync(async env => {
                WriteProgress<WriteOutcome<FileReceipt>> delivery = new();
                try {
                    return await connection.Upload(new Frame.Open(stream, connection.Receiving), sending,
                        writer => send(writer, delivery.ProducerFailed).Bind(ready => ready.Open
                            ? IO.lift(delivery.Dispatched).Bind(_ => new Frame.UploadCommitted(ready.ByteCount).Written(writer, sending))
                            : IO.pure(value: false)),
                        frame => frame.Acknowledged<Reply.File>().Map(file => delivery.Accepted(file.Value)))
                        .RunAsync(env).ConfigureAwait(false);
                } catch (Exception thrown) {
                    throw delivery.Failure(thrown, (connection.Endpoint, Target: target, Frame: nameof(Frame.UploadCommitted))).ToErrorException();
                }
            })));

    private Fin<(BlobMeta Meta, Stream Content)> Download(string key, Response response, BlobRead read, BlobMeta meta)
        => from size in Fault.Unless(meta.ByteCount >= 0, StorageReason.Unreadable, (Key: key, meta.ByteCount))
           let transferred = read switch {
               BlobRead.Range { Offset: var offset, Length: var length } => length.Fold(meta.ByteCount - offset, static (available, requested) => long.Min(available, requested)),
               BlobRead.Full or BlobRead.Verified => meta.ByteCount,
           }
           from validRange in Fault.Unless(read is not BlobRead.Range || transferred > 0, StorageReason.Unreadable, (Key: key, Read: read, meta.ByteCount))
           select (Meta: meta, Content: (Stream)new DownloadStream(connection, response, key, transferred));

    private IO<Seq<Reply>> Replied(Frame.Run run)
        => IO.lift(run.Validated(sending)).Bind(commands => connection.Post(
            run with { Receiving = connection.Receiving }, sending, answer => answer.Replies(commands), writes: commands.Exists(static command => command.Writes)));

    private Fin<T> One<T>(Option<T> value) => value.ToFin(Fault.Of(StorageReason.Unreadable, (connection.Endpoint, Value: typeof(T))));

    private Fin<StageManifest> Manifest(Reply.Manifests manifests) => One(manifests.Value.Count is 1 ? manifests.Value.Head : None);

    private Fin<Option<T>> AtMostOne<T>(Seq<T> values) => Fault.Unless(values.Count <= 1, StorageReason.Unreadable, (connection.Endpoint, values.Count)).Map(_ => values.Head);

    private Fin<(string Name, StoreCodec<T> Codec)> Typed<T>() where T : class
        => connection.Catalog.Registration<T>()
            .Filter(type => types.Contains(type.Name))
            .ToFin(Fault.Of(StorageReason.Unsupported, (connection.Endpoint, Type: typeof(T))));
}

internal sealed class UploadStream(PipeWriter writer, RemoteLimits limits, CancellationToken transfer) : Stream {
    private long _position;
    private bool _disposed;
    private bool _sinkClosed;

    internal bool SinkClosed => Volatile.Read(ref _sinkClosed);

    public override bool CanRead => false;

    public override bool CanSeek => false;

    public override bool CanWrite => !_disposed;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => _position; set => throw new NotSupportedException(); }

    public override void Flush() {
        ObjectDisposedException.ThrowIf(_disposed, this);
        transfer.ThrowIfCancellationRequested();
    }

    public override Task FlushAsync(CancellationToken cancellationToken)
        => (cancellationToken.IsCancellationRequested, transfer.IsCancellationRequested, _disposed) switch {
            (true, _, _) => Task.FromCanceled(cancellationToken),
            (_, true, _) => Task.FromCanceled(transfer),
            (_, _, true) => Task.FromException(new ObjectDisposedException(nameof(UploadStream))),
            _ => Task.CompletedTask,
        };

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) {
        using EnvIO env = EnvIO.New(token: transfer);
        _ = Written(buffer.AsMemory(offset, count)).Run(env);
    }

    public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) {
        using CancellationTokenSource? linked = cancellationToken.CanBeCanceled && cancellationToken != transfer
            ? CancellationTokenSource.CreateLinkedTokenSource(transfer, cancellationToken)
            : null;
        _ = await Written(buffer).RunAsync(linked?.Token ?? transfer).ConfigureAwait(false);
    }

    private IO<Unit> Written(ReadOnlyMemory<byte> buffer)
        => IO.lift(() => ObjectDisposedException.ThrowIf(_disposed, this))
            .Bind(_ => Frame.WriteChunks(buffer, writer, limits)
                .IfFail(error => {
                    if (!StorageReason.IsCancelled(error) && (error.HasException<IOException>() || error.HasException<HttpRequestException>()))
                        Volatile.Write(ref _sinkClosed, true);
                    return IO.fail<bool>(error);
                }))
            .Bind(open => IO.lift(() => {
                if (!open)
                    Volatile.Write(ref _sinkClosed, true);

                _position = open ? checked(_position + buffer.Length) : Fault.Of(StorageReason.Unavailable, typeof(UploadStream)).Throw<long>();
            }));

    protected override void Dispose(bool disposing) {
        _disposed |= disposing;
        base.Dispose(disposing);
    }
}

internal sealed class DownloadStream(Connection connection, Response response, string key, long length) : Stream {
    private long _remaining = length;
    private ReadOnlyMemory<byte> _pending;
    private bool _closed;
    private int _disposed;

    public override bool CanRead => Volatile.Read(ref _disposed) is 0;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length { get; } = length;

    public override long Position { get => Length - _remaining - _pending.Length; set => throw new NotSupportedException(); }

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override int Read(byte[] buffer, int offset, int count) => ReadInto(buffer.AsMemory(offset, count)).Run();

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        => ReadInto(buffer).RunAsync(cancellationToken);

    private IO<int> ReadInto(Memory<byte> destination)
        => IO.lift(() => ObjectDisposedException.ThrowIf(!CanRead, this)).Bind(_ => (destination.IsEmpty, _closed, _pending.IsEmpty) switch {
            (true, _, _) or (_, true, _) => IO.pure(0),
            (_, _, false) => IO.lift(() => Copy(destination)),
            _ => Frame.Read(response.Body, connection.Receiving).Bind(frame => frame switch {
                Frame.Chunk { Bytes: var bytes } when bytes.Length <= _remaining => IO.lift(() => {
                    _remaining -= bytes.Length;
                    _pending = bytes;
                    return Copy(destination);
                }),
                Frame.Closed { Refusals.IsEmpty: true } when _remaining is 0 => Frame.Ended(response.Body).Bind(_ => IO.lift(() => {
                    _closed = true;
                    return 0;
                })),
                Frame.Closed { Refusals.IsEmpty: true } or Frame.Chunk
                    => IO.fail<int>(Fault.Of(StorageReason.Corrupt, (Key: key, Remaining: _remaining))),
                _ => IO.lift(frame.Expect<Frame.Chunk>()).Map(static _ => 0),
            }).MapFail(connection.Refused),
        });

    private int Copy(Memory<byte> destination) {
        int count = int.Min(_pending.Length, destination.Length);
        _pending[..count].CopyTo(destination);
        _pending = _pending[count..];
        return count;
    }

    protected override void Dispose(bool disposing) {
        try {
            if (disposing && Interlocked.Exchange(ref _disposed, 1) is 0)
                response.Dispose();
        } finally {
            base.Dispose(disposing);
        }
    }
}
