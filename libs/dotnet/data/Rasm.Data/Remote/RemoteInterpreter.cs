using System.IO.Pipelines;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Remote;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RemoteInterpreter(
    IO<Instant> now,
    Connection connection,
    StoreCapabilities capabilities,
    FrozenSet<string> types,
    WireFeatures features,
    RemoteLimits sending,
    Option<(Atom<Seq<Command>> Commands, Atom<Seq<Reply>> Replies)> scoped = default) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected internal override StoreCapabilities Capabilities => capabilities;

    protected internal override bool AcceptsDocumentBatchMatching
        => Capabilities.HasFlag(StoreCapabilities.BatchMatching) || features.HasFlag(WireFeatures.DocumentBatchMatching);

    // --- [SCOPES]

    internal override StoreInterpreter ForScopeCheck(Scope scope)
        => scoped.IsSome
            ? this
            : new RemoteInterpreter(Now, connection, capabilities, types, features, sending, Some((Atom(Seq<Command>()), Atom(Seq<Reply>()))));

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from _ in IO.lift(Fault.Unless(scoped.IsNone, DataReason.Invalid, (connection.Endpoint, Scope: scope)))
           from held in IO.lift(static () => (Commands: Atom(Seq<Command>()), Replies: Atom(Seq<Reply>())))
           from staged in IO.lift(() => plan(new RemoteInterpreter(Now, connection, capabilities, types, features, sending, Some(held))))
           from read in staged
           let commands = held.Commands.Value
           from replies in iff(commands.IsEmpty, IO.pure(Seq<Reply>()), Replied(new Frame.Run(Some(scope), commands))).As()
           from stored in held.Replies.SwapIO(_ => replies)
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
                ? Fault.Of(DataReason.Unsupported, (connection.Endpoint, Feature: WireFeatures.ListDocumentValues))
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
        => Typed<TRow>().Bind(codec => Parsed(
            StoreCapabilities.Rows,
            new Command.SelectRows(
                RemoteCatalog.Named<TRow>(),
                where.Map(static filter => FilterExpression.From(filter)),
                order.Map(static item => (Column: item.Column.MemberName, item.Order)),
                limit),
            (Reply.Encoded rows) => rows.Value.Traverse(codec.Decode).As()));

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<RowSort<TRow>> order, Option<RowCursor<TRow>> after, Option<int> limit,
        Option<Scope> scope)
        => from supported in RequireFeature(WireFeatures.RecordQueries)
           from codec in Typed<TRow>()
           from plan in Parsed(
               StoreCapabilities.Rows,
               new Command.SelectRowsSeek(
                   RemoteCatalog.Named<TRow>(),
                   where.Map(static filter => FilterExpression.From(filter)),
                   order.Map(static item => (Column: item.Column.MemberName, item.Order, item.Nulls)).Strict(),
                   after.Map(static cursor => cursor.Values.Map(static item => (Column: item.Column.MemberName, item.Value)).Strict()),
                   limit),
               (Reply.Encoded rows) => rows.Value.Traverse(codec.Decode).As())
           select plan;

    protected internal override Fin<IO<IO<long>>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => RequireFeature(WireFeatures.RecordQueries)
            .Bind(_ => Typed<TRow>())
            .Bind(_ => Counted(StoreCapabilities.Rows, new Command.CountRows(RemoteCatalog.Named<TRow>(), where.Map(static filter => FilterExpression.From(filter)))));

    protected internal override Fin<IO<IO<bool>>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => RequireFeature(WireFeatures.RecordQueries)
            .Bind(_ => Typed<TRow>())
            .Bind(_ => Unary(
                StoreCapabilities.Rows,
                new Command.ExistsRows(RemoteCatalog.Named<TRow>(), where.Map(static filter => FilterExpression.From(filter))),
                static (Reply.Flag flag) => flag.Value));

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => from codec in Typed<TRow>()
           from encoded in rows.Traverse(codec.Encode).As()
           from plan in Counted(StoreCapabilities.Rows, new Command.WriteRows(RemoteCatalog.Named<TRow>(), mode, encoded))
           select plan;

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Typed<TRow>().Bind(_ => Counted(
            StoreCapabilities.MutateRows,
            new Command.UpdateRows(
                RemoteCatalog.Named<TRow>(),
                FilterExpression.From(where),
                updates.Map(static field => (Column: field.Column.MemberName, field.Value)))));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Typed<TRow>().Bind(_ => Counted(StoreCapabilities.MutateRows, new Command.DeleteRows(RemoteCatalog.Named<TRow>(), FilterExpression.From(where))));

    private Fin<IO<IO<long>>> Counted(StoreCapabilities required, Command command) => Parsed(required, command, (Reply.Count count) => One(count.Value));

    protected internal override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Unary(StoreCapabilities.Rows, new Command.Reconcile(mode), static (Reply.SchemaSteps steps) => steps.Value);

    protected internal override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention)
        => Unary(StoreCapabilities.Maintain, new Command.Maintain(mode, retention), static (Reply.MaintenanceSteps steps) => steps.Value);

    // --- [EVENTS]

    protected internal override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => from codec in Typed<TEvent>()
           from encoded in events.Traverse(codec.Encode).As()
           from plan in Unary(
               StoreCapabilities.Events,
               new Command.AppendEvents(RemoteCatalog.Named<TEvent>(), stream, encoded, when, tags),
               static (Reply.Receipt receipt) => receipt.Value)
           select plan;

    protected internal override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => Typed<TEvent>().Bind(codec => Parsed(
            StoreCapabilities.Events,
            new Command.ReadEvents(RemoteCatalog.Named<TEvent>(), stream, tags, fromSequence, limit),
            (Reply.Events events) => events.Value.Traverse(recorded => Reply.Convert(recorded, codec.Decode)).As()));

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
            connection.Opened(connection.Sent(new Frame.Open(stream, connection.Receiving), sending), static frame => frame.Acknowledged<Reply.Blobs>())
                .Using(opened =>
                    from found in IO.lift(Solo(opened.Reply.Value))
                    from transferred in found.Traverse(meta => IO.lift(Download(key, opened.Response, opened.Body, read, meta))).As()
                    from ended in when(transferred.IsNone, Frame.Ended(opened.Body)).As()
                    select transferred,
                    static (held, result) => when(result.Match(Succ: static found => found.IsNone, Fail: static _ => true),
                        IO.liftVAsync(() => held.Body.CompleteAsync().ToUnit()).Ensuring(IO.lift(held.Response.Dispose))).As())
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
                        return IO.fail<Stream>(error);
                    })
                    .Bind(content => Frame.Pump(content, writer, sending, recordProducer))
                    .Bracket()),
            BlobSource.Writer { Encode: var encode } => Uploaded(target, headers, when, (writer, recordProducer) =>
                use(() => new UploadStream(writer, sending)).Bind(stream =>
                    IO.lift(() => encode(stream)).Flatten()
                        .IfFail(error => {
                            if (!stream.SinkClosed)
                                recordProducer(error);
                            return IO.fail<Unit>(error);
                        })
                        .Map(_ => (Open: true, ByteCount: stream.Position))).Bracket()),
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
        => from codec in Typed<TRow>()
           let query = new Command.QueryIndex(RemoteCatalog.Named<TRow>(), mode, filter.Map(static held => FilterExpression.From(held)), limit)
           from plan in Parsed(StoreCapabilities.Search, query, (Reply.Hits hits) => hits.Value.Traverse(hit => Reply.Convert(hit, codec.Decode)).As())
           select plan;

    protected internal override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => Typed<TRow>().Bind(_ => Unary(StoreCapabilities.Search, new Command.RebuildIndex(RemoteCatalog.Named<TRow>()), static (Reply.Void _) => unit));

    // --- [CACHE]

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Unary(StoreCapabilities.Cache, new Command.EvictKey(region, key), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Unit>>> RemoveCacheKey(string region, string key, CacheRemoval mode)
        => !Enum.IsDefined(mode)
            ? Fault.Of(DataReason.Invalid, (connection.Endpoint, Region: region, Key: key, Mode: mode))
            : mode switch {
                CacheRemoval.Evict => EvictKey(region, key),
                CacheRemoval.Expire or CacheRemoval.Remove => RequireFeature(WireFeatures.CacheControl)
                    .Bind(_ => Unary(StoreCapabilities.Cache, new Command.RemoveCacheKey(region, key, mode), static (Reply.Void _) => unit)),
            };

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Unary(StoreCapabilities.Cache, new Command.EvictTag(region, tag), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Unit>>> EvictTags(string region, Seq<string> tags)
        => tags.Count switch {
            0 => Fault.Unless(Capabilities.HasFlag(StoreCapabilities.Cache), DataReason.Unsupported, (connection.Endpoint, Command: typeof(Command.EvictTags)))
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
        => Fault.Unless(Capabilities.HasFlag(required), DataReason.Unsupported, (connection.Endpoint, Command: command.GetType()))
            .Map(_ => scoped.Match(
                Some: held => held.Commands.SwapIO(commands => commands.Add(command))
                    .Map(commands => IO.lift(() => Reply.At<TRemote>(held.Replies.Value, commands.Count - 1).Bind(read))),
                None: () => Replied(new Frame.Run(None, [command]))
                    .Map(replies => IO.lift(Reply.At<TRemote>(replies, 0).Bind(read)))));

    private Fin<StreamRequest> Streamed(StoreCapabilities required, StreamRequest stream)
        => Fault.Unless(scoped.IsNone, DataReason.Unsupported, (connection.Endpoint, Stream: stream.GetType(), Scope: typeof(Scope)))
            .Bind(_ => Fault.Unless(Capabilities.HasFlag(required), DataReason.Unsupported, (connection.Endpoint, Stream: stream.GetType())))
            .Map(_ => stream);

    private Fin<IO<IO<Source<ChangeNotice>>>> Notices(StoreCapabilities required, StreamRequest stream)
        => Streamed(required, stream).Map(opened => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
            .liftIO<IO, Source<ChangeNotice>>(OpenedNotices(opened))
            .Bind(static source => source.runSource)))));

    private IO<Source<ChangeNotice>> OpenedNotices(StreamRequest stream)
        => use(connection.Opened(connection.Sent(new Frame.Open(stream, connection.Receiving), sending), static frame => frame.Acknowledged<Reply.Void>()),
                static held => IO.lift(() => held.Body.Complete()).Ensuring(IO.lift(held.Response.Dispose)))
            .Map(ack => Frame.Received<Frame.Noticed>(ack.Body, connection.Refused, connection.Receiving).Map(static frame => frame.Notice));

    private Fin<Unit> RequireFeature(WireFeatures feature, bool when = true)
        => Fault.Unless(!when || features.HasFlag(feature), DataReason.Unsupported, (connection.Endpoint, Feature: feature));

    private Fin<IO<IO<WriteOutcome<FileReceipt>>>> Uploaded(
        BlobTarget target,
        BlobHeaders headers,
        Option<Precondition> when,
        Func<PipeWriter, Action<Error>, IO<(bool Open, long ByteCount)>> send)
        => RequireFeature(WireFeatures.UploadTerminator)
            .Bind(_ => Streamed(StoreCapabilities.Blobs, new StreamRequest.WriteBlob(target, headers, when, RequireTerminator: true)))
            .Map(stream => IO.lift(static () => (
                    ProducerError: Atom(Option<Error>.None),
                    Committed: Atom(value: false),
                    Replied: Atom(value: false),
                    Completed: new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)))
                .Bind(state => connection.Posted(
                        connection.Upload(new Frame.Open(stream, connection.Receiving), sending, writer => send(writer, error => {
                                if (!DataReason.IsCancelled(error))
                                    _ = state.ProducerError.Swap(current => current || Some(error));
                            })
                            .Bind(result => iff(result.Open,
                                new Frame.UploadCommitted(result.ByteCount).Written(writer, sending)
                                    .Map(sent => {
                                        if (sent)
                                            _ = state.Committed.Swap(static _ => true);
                                        return sent;
                                    }),
                                IO.pure(value: false)).As()), state.Completed),
                        frame => {
                            _ = state.Replied.Swap(static _ => true);
                            return frame.Acknowledged<Reply.File>();
                        })
                    .Ensuring(IO.liftAsync(() => state.Completed.Task.ToUnit()))
                    .IfFail(error => DataReason.IsCancelled(error)
                        ? IO.fail<Reply.File>(error)
                        : state.ProducerError.Value.Match(
                            Some: cause => IO.fail<Reply.File>(cause),
                            None: () => IO.fail<Reply.File>(state.Committed.Value && !state.Replied.Value
                                ? Fault.Of(
                                    DataReason.TimedOut.IsCauseOf(error) ? DataReason.TimedOut : DataReason.Unavailable,
                                    (connection.Endpoint, Committed: nameof(Frame.UploadCommitted)),
                                    inner: error)
                                : error)))
                    .Map(static file => IO.pure(file.Value))));

    private Fin<(BlobMeta Meta, Stream Content)> Download(string key, HttpResponseMessage response, PipeReader body, BlobRead read, BlobMeta meta)
        => from size in Fault.Unless(meta.ByteCount >= 0, DataReason.Unreadable, (Key: key, meta.ByteCount))
           let transferred = read switch {
               BlobRead.Range { Offset: var offset, Length: var length } => length.Fold(meta.ByteCount - offset, static (available, requested) => long.Min(available, requested)),
               BlobRead.Full or BlobRead.Verified => meta.ByteCount,
           }
           from validRange in Fault.Unless(read is not BlobRead.Range || transferred > 0, DataReason.Unreadable, (Key: key, Read: read, meta.ByteCount))
           from expected in read is BlobRead.Verified
               ? meta.Digest.ToFin(Fault.Of(DataReason.Unreadable, key)).Map(Some)
               : Option<ContentDigest>.None
           let content = new DownloadStream(connection, response, body, key, transferred)
           select (Meta: meta, Content: expected.Fold<Stream>(content, static (opened, digest) => new DigestStream(opened, digest.Kind, expected: digest)));

    private IO<Seq<Reply>> Replied(Frame.Run run)
        => IO.lift(run.Validated(sending)).Bind(commands => connection.Posted(
            connection.Sent(run with { Receiving = connection.Receiving }, sending), answer => answer.Replies(commands.Count)));

    private Fin<T> One<T>(Option<T> value) => value.ToFin(Fault.Of(DataReason.Unreadable, (connection.Endpoint, Value: typeof(T))));

    private Fin<StageManifest> Manifest(Reply.Manifests manifests) => One(manifests.Value.Count is 1 ? manifests.Value.Head : None);

    private Fin<Option<BlobMeta>> Solo(Seq<BlobMeta> blobs) => Fault.Unless(blobs.Count <= 1, DataReason.Unreadable, (connection.Endpoint, Blobs: blobs.Count)).Map(_ => blobs.Head);

    private Fin<StoreCodec<T>> Typed<T>() where T : class
        => connection.Catalog.Codec<T>()
            .Filter(_ => types.Contains(RemoteCatalog.Named<T>()))
            .ToFin(Fault.Of(DataReason.Unsupported, (connection.Endpoint, Type: typeof(T))));
}
