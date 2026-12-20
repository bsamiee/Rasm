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

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RemoteInterpreter(
    IO<Instant> now,
    Connection connection,
    StoreCapabilities capabilities,
    FrozenSet<string> types,
    WireFeatures features,
    RemoteLimits sending,
    Option<Atom<(Seq<Command> Commands, Seq<Reply> Replies)>> scoped = default) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected internal override StoreCapabilities Capabilities => capabilities;

    protected internal override bool AcceptsDocumentBatchMatching
        => Capabilities.HasFlag(StoreCapabilities.BatchMatching) || features.HasFlag(WireFeatures.DocumentBatchMatching);

    // --- [SCOPES]

    internal override StoreInterpreter ForScopeCheck(Scope scope)
        => scoped.IsSome
            ? this
            : new RemoteInterpreter(Now, connection, capabilities, types, features, sending, Some(Atom((Commands: Seq<Command>(), Replies: Seq<Reply>()))));

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from _ in IO.lift(Fault.Unless(scoped.IsNone, StorageReason.Invalid, (connection.Endpoint, Scope: scope)))
           from held in IO.lift(static () => Atom((Commands: Seq<Command>(), Replies: Seq<Reply>())))
           from staged in IO.lift(() => plan(new RemoteInterpreter(Now, connection, capabilities, types, features, sending, Some(held))))
           from read in staged
           let commands = held.Value.Commands
           from replies in commands.IsEmpty ? IO.pure(Seq<Reply>()) : Replied(new Frame.Run(Some(scope), commands))
           from stored in held.SwapIO(state => (state.Commands, replies))
           from value in read
           select value;

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Unary(StoreCapabilities.Documents, new Command.GetDocument(collection, key), static (Reply.Document doc) => doc.Value);

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Unary(StoreCapabilities.Documents, new Command.PutDocument(collection, key, content, version, when), static (Reply.Revised revised) => revised.Value);

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Unary(StoreCapabilities.DeleteDocument, new Command.DeleteDocument(collection, key, when), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Unary(StoreCapabilities.Documents, new Command.ListDocuments(collection, page), static (Reply.Documents docs) => docs.Value);

    protected internal override Fin<IO<IO<Seq<Stored<EncodedBytes>>>>> ListDocumentValues(string collection, Page page)
        => features.HasFlag(WireFeatures.ListDocumentValues)
            ? Unary(StoreCapabilities.Documents, new Command.ListDocumentValues(collection, page), static (Reply.DocumentValues docs) => docs.Value)
            : scoped.IsSome
                ? Fault.Of(StorageReason.Unsupported, (connection.Endpoint, Feature: WireFeatures.ListDocumentValues))
                : base.ListDocumentValues(collection, page);

    // --- [VALUES]

    protected internal override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Unary(StoreCapabilities.Values, new Command.GetValue(keyspace, key), static (Reply.Entry entry) => entry.Value);

    protected internal override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Unary(StoreCapabilities.Values, new Command.SetValue(keyspace, key, value, when, expiry), static (Reply.Revised revised) => revised.Value);

    protected internal override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Unary(StoreCapabilities.Values, new Command.RemoveValue(keyspace, key, when), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => Unary(StoreCapabilities.Values, new Command.ScanValues(keyspace, page), static (Reply.Strings strings) => strings.Value);

    // --- [ROWS]

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope)
        => Selected<TRow>(name => new Command.SelectRows(name, where.Map(FilterExpression.From), order.Map(static item => (Column: item.Column.MemberName, item.Order)), limit));

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<RowSort<TRow>> order, Option<RowCursor<TRow>> after, Option<int> limit,
        Option<Scope> scope)
        => RequireFeature(WireFeatures.RecordQueries).Bind(_ => Selected<TRow>(name => new Command.SelectRowsSeek(
            name,
            where.Map(FilterExpression.From),
            order.Map(static item => (Column: item.Column.MemberName, item.Order, item.Nulls)),
            after.Map(static cursor => cursor.Values.Map(static item => (Column: item.Column.MemberName, item.Value))),
            limit)));

    private Fin<IO<IO<Seq<TRow>>>> Selected<TRow>(Func<string, Command> select) where TRow : class
        => Typed<TRow>().Bind(type => Parsed(StoreCapabilities.Rows, select(type.Name), (Reply.Encoded rows) => rows.Value.Traverse(type.Codec.Decode).As()));

    protected internal override Fin<IO<IO<long>>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => RequireFeature(WireFeatures.RecordQueries)
            .Bind(_ => Typed<TRow>())
            .Bind(type => Counted(StoreCapabilities.Rows, new Command.CountRows(type.Name, where.Map(FilterExpression.From))));

    protected internal override Fin<IO<IO<bool>>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => RequireFeature(WireFeatures.RecordQueries)
            .Bind(_ => Typed<TRow>())
            .Bind(type => Unary(StoreCapabilities.Rows, new Command.ExistsRows(type.Name, where.Map(FilterExpression.From)), static (Reply.Flag flag) => flag.Value));

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => from type in Typed<TRow>()
           from encoded in rows.Traverse(type.Codec.Encode).As()
           from plan in Counted(StoreCapabilities.Rows, new Command.WriteRows(type.Name, mode, encoded))
           select plan;

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Typed<TRow>().Bind(type => Counted(
            StoreCapabilities.MutateRows,
            new Command.UpdateRows(
                type.Name,
                FilterExpression.From(where),
                updates.Map(static field => (Column: field.Column.MemberName, field.Value)))));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Typed<TRow>().Bind(type => Counted(StoreCapabilities.MutateRows, new Command.DeleteRows(type.Name, FilterExpression.From(where))));

    private Fin<IO<IO<long>>> Counted(StoreCapabilities required, Command command) => Parsed(required, command, (Reply.Count count) => One(count.Value));

    protected internal override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Unary(StoreCapabilities.Rows, new Command.Reconcile(mode), static (Reply.SchemaSteps steps) => steps.Value);

    protected internal override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention)
        => Unary(StoreCapabilities.Maintain, new Command.Maintain(mode, retention), static (Reply.MaintenanceSteps steps) => steps.Value);

    // --- [EVENTS]

    protected internal override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => from type in Typed<TEvent>()
           from encoded in events.Traverse(type.Codec.Encode).As()
           from plan in Unary(
               StoreCapabilities.Events,
               new Command.AppendEvents(type.Name, stream, encoded, when, tags),
               static (Reply.Receipt receipt) => receipt.Value)
           select plan;

    protected internal override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => Typed<TEvent>().Bind(type => Parsed(
            StoreCapabilities.Events,
            new Command.ReadEvents(type.Name, stream, tags, fromSequence, limit),
            (Reply.Events events) => events.Value.Traverse(recorded => Reply.Convert(recorded, type.Codec.Decode)).As()));

    // --- [QUEUES]

    protected internal override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Unary(
            StoreCapabilities.Queues,
            new Command.Enqueue(queue, partition, data, priority, maxAttempts, delay, dedupe),
            static (Reply.Work work) => work.Value);

    protected internal override Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition) => Unary(StoreCapabilities.Queues, new Command.Lease(queue, worker, lease, count, partition), static (Reply.Leases leases) => leases.Value);

    protected internal override Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition, Option<int> maxActive)
        => maxActive.IsNone
            ? Lease(queue, worker, lease, count, partition)
            : RequireFeature(WireFeatures.WorkControls).Bind(_ => Unary(
                StoreCapabilities.Queues,
                new Command.LeaseBounded(queue, worker, lease, count, partition, maxActive),
                static (Reply.Leases leases) => leases.Value));

    protected internal override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => RequireFeature(WireFeatures.WorkControls, action is LeaseAction.Checkpoint { Extension.IsSome: true })
            .Bind(_ => Unary(StoreCapabilities.Queues, new Command.UpdateLease(queue, id, token, action), static (Reply.LeaseStatus outcome) => outcome.Value));

    protected internal override Fin<IO<IO<LeaseTransition>>> ApplyLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => RequireFeature(WireFeatures.WorkControls)
            .Bind(_ => Unary(StoreCapabilities.Queues, new Command.ApplyLease(queue, id, token, action), static (Reply.LeaseResult result) => result.Value));

    protected internal override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Unary(StoreCapabilities.Queues, new Command.Release(queue, id, action), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, WorkFilter where)
        => RequireFeature(WireFeatures.WorkControls, where.Partition.IsSome || !where.Statuses.IsEmpty)
            .Bind(_ => Unary(StoreCapabilities.Queues, new Command.Inspect(queue, where), static (Reply.WorkItems items) => items.Value));

    protected internal override Fin<IO<IO<Seq<WorkSummary>>>> InspectSummary(string queue, WorkFilter where)
        => features.HasFlag(WireFeatures.WorkControls)
            ? Unary(StoreCapabilities.Queues, new Command.InspectSummary(queue, where), static (Reply.WorkSummaries items) => items.Value)
            : RequireFeature(WireFeatures.WorkControls, where.Partition.IsSome || !where.Statuses.IsEmpty)
                .Bind(_ => base.InspectSummary(queue, where));

    // --- [BLOBS]

    protected internal override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Parsed(StoreCapabilities.Blobs, new Command.HeadBlob(key), (Reply.Blobs blobs) => Solo(blobs.Value));

    protected internal override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Streamed(StoreCapabilities.Blobs, new StreamRequest.ReadBlob(key, read)).Map(stream =>
            connection.Opened(new Frame.Open(stream, connection.Receiving), sending, static frame => frame.Acknowledged<Reply.Blobs>())
                .Using(opened => IO.lift(Solo(opened.Reply.Value)).Bind(found => found.Match(
                        Some: meta => IO.lift(Download(key, opened.Response, read, meta)).Map(Some),
                        None: () => Frame.Ended(opened.Response.Body).MapFail(connection.Refused).Map(static _ => Option<(BlobMeta Meta, Stream Content)>.None))),
                    static (held, result) => result.Match(Succ: static found => found.IsSome, Fail: static _ => false) ? unitIO : IO.lift(held.Response.Dispose))
                .Map(IO.pure));

    protected internal override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => source switch {
            BlobSource.Bytes { Data: var data } when scoped.IsSome || data.Length <= sending.ChunkBytes
                => Unary(StoreCapabilities.Blobs, new Command.WriteBlob(target, data, headers, when), static (Reply.File file) => file.Value),
            BlobSource.Stored { Key: var key }
                => Unary(StoreCapabilities.Blobs, new Command.CopyBlob(target, key, headers, when), static (Reply.File file) => file.Value),
            BlobSource.Bytes { Data: var data } => Uploaded(target, headers, when, (writer, _) =>
                Frame.WriteChunks(data, writer, sending).Map(open => (Open: open, ByteCount: (long)data.Length))),
            BlobSource.File { Path: var path } => Uploaded(target, headers, when, (writer, recordProducer) =>
                path.Opened()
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
                 select (Open: true, ByteCount: stream.Position)).Bracket()),
        };

    protected internal override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => Unary(StoreCapabilities.Blobs, new Command.DeleteBlob(key, when), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Page page) => Unary(StoreCapabilities.Blobs, new Command.ListBlobs(page), static (Reply.Blobs blobs) => blobs.Value);

    protected internal override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Unary(StoreCapabilities.PresignBlob, new Command.PresignBlob(key, method, expiry), static (Reply.Link link) => link.Value);

    // --- [STAGES]

    protected internal override Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Parsed<Reply.Manifests, StageManifest>(StoreCapabilities.Stages, new Command.PrepareStage(stageId, prefix, entries), Manifest);

    protected internal override Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest)
        => Parsed<Reply.Manifests, StageManifest>(StoreCapabilities.Stages, new Command.SealStage(stageId, prefix, digest), Manifest);

    protected internal override Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => Parsed<Reply.Manifests, StageManifest>(StoreCapabilities.Stages, new Command.CommitStage(stageId, prefix, when), Manifest);

    protected internal override Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix)
        => Unary(StoreCapabilities.Stages, new Command.DiscardStage(stageId, prefix), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when, Option<Guid> stage)
        => Unary(StoreCapabilities.Stages, new Command.RecoverStages(prefix, staleAfter, when, stage), static (Reply.Manifests manifests) => manifests.Value);

    // --- [SEARCH]

    protected internal override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => Typed<TRow>().Bind(type => Parsed(StoreCapabilities.Search, new Command.QueryIndex(type.Name, mode, filter.Map(FilterExpression.From), limit),
            (Reply.Hits hits) => hits.Value.Traverse(hit => Reply.Convert(hit, type.Codec.Decode)).As()));

    protected internal override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => Typed<TRow>().Bind(type => Unary(StoreCapabilities.Search, new Command.RebuildIndex(type.Name), static (Reply.Void _) => unit));

    // --- [CACHE]

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Unary(StoreCapabilities.Cache, new Command.EvictKey(region, key), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode)
        => !Enum.IsDefined(mode)
            ? Fault.Of(StorageReason.Invalid, (connection.Endpoint, Region: region, Key: key, Mode: mode))
            : mode switch {
                CacheRemoval.Evict => EvictKey(region, key),
                CacheRemoval.Expire or CacheRemoval.Remove => RequireFeature(WireFeatures.CacheControl)
                    .Bind(_ => Unary(StoreCapabilities.Cache, new Command.RemoveCacheKey(region, key, mode), static (Reply.Void _) => unit)),
            };

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Unary(StoreCapabilities.Cache, new Command.EvictTag(region, tag), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => tags.Count switch {
            0 => Fault.Unless(Capabilities.HasFlag(StoreCapabilities.Cache), StorageReason.Unsupported, (connection.Endpoint, Command: typeof(Command.EvictTags)))
                .Map(static _ => IO.pure(IO.pure(unit))),
            1 => EvictTag(region, tags[0]),
            _ when features.HasFlag(WireFeatures.CacheControl) => Unary(StoreCapabilities.Cache, new Command.EvictTags(region, tags), static (Reply.Void _) => unit),
            _ => base.EvictTags(region, tags),
        };

    // --- [NOTICES]

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix) => Notices(StoreCapabilities.Watch, new StreamRequest.Watch(channel, prefix));

    protected internal override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix)
        => Streamed(StoreCapabilities.ReadyWatch, new StreamRequest.Subscribe(channel, prefix))
            .Map(stream => WatchSubscription.FromSource(channel, prefix, OpenedNotices(stream)).Map(IO.pure));

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels) => Notices(StoreCapabilities.Follow, new StreamRequest.Follow(subscriber, channels));

    protected internal override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Unary(StoreCapabilities.Publish, new Command.Publish(channel, message), static (Reply.Count count) => count.Value);

    // --- [EXCHANGES]

    private Fin<IO<IO<TResult>>> Unary<TRemote, TResult>(StoreCapabilities required, Command command, Func<TRemote, TResult> read) where TRemote : Reply
        => Parsed<TRemote, TResult>(required, command, value => read(value));

    private Fin<IO<IO<TResult>>> Parsed<TRemote, TResult>(StoreCapabilities required, Command command, Func<TRemote, Fin<TResult>> read) where TRemote : Reply
        => Fault.Unless(Capabilities.HasFlag(required), StorageReason.Unsupported, (connection.Endpoint, Command: command.GetType()))
            .Map(_ => scoped.Match(
                Some: held => held.SwapIO(state => (state.Commands.Add(command), state.Replies))
                    .Map(staged => IO.lift(() => Reply.At<TRemote>(held.Value.Replies, staged.Commands.Count - 1).Bind(read))),
                None: () => Replied(new Frame.Run(None, [command]))
                    .Map(replies => IO.lift(Reply.At<TRemote>(replies, 0).Bind(read)))));

    private Fin<StreamRequest> Streamed(StoreCapabilities required, StreamRequest stream)
        => Fault.Unless(scoped.IsNone, StorageReason.Unsupported, (connection.Endpoint, Stream: stream.GetType(), Scope: typeof(Scope)))
            .Bind(_ => Fault.Unless(Capabilities.HasFlag(required), StorageReason.Unsupported, (connection.Endpoint, Stream: stream.GetType())))
            .Map(_ => stream);

    private Fin<IO<IO<Source<ChangeNotice>>>> Notices(StoreCapabilities required, StreamRequest stream)
        => Streamed(required, stream).Map(opened => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
            .liftIO<IO, Source<ChangeNotice>>(OpenedNotices(opened))
            .Bind(static source => source.runSource)))));

    private IO<Source<ChangeNotice>> OpenedNotices(StreamRequest stream)
        => use(connection.Opened(new Frame.Open(stream, connection.Receiving), sending, static frame => frame.Acknowledged<Reply.Void>()),
                static held => IO.lift(held.Response.Dispose))
            .Map(ack => Frame.Received<Frame.Noticed>(ack.Response.Body, connection.Refused, connection.Receiving).Map(static frame => frame.Notice));

    private Fin<Unit> RequireFeature(WireFeatures feature, bool when = true)
        => Fault.Unless(!when || features.HasFlag(feature), StorageReason.Unsupported, (connection.Endpoint, Feature: feature));

    private Fin<IO<IO<WriteOutcome<FileReceipt>>>> Uploaded(
        BlobTarget target,
        BlobHeaders headers,
        Option<Precondition> when,
        Func<PipeWriter, Action<Error>, IO<(bool Open, long ByteCount)>> send)
        => RequireFeature(WireFeatures.UploadTerminator)
            .Bind(_ => Streamed(StoreCapabilities.Blobs, new StreamRequest.WriteBlob(target, headers, when, RequireTerminator: true)))
            .Map(stream => IO.lift(static () => Atom((ProducerError: Option<Error>.None, Committed: false, Replied: false)))
                .Bind(state => connection.Upload(new Frame.Open(stream, connection.Receiving), sending,
                        writer => send(writer, error => {
                            _ = StorageReason.IsCancelled(error) ? unit : ignore(state.Swap(current => (current.ProducerError || Some(error), current.Committed, current.Replied)));
                        }).Bind(result => iff(result.Open,
                            new Frame.UploadCommitted(result.ByteCount).Written(writer, sending)
                                .Map(sent => {
                                    _ = sent ? ignore(state.Swap(current => (current.ProducerError, true, current.Replied))) : unit;
                                    return sent;
                                }),
                            IO.pure(value: false)).As()),
                        frame => {
                            _ = frame is Frame.Closed { Refusals.IsEmpty: false } or Frame.Ran { Values: [Reply.File] }
                                ? ignore(state.Swap(current => (current.ProducerError, current.Committed, true)))
                                : unit;
                            return frame.Acknowledged<Reply.File>();
                        })
                    .MapFail(error => UploadFailure(error, state.Value))
                    .Map(static file => IO.pure(file.Value))));

    private Error UploadFailure(Error error, (Option<Error> ProducerError, bool Committed, bool Replied) state)
        => StorageReason.IsCancelled(error) ? error : state.ProducerError.IfNone(() => state.Committed && !state.Replied
            ? Fault.Of(StorageReason.TimedOut.IsCauseOf(error) ? StorageReason.TimedOut : StorageReason.Unavailable,
                (connection.Endpoint, Committed: nameof(Frame.UploadCommitted)),
                inner: error)
            : error);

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
            run with { Receiving = connection.Receiving }, sending, answer => answer.Replies(commands.Count)));

    private Fin<T> One<T>(Option<T> value) => value.ToFin(Fault.Of(StorageReason.Unreadable, (connection.Endpoint, Value: typeof(T))));

    private Fin<StageManifest> Manifest(Reply.Manifests manifests) => One(manifests.Value.Count is 1 ? manifests.Value.Head : None);

    private Fin<Option<BlobMeta>> Solo(Seq<BlobMeta> blobs) => Fault.Unless(blobs.Count <= 1, StorageReason.Unreadable, (connection.Endpoint, Blobs: blobs.Count)).Map(_ => blobs.Head);

    private Fin<(string Name, StoreCodec<T> Codec)> Typed<T>() where T : class
        => connection.Catalog.Registration<T>()
            .Filter(type => types.Contains(type.Name))
            .ToFin(Fault.Of(StorageReason.Unsupported, (connection.Endpoint, Type: typeof(T))));
}
